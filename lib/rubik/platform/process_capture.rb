# frozen_string_literal: true

require "open3"
require "timeout"
require_relative "../log"

module Rubik
  module Platform
    # Synchronous popen3 capture-to-string with dual reader-thread drain,
    # deadline watchdog, and nonblocking deadline-bounded pipe writes.
    # Included into Platform::Process.
    module ProcessCapture
      # Default swallowed-IO-error observer for the popen3 drain core
      # (issue #444): reader-thread deaths are visible via Log.debug while
      # stdin-close and reader-thread kill failures stay silent teardown noise.
      DEFAULT_ON_IO_ERROR = lambda do |event, error|
        case event
        when :stdout_read
          Rubik::Log.debug(:platform, "stdout read failed during process execution: #{error.class}: #{error.message}")
        when :stderr_read
          Rubik::Log.debug(:platform, "stderr read failed during process execution: #{error.class}: #{error.message}")
        end
      end

      # Grace window after closing a truncated pipe's read end; the blocked
      # reader normally dies immediately on the IOError, this bounds the wait
      # before the reader thread is force-killed (issue #773).
      DRAIN_REAP_SECONDS = 0.2

      # Single-homed popen3 + dual reader-thread drain core (issue #444):
      # executes a command via Open3.popen3 with timeout, concurrent
      # stdout/stderr drain (prevents the OS pipe buffer from filling and
      # deadlocking the child), signal exit status mapping, and automatic
      # process-tree termination on timeout.
      def popen_capture(*args, timeout: 15, chdir: Dir.pwd, timeout_message: nil, error_message: nil, on_io_error: nil)
        on_io_error ||= DEFAULT_ON_IO_ERROR
        start_time = Time.now
        deadline = monotonic_now + timeout.to_f
        stdout_str = ""
        stderr_str = ""
        exit_code = 127
        pid = nil
        child_identity = nil
        deadline_hit = [false]
        timed_out = false

        begin
          # Open3 never validates chdir:, so a missing directory would surface
          # as a bare Errno::ENOENT that reads like a missing binary (#1307).
          Spawn.validate_chdir!(chdir, context: "capture command")
          spawn_args = prepare_capture_args(args)
          spawn_opts = { chdir: chdir }
          spawn_opts[:pgroup] = true unless windows?
          Open3.popen3(*spawn_args, **spawn_opts) do |stdin, stdout, stderr, wait_thr|
            pid = wait_thr.pid if wait_thr.respond_to?(:pid)
            child_identity = process_identity(pid)
            watchdog = spawn_deadline_watchdog(pid, timeout, child_identity, deadline_hit)
            t_out, t_err = start_drain_threads(stdin, stdout, stderr, on_io_error)
            stdout_str, stderr_str, exit_code, drain_truncated =
              collect_drained_output(t_out, t_err, wait_thr, watchdog, on_io_error,
                                     stdout: stdout, stderr: stderr, deadline: deadline, pid: pid)
            deadline_hit[0] ||= drain_truncated
          end
          raise Timeout::Error, "execution expired" if deadline_hit[0]
        rescue Timeout::Error
          timed_out = true
          kill_tree(pid, identity: child_identity) if pid
          stderr_str = timeout_message || "Execution timed out after #{timeout} seconds"
          exit_code = 124
        rescue Errno::ENOENT => e
          stderr_str = "Binary not found: #{e.message}"
          exit_code = 127
        rescue SpawnError => e
          # Preserve 127 semantics for missing chdir / vanished executable
          # raised by Platform::Spawn before Open3 is invoked (#1310).
          stderr_str = e.message
          exit_code = 127
        rescue StandardError => e
          msg_prefix = error_message ? "#{error_message}: " : "Execution error: "
          stderr_str = "#{msg_prefix}#{e.message}"
          exit_code = 1
        end

        duration = Time.now - start_time
        {
          ok: exit_code.zero?,
          exit_code: exit_code,
          stdout: stdout_str,
          stderr: stderr_str,
          output: [stdout_str, stderr_str].reject(&:empty?).join("\n"),
          duration: duration.round(4),
          pid: pid,
          timed_out: timed_out || deadline_hit[0]
        }
      end

      # Deadline-bounded write to a (possibly blocking) pipe: converts a
      # never-draining reader into an Errno::EPIPE raise after `timeout` seconds.
      def write_until(io, text, timeout: 5.0)
        deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + timeout.to_f
        text = text.to_s
        until text.empty?
          written = io.write_nonblock(text, exception: false)
          case written
          when :wait_writable
            remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            raise Errno::EPIPE, "pipe write exceeded #{timeout}s deadline" if remaining <= 0

            io.wait_writable(remaining) or raise Errno::EPIPE, "pipe write exceeded #{timeout}s deadline"
          when Integer
            text = text.byteslice(written..)
          end
        end
        nil
      end

      private

      def prepare_capture_args(args)
        env = args.first.is_a?(Hash) ? [args.first] : []
        cmd = env.empty? ? args : args.drop(1)
        opts = cmd.size >= 2 && cmd.last.is_a?(Hash) ? [cmd.last] : []
        cmd = cmd[0...-1] unless opts.empty?

        if cmd.first.is_a?(Array) && cmd.first.size == 2
          exe = Spawn.normalize_binary(cmd.first[0].to_s)
          Spawn.validate_binary!(exe, context: "capture command")
          return env + [[exe, cmd.first[1]], *cmd.drop(1)] + opts
        end

        # Only normalize/validate shell-free array invocations (2+ elements).
        # Single-string commands may be shell strings containing flags or redirections.
        return args unless cmd.size >= 2

        prepared = Spawn.prepare_argv(cmd)
        Spawn.validate_binary!(prepared.first, context: "capture command")
        env + prepared + opts
      end

      def spawn_deadline_watchdog(pid, timeout, child_identity, deadline_hit)
        Thread.new(pid, timeout.to_f, child_identity) do |w_pid, w_deadline, w_identity|
          slept = false
          begin
            sleep w_deadline
            slept = true
            deadline_hit[0] = true if identity_unchanged?(w_pid, w_identity) && process_alive?(w_pid)
            kill_tree(w_pid, identity: w_identity)
          rescue StandardError => e
            if slept
              deadline_hit[0] = true
              Rubik::Log.warn(:platform, "popen_capture deadline kill failed for pid #{w_pid}: " \
                                         "#{e.class}: #{e.message}")
            end
          end
        end
      end

      def start_drain_threads(stdin, stdout, stderr, on_io_error)
        begin
          stdin.close
        rescue StandardError => e
          on_io_error.call(:stdin_close, e)
        end
        t_out = Thread.new do
          stdout.read
        rescue StandardError => e
          on_io_error.call(:stdout_read, e)
          ""
        end
        t_err = Thread.new do
          stderr.read
        rescue StandardError => e
          on_io_error.call(:stderr_read, e)
          ""
        end
        [t_out, t_err]
      end

      def collect_drained_output(t_out, t_err, wait_thr, watchdog, on_io_error,
                                 stdout: nil, stderr: nil, deadline: nil, pid: nil)
        truncated = false
        begin
          status = wait_thr.value
          code = status.exitstatus || (status.signaled? ? (128 + (status.termsig || 1)) : 1)
          out, out_truncated = drain_value(t_out, stdout, deadline)
          err, err_truncated = drain_value(t_err, stderr, deadline)
          truncated = out_truncated || err_truncated
          kill_process_group(pid) if truncated
        ensure
          cancel_watchdog(watchdog)
          stop_drain_thread(t_out, :stdout_kill, on_io_error)
          stop_drain_thread(t_err, :stderr_kill, on_io_error)
        end
        [out, err, code, truncated]
      end

      def drain_value(thread, io, deadline)
        return [thread.value.to_s, false] if deadline.nil?

        return [thread.value.to_s, false] if thread.join([deadline - monotonic_now, 0.0].max)

        close_quietly(io)
        thread.join(DRAIN_REAP_SECONDS)
        thread.kill if thread.alive?
        [String.new, true]
      end

      def close_quietly(io)
        io&.close
      rescue StandardError
        nil
      end

      def monotonic_now
        ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      end

      def cancel_watchdog(watchdog)
        watchdog&.kill
      rescue StandardError
        nil
      end

      def stop_drain_thread(thread, event, on_io_error)
        thread.kill
      rescue StandardError => e
        on_io_error.call(event, e)
      end
    end
  end
end
