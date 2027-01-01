# frozen_string_literal: true

require "fileutils"
require "time"
require_relative "../log"
require_relative "../platform"
require_relative "../security/redactor"

module Rubik
  module REPL
    # Windows consoles raise Errno::EBADF when the console handle goes stale or
    # detached (io/console Win32 GetConsoleMode/SetConsoleMode, Reline's
    # IOGate); Linux surfaces EPIPE or EINVAL for the analogous failure. These
    # are transient console failures. Readline retries are logged individually;
    # best-effort notices still use the rate-limited path.
    module ConsoleIoErrors
      TRANSIENT = [Errno::EBADF, Errno::EPIPE, Errno::EINVAL].freeze
      CRASH_LOG_LIMIT = 1024 * 1024
      NOFOLLOW = defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0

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

      def record_read_failure(error)
        diagnostic = Rubik::Security::Redactor.redact(describe(error))
        Rubik::Log.warn(:repl, diagnostic)
        append_crash_log("#{Time.now.utc.iso8601} #{diagnostic}\n")
      rescue StandardError => e
        # A full disk or unwritable home must never prevent recovery or exit.
        Rubik::Log.warn(:repl, "Could not record console failure (#{e.class})")
      end

      def append_crash_log(entry)
        directory = File.join(Rubik::Platform.home_dir, ".rubik")
        FileUtils.mkdir_p(directory, mode: 0o700)
        path = File.join(directory, "crash.log")
        # Serialize rotation and append across interactive sessions.
        File.open("#{path}.lock", File::RDWR | File::CREAT | NOFOLLOW, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          File.rename(path, "#{path}.1") if File.exist?(path) && File.size(path) + entry.bytesize > CRASH_LOG_LIMIT
          File.open(path, File::WRONLY | File::APPEND | File::CREAT | NOFOLLOW, 0o600) { |file| file.write(entry) }
        end
      end
    end
  end
end
