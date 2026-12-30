# frozen_string_literal: true

require "open3"
require "json"
require_relative "../errors"
require_relative "../platform"
require_relative "../log"
require_relative "transport/read_framer"
require_relative "transport/correlation"
require_relative "transport/message_writer"

module Rubik
  module LSP
    # JSON-RPC-over-stdio transport for LSP::Client (issue #470): process
    # spawn/teardown, the framed reader thread, the request/response
    # correlation registry and thread-safe writes. Protocol concerns stay in
    # Client. stop is the exact inverse of start: every resource is retracted
    # in LIFO order and a failing inverse never aborts the unwind.
    class Transport
      class RequestError < Rubik::Error
        attr_reader :reason

        def initialize(reason, message)
          @reason = reason
          super(message)
        end
      end

      WRITE_TIMEOUT = MessageWriter::WRITE_TIMEOUT
      WAIT_JOIN_TIMEOUT = 2.0
      MAX_FRAME_SIZE = ReadFramer::MAX_FRAME_SIZE
      BODY_READ_TIMEOUT = ReadFramer::BODY_READ_TIMEOUT
      HEADER_READ_TIMEOUT = ReadFramer::HEADER_READ_TIMEOUT
      BODY_READ_CHUNK = ReadFramer::BODY_READ_CHUNK

      attr_reader :mutex, :cv, :running

      def initialize(root_dir:, on_message:)
        @root_dir = root_dir
        @on_message = on_message
        @running = false
        @crashed = false
        @req_id = 0
        @stdin = nil
        @stdout = nil
        @stderr = nil
        @wait_thr = nil
        @server_identity = nil
        @reader_thr = nil
        @stderr_drain = nil
        @reader_alive = false
        @mutex = Mutex.new
        @write_mutex = Mutex.new
        @cv = ConditionVariable.new
        @responses = {}
        @pending_requests = {}
        @reader_failure = nil
        @read_framer = build_read_framer
        @correlation = build_correlation
        @message_writer = build_message_writer
      end

      # Spawn the server process for +argv+ (already resolved to an absolute
      # binary by the caller), install the reader thread and the stderr
      # drain. Returns true; all failures raise and are handled by the
      # caller's handshake rescue.
      def spawn(argv)
        argv = Rubik::Platform::Spawn.prepare_argv(argv)
        Rubik::Platform::Spawn.validate_chdir!(@root_dir, context: "LSP server")
        Rubik::Platform::Spawn.validate_binary!(argv.first, context: "LSP server")
        begin
          @stdin, @stdout, @stderr, @wait_thr = Open3.popen3(sanitized_spawn_env, *argv, chdir: @root_dir)
        rescue Errno::ENOENT, Errno::ENOTDIR => e
          raise Rubik::Platform::SpawnError, "LSP spawn failed for #{argv.first}: #{e.class}: #{e.message}"
        end
        @server_identity = Rubik::Platform.process_identity(@wait_thr.pid)
        # Binary mode: preserve byte-exact LSP Content-Length framing on Windows.
        @stdin.binmode
        @stdout.binmode
        @running = false
        @crashed = false
        @reader_alive = false

        start_reader_thread
        # An unread stderr pipe fills its OS buffer (~64KB) and blocks the
        # server itself mid-write; drain continuously, discard content.
        @stderr_drain = Rubik::Platform::IoDrain.start(@stderr)
        true
      end

      # Bounded tail of what the child itself wrote to stderr (issue #1307);
      # survives #stop so the client's failure log can quote it.
      def stderr_tail
        @stderr_drain ? @stderr_drain.tail : []
      end

      def failure_summary(error)
        Rubik::Platform::Spawn.failure_summary(error, stderr_tail)
      end

      # Called by Client after a successful initialize handshake; only then
      # does alive? report true (mirrors the pre-extraction @running = true).
      def mark_running
        @running = true
      end

      def crashed?
        @crashed == true
      end

      def alive?
        return false unless @running
        return false unless @reader_alive

        if @wait_thr
          return false unless @wait_thr.alive?
          return false if @stdin&.closed? || @stdout&.closed?
        end

        true
      end

      # True when a previous spawn left live plumbing that stop must retract
      # before a new spawn (the `@wait_thr&.alive? || @reader_alive` half of
      # Client#start's stop-if condition).
      def stale?
        @wait_thr&.alive? || @reader_alive
      end

      # True when any teardown-able resource exists (the stop guard).
      def resources?
        @wait_thr || @reader_thr
      end

      # PID of the spawned server process, nil when nothing was spawned.
      def server_pid
        @wait_thr&.pid
      end

      # Clear correlation state before a (re)start. Also rewinds the request
      # id counter, mirroring the pre-extraction start() behavior.
      def reset_correlation
        @correlation.reset
      end

      # Full teardown: retract every resource in LIFO order — stderr drain,
      # reader thread, pipes, then the server process tree. A failing
      # inverse must never abort the unwind (half-unwound transport state is
      # worse than a failed close).
      def shutdown
        @running = false
        @crashed = false
        @reader_alive = false
        stderr_drain = @stderr_drain
        @stderr_drain = nil
        shutdown_step("stderr drain stop") { stderr_drain&.stop }

        reader_thr = @reader_thr
        shutdown_step("reader thread kill") { reader_thr&.kill }

        pipes = [@stdin, @stdout, @stderr]
        @stdin = @stdout = @stderr = nil
        pipes.each { |io| shutdown_step("pipe close") { io&.close } }

        @reader_thr = nil
        shutdown_step("reader thread join") { reader_thr&.join(0.5) }

        wait_thr = @wait_thr
        identity = @server_identity
        @wait_thr = nil
        @server_identity = nil
        return unless wait_thr && shutdown_step("waiter alive check") { wait_thr.alive? }

        pid = shutdown_step("waiter pid lookup") { wait_thr.pid }
        shutdown_step("kill_tree") { Rubik::Platform.kill_tree(pid, identity: identity) } if pid
        shutdown_step("waiter join") do
          Rubik::Log.warn(:lsp, "LSP server pid #{pid} did not exit within #{WAIT_JOIN_TIMEOUT}s after kill_tree") if wait_thr.join(WAIT_JOIN_TIMEOUT).nil?
        end
      end

      def send_request(method, params, timeout: 5)
        @correlation.send_request(method, params, timeout: timeout)
      end

      def wait_for_response(req_id, timeout: 5)
        @correlation.wait_for_response(req_id, timeout: timeout)
      end

      def send_notification(method, params)
        msg = {
          jsonrpc: "2.0",
          method: method,
          params: params
        }
        write_message(msg)
      end

      def write_message(msg_hash)
        @message_writer.write_message(msg_hash)
      end

      # Single source for the write deadline; overridable in tests so a
      # non-draining pipe can be exercised without waiting the full 5s.
      def write_timeout
        WRITE_TIMEOUT
      end

      def correlate_response(msg)
        @correlation.correlate_response(msg)
      end

      # Language servers execute project code (e.g. typescript-language-server
      # loads a repo's config/plugins), so an untrusted repository must not
      # inherit host credentials. Shared scrub list with TaskManager, the
      # sandbox driver and MCP stdio (issue #697).
      def sanitized_spawn_env
        Rubik::Platform.credential_free_env
      end

      # Starts (or restarts) the framing reader thread. Public because the
      # spawn phase and the test seam both drive it directly.
      def start_reader_thread
        @reader_alive = true
        @reader_thr = Thread.new do
          while (@running || @reader_alive) && @stdout && !@stdout.closed?
            begin
              body = @read_framer.read_frame
              break unless body

              begin
                parsed = JSON.parse(body)
                dispatch(parsed)
              rescue StandardError => e
                Rubik::Log.warn(:lsp, "Failed to handle message: #{e.class}: #{e.message}")
              end
            rescue IOError, Errno::EPIPE, Errno::ECONNRESET
              break
            rescue StandardError => e
              Rubik::Log.warn(:lsp, "Reader loop error: #{e.class}: #{e.message}")
              next
            end
          end
        ensure
          @mutex.synchronize do
            @crashed = true if @running
            @reader_alive = false
            @running = false
            @reader_failure ||= "LSP response reader stopped before completing the request"
            @cv.broadcast
          end
        end
      end

      private

      def shutdown_step(label)
        yield
      rescue StandardError => e
        Rubik::Log.warn(:lsp, "Transport shutdown #{label} failed: #{e.class}: #{e.message}")
        nil
      end

      def build_read_framer
        ReadFramer.new(
          stdout: -> { @stdout },
          on_failure: ->(message) { record_reader_failure(message) },
          reader_failed: -> { @reader_failure },
          header_timeout: -> { header_read_timeout },
          body_timeout: -> { body_read_timeout }
        )
      end

      def build_correlation
        Correlation.new(
          mutex: @mutex,
          cond_var: @cv,
          responses: @responses,
          pending_requests: @pending_requests,
          next_req_id: -> { @req_id += 1 },
          reset_req_id: -> { @req_id = 0 },
          reader_failure: -> { @reader_failure },
          clear_reader_failure: -> { @reader_failure = nil },
          write_message: ->(msg) { write_message(msg) },
          send_notification: ->(method, params) { send_notification(method, params) },
          error_class: RequestError
        )
      end

      def build_message_writer
        MessageWriter.new(
          stdin: -> { @stdin },
          write_mutex: @write_mutex,
          write_timeout: -> { write_timeout },
          on_write_failure: ->(message) { handle_write_failure(message) }
        )
      end

      def handle_write_failure(message)
        @mutex.synchronize do
          @reader_failure ||= message
          @running = false
          @crashed = true if @wait_thr
          @cv.broadcast
        end
      end

      def read_header_line_with_deadline
        @read_framer.read_header_line_with_deadline
      end

      # Single source for the header deadline; overridable in tests so a
      # stalled header can be exercised without waiting the full 5s.
      def header_read_timeout
        HEADER_READ_TIMEOUT
      end

      def read_body_with_deadline(length)
        @read_framer.read_body_with_deadline(length)
      end

      def record_reader_failure(message)
        @mutex.synchronize do
          next if @reader_failure

          @reader_failure = message
        end
      end

      # Single source for the body deadline; overridable in tests so a stalled
      # pipe can be exercised without waiting the full 5s.
      def body_read_timeout
        BODY_READ_TIMEOUT
      end

      # Responses are correlated inside the transport; every other message
      # (server requests, notifications such as publishDiagnostics) is
      # protocol and goes to the Client via the on_message callback.
      def dispatch(msg)
        if msg.key?("id") && !msg.key?("method")
          correlate_response(msg)
        else
          @on_message.call(msg)
        end
      end
    end
  end
end
