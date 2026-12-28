# frozen_string_literal: true

module Rubik
  module LSP
    class Transport
      # Byte-exact Content-Length framing reader for LSP::Transport.
      # Owns header/body deadline enforcement, duplicate/invalid/oversized
      # Content-Length validation, and StringIO fallback without owning the
      # reader thread or transport lifecycle state.
      class ReadFramer
        MAX_FRAME_SIZE = 16 * 1024 * 1024
        MAX_HEADER_LINE_BYTES = 8192
        MAX_HEADER_COUNT = 64
        BODY_READ_TIMEOUT = 5.0
        HEADER_READ_TIMEOUT = 5.0
        BODY_READ_CHUNK = 64 * 1024

        def initialize(
          stdout:,
          on_failure:,
          reader_failed:,
          header_timeout: -> { HEADER_READ_TIMEOUT },
          body_timeout: -> { BODY_READ_TIMEOUT },
          max_frame_size: MAX_FRAME_SIZE,
          body_read_chunk: BODY_READ_CHUNK
        )
          @stdout_reader = stdout
          @on_failure = on_failure
          @reader_failed = reader_failed
          @header_timeout = header_timeout
          @body_timeout = body_timeout
          @max_frame_size = max_frame_size
          @body_read_chunk = body_read_chunk
        end

        def read_frame
          content_length = read_content_length
          return nil if content_length.nil? || @reader_failed.call

          # Issue #601: a non-positive or oversized wire-supplied
          # Content-Length means corrupt framing — fail the reader
          # instead of parking on an unbounded blocking read.
          if content_length <= 0 || content_length > @max_frame_size
            @on_failure.call("LSP server sent invalid Content-Length: #{content_length} " \
                             "(must be > 0 and <= #{@max_frame_size})")
            return nil
          end

          read_body_with_deadline(content_length)
        end

        # Deadline-bounded header line read (byte-at-a-time avoids over-reading body bytes, issue #697).
        def read_header_line_with_deadline
          stdout = @stdout_reader.call
          return read_bounded_gets(stdout) unless stdout.respond_to?(:read_nonblock)

          line = String.new(encoding: Encoding::ASCII_8BIT)
          deadline = nil
          until line.end_with?("\n")
            remaining = deadline && (deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC))
            remaining = 0 if remaining&.negative?
            begin
              ready = IO.select([stdout], nil, nil, remaining) # rubocop:disable Lint/IncompatibleIoSelectWithFiberScheduler
            rescue TypeError
              return read_bounded_gets(stdout)
            end
            if ready.nil?
              @on_failure.call("LSP response header read timed out after #{@header_timeout.call}s")
              return nil
            end

            byte = begin
              stdout.read_nonblock(1, exception: false)
            rescue IOError
              return nil # rubocop:disable Lint/NoReturnInBeginEndBlocks -- EOF/closed pipe unwinds frame read
            end
            case byte
            when :wait_readable then next
            when nil then return nil
            else
              deadline ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) + @header_timeout.call
              line << byte
              if line.bytesize > MAX_HEADER_LINE_BYTES
                @on_failure.call("LSP response header line exceeded #{MAX_HEADER_LINE_BYTES} bytes")
                return nil
              end
            end
          end
          line
        end

        # Deadline-bounded exact read of a frame body (issue #631).
        def read_body_with_deadline(length)
          stdout = @stdout_reader.call
          body = String.new(encoding: Encoding::ASCII_8BIT)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @body_timeout.call

          while body.bytesize < length
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            # IO.select is deliberate: the reader runs on its own Thread, not a
            # Fiber scheduler, so the scheduler-compatibility cop does not apply.
            if remaining <= 0 || IO.select([stdout], nil, nil, remaining).nil? # rubocop:disable Lint/IncompatibleIoSelectWithFiberScheduler
              @on_failure.call("LSP response body read timed out after #{@body_timeout.call}s " \
                               "(#{body.bytesize}/#{length} bytes)")
              return nil
            end

            begin
              chunk = stdout.readpartial([length - body.bytesize, @body_read_chunk].min)
            rescue EOFError
              @on_failure.call("LSP server closed connection mid-body (#{body.bytesize}/#{length} bytes)")
              return nil
            end
            if chunk.nil? || chunk.empty?
              @on_failure.call("LSP server closed connection mid-body (#{body.bytesize}/#{length} bytes)")
              return nil
            end

            body << chunk
            # Treat body_read_timeout as an inactivity deadline so slow,
            # continuously streaming frames succeed while true stalls time out.
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @body_timeout.call
          end

          body.bytesize == length ? body : nil
        end

        private

        def read_bounded_gets(stdout)
          line = if stdout.is_a?(IO) || stdout.is_a?(StringIO) || stdout.method(:gets).arity != 0
                   stdout.gets("\n", MAX_HEADER_LINE_BYTES + 1)
                 else
                   stdout.gets
                 end
          if line && line.bytesize > MAX_HEADER_LINE_BYTES
            @on_failure.call("LSP response header line exceeded #{MAX_HEADER_LINE_BYTES} bytes")
            return nil
          end
          line
        end

        def read_content_length
          content_length = nil
          header_count = 0
          loop do
            header_line = read_header_line_with_deadline
            break if header_line.nil?

            stripped = header_line.strip
            break if stripped.empty?

            header_count += 1
            if header_count > MAX_HEADER_COUNT
              @on_failure.call("LSP server sent too many headers (> #{MAX_HEADER_COUNT})")
              return nil
            end

            next unless stripped.downcase.start_with?("content-length:")

            if content_length
              @on_failure.call("LSP server sent duplicate Content-Length header")
              break
            end

            raw_length = stripped.split(":", 2).last.strip
            unless raw_length.match?(/\A\d+\z/)
              @on_failure.call("LSP server sent invalid Content-Length: #{raw_length.inspect} (must be digits only)")
              break
            end
            content_length = raw_length.to_i
          end
          content_length
        end
      end
    end
  end
end
