# frozen_string_literal: true

require "open3"
require "timeout"
require_relative "process_capture"

module Rubik
  module Platform
    # Process and environment management (e.g. kill_tree, popen_capture).
    # Synchronous popen3 capture & pipe writes live in ProcessCapture;
    # tree termination, descendant discovery, and liveness probes stay here.
    module Process
      include ProcessCapture

      def self.included(base)
        base.extend self
      end

      KILL_TREE_GRACE_SECONDS = 0.2
      TASKLIST_TIMEOUT_SECONDS = 2.0

      # PATH-resolved process helpers are a trust boundary: a poisoned PATH
      # could make `pgrep`/`ps` print attacker-chosen PIDs into the kill list.
      # The /proc path below is primary; these absolute locations are the only
      # fallback, and every capture is deadline-bounded.
      HELPER_LOCATIONS = {
        "pgrep" => ["/usr/bin/pgrep", "/bin/pgrep", "/usr/sbin/pgrep", "/sbin/pgrep"],
        "ps" => ["/usr/bin/ps", "/bin/ps", "/usr/sbin/ps", "/sbin/ps"]
      }.freeze
      HELPER_CAPTURE_TIMEOUT_SECONDS = 0.5

      def kill_tree(pid, identity: nil)
        return unless pid&.positive?

        if windows?
          begin
            system("taskkill", "/F", "/T", "/PID", pid.to_s, out: File::NULL, err: File::NULL)
          rescue StandardError
            nil
          end
        else
          # PID reuse guard: a mismatch means the PID now names a different
          # process — signal nothing rather than kill an unrelated process.
          expected = identity || process_identity(pid)
          return unless identity_unchanged?(pid, expected)

          targets = (descendant_pids(pid) + [pid]).uniq
          identities = targets.to_h { |tpid| [tpid, process_identity(tpid)] }
          signal_all(targets, "TERM", identities)

          deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + KILL_TREE_GRACE_SECONDS
          still_alive = targets
          until ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) >= deadline
            still_alive = targets.select { |tpid| process_alive?(tpid) && identity_unchanged?(tpid, identities[tpid]) }
            break if still_alive.empty?

            sleep 0.01
          end
          signal_all(still_alive, "KILL", identities)
        end
      end

      # Collect all descendant process IDs recursively (leaves first).
      def descendant_pids(pid)
        return [] unless pid&.positive?

        collected = []
        queue = [pid]
        until queue.empty?
          curr = queue.shift
          children = direct_child_pids(curr)
          children.each do |cpid|
            next if collected.include?(cpid) || cpid == pid

            collected << cpid
            queue << cpid
          end
        end
        collected.reverse
      rescue StandardError
        []
      end

      # Three-valued liveness probe: :alive, :dead, or :unknown when the
      # platform cannot answer (e.g. Ruby builds without signal 0).
      def process_liveness(pid)
        return :dead unless pid.is_a?(Integer) && pid.positive?
        return windows_process_liveness(pid) if windows?

        ::Process.kill(0, pid)
        :alive
      rescue Errno::ESRCH
        :dead
      rescue Errno::EPERM
        :alive
      rescue StandardError, NotImplementedError
        :unknown
      end

      # /proc/<pid>/stat field 22 (starttime) is fixed for a process's whole
      # lifetime, so it distinguishes the original child from a recycled PID.
      def process_identity(pid)
        return nil unless pid&.positive?

        stat = File.read("/proc/#{pid}/stat")
        stat.rpartition(")")[2].to_s.split[19]
      rescue StandardError
        nil
      end

      # Kill the child's dedicated process group (spawned with pgroup: true).
      # Public so callers that spawn a dedicated process group can signal the
      # whole group through one SSOT helper.
      def kill_process_group(pid)
        return unless pid&.positive?
        return if windows?
        return if pid == ::Process.getpgrp

        ::Process.kill("KILL", -pid)
      rescue StandardError
        nil
      end

      private

      def signal_all(pids, sig, identities = {})
        pids.each do |tpid|
          next unless identity_unchanged?(tpid, identities[tpid])

          ::Process.kill(sig, tpid)
        rescue StandardError
          nil
        end
      end

      # tasklist ships with every Windows install; resolve it under
      # SystemRoot rather than PATH (same trust rule as capture_helper).
      def windows_process_liveness(pid)
        exe = File.join(ENV.fetch("SystemRoot", "C:\\Windows"), "System32", "tasklist.exe")
        return :unknown unless File.executable?(exe)

        out = Timeout.timeout(TASKLIST_TIMEOUT_SECONDS) do
          Open3.capture2(exe, "/FI", "PID eq #{pid}", "/NH", "/FO", "CSV", err: File::NULL).first
        end
        out.to_s.match?(/"#{pid}"/) ? :alive : :dead
      rescue StandardError
        :unknown
      end

      def process_alive?(pid)
        process_liveness(pid) == :alive
      end

      def identity_unchanged?(pid, identity)
        identity.nil? || process_identity(pid) == identity
      end

      # Never resolve a process helper through PATH: a poisoned PATH would let
      # a fake `pgrep` inject arbitrary PIDs into the kill list. Only known
      # absolute locations are eligible, and each capture is bounded so a
      # hung helper cannot stall teardown.
      def capture_helper(name, *)
        helper = HELPER_LOCATIONS.fetch(name, []).find { |path| File.executable?(path) }
        return nil unless helper

        Timeout.timeout(HELPER_CAPTURE_TIMEOUT_SECONDS) do
          out, = Open3.capture2(helper, *, err: File::NULL)
          out
        end
      rescue StandardError
        nil
      end

      def direct_child_pids(pid)
        proc_pids = proc_direct_child_pids(pid)
        return proc_pids unless proc_pids.nil?

        out = capture_helper("pgrep", "-P", pid.to_s)
        return out.lines.map(&:to_i).reject(&:zero?) unless out.nil?

        out = capture_helper("ps", "--ppid", pid.to_s, "-o", "pid=")
        return out.lines.map(&:to_i).reject(&:zero?) unless out.nil?

        []
      rescue StandardError
        []
      end

      # Returns an Array of child PIDs when /proc/<pid>/task/*/children is
      # readable (including [] for a leaf process), or nil when /proc is
      # unavailable so callers can fall back to pgrep/ps.
      def proc_direct_child_pids(pid)
        task_dir = "/proc/#{pid}/task"
        return nil unless File.directory?(task_dir)

        pids = []
        proc_available = false
        Dir.glob("#{task_dir}/*/children").each do |path|
          content = begin
            File.read(path)
          rescue StandardError
            nil
          end
          next unless content

          proc_available = true
          pids.concat(content.split.map(&:to_i))
        end
        proc_available ? pids.reject(&:zero?) : nil
      end

      extend self
    end
  end
end
