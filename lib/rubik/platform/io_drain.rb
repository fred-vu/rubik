# frozen_string_literal: true

require_relative "../log"

module Rubik
  module Platform
    # Continuously drains a child-process IO (stderr) so a chatty child never
    # fills the OS pipe buffer (~64KB) and deadlocks writing diagnostics while
    # the parent waits on stdout. Content is discarded apart from a bounded
    # tail (see #tail) that lets a caller quote the child's own last words
    # when the spawn or handshake fails (issue #1307); the optional on_line
    # observer still forwards each drained line when given. Lifecycle
    # contract mirrors the existing reader threads (MCP stdio, LSP stdout):
    # kill + bounded join, never raises from #stop.
    class IoDrain
      JOIN_TIMEOUT = 0.5
      # Bounded tail sink: room for a shim's "The system cannot find the path
      # specified." plus a traceback head, never unbounded however chatty.
      TAIL_LIMIT = 20

      def self.start(io, on_line: nil)
        new(io, on_line: on_line).tap(&:start)
      end

      def initialize(io, on_line: nil)
        @io = io
        @on_line = on_line
        @thread = nil
        @stopped = false
        @tail = []
        @tail_mutex = Mutex.new
      end

      # Last TAIL_LIMIT drained lines, chronological. Survives #stop so a
      # caller can still read the child's diagnostic after teardown.
      def tail
        @tail_mutex.synchronize { @tail.dup }
      end

      def start
        @stopped = false
        @thread = Thread.new do
          while (line = @io.gets("\n", 4096))
            remember(line)
            @on_line&.call(line)
          end
        rescue IOError, Errno::EBADF, Errno::EPIPE => e
          # Expected while #stop closes the pipes underneath us. Any other
          # time it is the watchdog dying while the child may still flood
          # the pipe — the exact deadlock this class exists to prevent —
          # so it must leave a trace.
          Rubik::Log.warn(:platform, "[rubik] stderr drain died unexpectedly (#{e.class}: #{e.message})") unless @stopped
        end
        self
      end

      def stop
        @stopped = true
        thread = @thread
        @thread = nil
        return unless thread

        thread.kill
        thread.join(JOIN_TIMEOUT)
        nil
      end

      private

      def remember(line)
        text = line.to_s.chomp
        @tail_mutex.synchronize do
          @tail << text
          @tail.shift while @tail.size > TAIL_LIMIT
        end
      end
    end
  end
end
