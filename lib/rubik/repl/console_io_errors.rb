# frozen_string_literal: true

require_relative "../log"

module Rubik
  module REPL
    # Windows consoles raise Errno::EBADF when the console handle goes stale or
    # detached (io/console Win32 GetConsoleMode/SetConsoleMode, Reline's
    # IOGate); Linux surfaces EPIPE or EINVAL for the analogous failure. These
    # are transient console failures, never prompt-loop bugs, so every prompt
    # site guards them narrowly and logs once instead of escaping.
    module ConsoleIoErrors
      TRANSIENT = [Errno::EBADF, Errno::EPIPE, Errno::EINVAL].freeze

      module_function

      def transient?(error)
        error.instance_of?(IOError) || TRANSIENT.any? { |klass| error.is_a?(klass) }
      end

      # Rate-limited: an operator must see the first occurrence, not a flood.
      def log_once(key, error)
        Rubik::Log.warn_once(key, :repl, "#{error.class}: #{error.message}")
        nil
      end

      # Notice/echo writes must never raise out of the prompt loop. Anything
      # that is not a transient console failure still propagates: a real bug
      # must stay visible instead of being swallowed here.
      def notice_write(key)
        yield
      rescue StandardError => e
        raise unless transient?(e)

        log_once(key, e)
      end

      # The prompt loop prints one opaque line for the operator; the log keeps
      # the first frames so the next occurrence is diagnosable.
      def describe(error, frames: 5)
        trace = Array(error.backtrace).first(frames).map { |line| "  #{line}" }
        message = error.message.to_s
        header = message.empty? ? error.class.to_s : "#{error.class}: #{message}"
        ([header] + trace).join("\n")
      end
    end
  end
end
