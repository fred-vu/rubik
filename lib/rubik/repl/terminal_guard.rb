# frozen_string_literal: true

require "monitor"
require_relative "../errors"
require_relative "../ui/capability"
require_relative "console_io_errors"

module Rubik
  module REPL
    # Guard protecting Reline input buffer and screen from async notices (Plan 105).
    # When reading, clears the line, prints, and calls Reline.redisplay.
    class TerminalGuard
      include MonitorMixin

      # #686: a quiet stream session has no prompt to flush the inbox; keep
      # only the newest N and account for the rest at flush time.
      QUIET_INBOX_LIMIT = 100

      attr_accessor :quiet, :output, :reline

      def initialize(output: $stdout, reline: Reline, quiet: false, dmesg: nil)
        super()
        @output = output
        @reline = reline
        @dmesg = dmesg
        @wakeup_failure_logged = false
        @quiet = quiet
        @reading = false
        @collecting = false
        @inbox = []
        @inbox_dropped = 0
        @write_monitor = Monitor.new
      end

      def reading?
        synchronize { @reading }
      end

      def with_reading
        synchronize { @reading = true }
        yield
      ensure
        synchronize { @reading = false }
      end

      def print_safe_notice(text, force: false)
        return false if text.nil? || text.to_s.empty?

        clean_text = Rubik::UI::Capability.strip_ansi(text.to_s).sub(/\A\n+/, "")
        buffered, reading = synchronize do
          if @quiet && !force
            @inbox << clean_text
            if @inbox.size > QUIET_INBOX_LIMIT
              @inbox.shift
              @inbox_dropped += 1
            end
            [true, false]
          else
            [false, @reading]
          end
        end
        return false if buffered

        write_notices([clean_text], reading: reading)
        true
      end

      def quiet?
        synchronize { @quiet }
      end

      def inbox
        synchronize { @inbox.dup }
      end

      def flush_notices!
        items, reading = synchronize do
          next [nil, false] if @inbox.empty? && @inbox_dropped.zero?

          drained = @inbox.dup
          dropped = @inbox_dropped
          @inbox.clear
          @inbox_dropped = 0
          [dropped.positive? ? ["…#{dropped} more notice(s) suppressed", *drained] : drained, @reading]
        end
        return false if items.nil?

        write_notices(items, reading: reading)
        true
      end

      # Without line_buffer we cannot prove that injecting Enter is safe.
      def idle_and_empty?
        synchronize { @reading && line_buffer_available? && empty_line? }
      end

      # Plan 109: Reline's IO gates poll the ungetc buffer. Check the line and
      # inject Enter under the same monitor, then log failures outside it.
      def safe_wakeup!
        failure = synchronize do
          return false if @collecting || !@reading
          next Rubik::StateError.new("wakeup requires Reline.line_buffer") unless line_buffer_available?
          return false unless empty_line?
          next Rubik::StateError.new("wakeup requires Reline.ungetc") unless @reline.respond_to?(:ungetc)

          @reline.ungetc("\n".ord)
          return true
        rescue StandardError => e
          raise unless ConsoleIoErrors.transient?(e)

          e
        end
        log_wakeup_failure(failure)
        false
      end

      # Plan 109: paste collectors (explicit !paste block, paste-burst
      # join) set this so a reactive wake can never inject a blank Enter
      # into the user's pasted text — the wake defers to the next regular
      # prompt instead.
      def with_collecting
        synchronize { @collecting = true }
        yield
      ensure
        synchronize { @collecting = false }
      end

      private

      def line_buffer_available? = @reline.respond_to?(:line_buffer)
      def empty_line? = @reline.line_buffer.to_s.strip.empty?

      def log_wakeup_failure(error)
        synchronize do
          return if @wakeup_failure_logged

          @wakeup_failure_logged = true
        end
        ConsoleIoErrors.log_once(:wakeup, error)
        @dmesg&.log(:repl, :warn, "wakeup failed: #{error.class}: #{error.message}")
      end

      # Terminal writes happen outside the monitor (issue #635): a blocked
      # stdout must not stall every thread waiting on guard state.
      def write_notices(items, reading:)
        # Re-check under the guard monitor: with_reading does not hold it across the user's read, so the caller's flag can be stale (#635).
        effective_reading = reading && synchronize { @reading }
        ConsoleIoErrors.notice_write(:terminal_notice_write) do
          @write_monitor.synchronize do
            @output.print "\r\e[2K" if effective_reading
            items.each { |item| @output.puts item.to_s }
            redisplay_cleanly if effective_reading
            @output.flush if @output.respond_to?(:flush)
          end
        end
      end

      def redisplay_cleanly
        if @reline.respond_to?(:line_editor) && @reline.line_editor
          le = @reline.line_editor
          le.send(:clear_rendered_screen_cache) if le.respond_to?(:clear_rendered_screen_cache, true)
        end
        @reline.redisplay if @reline.respond_to?(:redisplay)
      rescue StandardError
        nil
      end
    end
  end
end
