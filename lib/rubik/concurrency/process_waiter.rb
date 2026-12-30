# frozen_string_literal: true

require "English"
require_relative "errors"

module Rubik
  module Concurrency
    # process_wait hook body. Fast path: a WNOHANG poll satisfies callers
    # that only probe (Process.detach, waitpid(WNOHANG)) without a thread.
    # Blocking path: delegates to the loop's bounded ProcessWaiter::Pool so
    # concurrent subprocesses never spawn unbounded OS threads, while
    # shutdown cleanly drains queued waiters and interrupts/kills active ones.
    # Never waits on -1 (that would race Open3's per-child wait_thr reapers).
    #
    # Errno::ECHILD means someone else (usually the Open3 wait thread that
    # spawned the child) reaped the pid first; returning nil forever would
    # make the VM spin on the dead pid, so a truthy StatusLike stands in.
    module ProcessWaiter
      # Bounded worker pool for blocking Process.wait(pid) calls (issue #1344).
      # Mirrors DnsPool: workers run blocking OS waits off the event-loop
      # thread and deliver Process::Status (or StatusLike / Exception) back
      # to the parked fiber via EventLoop#unpark.
      class Pool
        DEFAULT_MAX_WORKERS = 8
        JOIN_TIMEOUT = 0.1

        attr_reader :max_workers

        def initialize(loop, max_workers: DEFAULT_MAX_WORKERS, join_timeout: JOIN_TIMEOUT)
          raise ArgumentError, "max_workers must be >= 1, got #{max_workers.inspect}" unless max_workers.to_i >= 1

          @loop = loop
          @max_workers = max_workers.to_i
          @join_timeout = join_timeout
          @mutex = ::Mutex.new
          @cv = ::ConditionVariable.new
          @pending = []
          @workers = []
          @idle_workers = 0
          @active_jobs = {}
          @closed = false
        end

        def worker_count
          @mutex.synchronize { @workers.count(&:alive?) }
        end

        def wait(pid)
          fiber = ::Fiber.current
          blocker = ::Object.new
          @mutex.synchronize do
            raise Interrupted, "process waiter shut down" if @closed

            @pending << [pid, fiber, blocker]
            spawn_worker_locked if @idle_workers.zero? && @workers.size < @max_workers
            @cv.signal
          end
          value = @loop.park(blocker)
          raise value if value.is_a?(::Exception)

          value
        end

        # Idempotent teardown; never raises.
        # 1. Marks closed and drains all queued (not-yet-started) waiters.
        # 2. Wakes idle workers and joins active workers up to a shared deadline.
        # 3. Kills straggler workers blocked mid-Process.wait and unparks their
        #    fibers with Interrupted so no fiber or worker thread hangs.
        def shutdown
          queued = nil
          workers = nil
          @mutex.synchronize do
            return if @closed

            @closed = true
            queued = @pending.dup
            @pending.clear
            workers = @workers.dup
            @workers.clear
            @cv.broadcast
          end

          err = Interrupted.new("process waiter shut down")
          queued.each { |(_pid, fiber, blocker)| deliver_result(blocker, fiber, err) }

          join_or_kill_workers(workers, err)
        rescue StandardError => e
          Rubik::Log.warn(:concurrency, "process waiter shutdown error: #{e.class}: #{e.message}")
          nil
        end

        private

        def spawn_worker_locked
          thread = ::Thread.new { worker_loop }
          thread.report_on_exception = false
          @workers << thread
          thread
        end

        def worker_loop
          loop do
            job = pop_job
            break unless job

            pid, fiber, blocker = job
            value = wait_pid(pid)
            deliver_active_result(blocker, fiber, value)
          end
        rescue StandardError => e
          Rubik::Log.warn(:concurrency, "process waiter worker died: #{e.class}: #{e.message}")
        ensure
          @mutex.synchronize do
            @active_jobs.delete(::Thread.current)
            @workers.delete(::Thread.current)
          end
        end

        def pop_job
          @mutex.synchronize do
            while @pending.empty? && !@closed
              @idle_workers += 1
              begin
                @cv.wait(@mutex)
              ensure
                @idle_workers -= 1
              end
            end
            return nil if @closed

            job = @pending.shift
            @active_jobs[::Thread.current] = [job[1], job[2]]
            job
          end
        end

        def wait_pid(pid)
          ::Process.wait(pid)
          $CHILD_STATUS
        rescue Errno::ECHILD
          StatusLike.new(pid: pid, exitstatus: nil)
        rescue StandardError => e
          e
        end

        def deliver_active_result(blocker, fiber, value)
          claimed = @mutex.synchronize { !@active_jobs.delete(::Thread.current).nil? }
          return unless claimed

          deliver_result(blocker, fiber, value)
        end

        def deliver_result(blocker, fiber, value)
          @loop.unpark(blocker, fiber, value: value)
        rescue StandardError => e
          Rubik::Log.warn(:concurrency, "process waiter unpark failed: #{e.class}: #{e.message}")
          @loop.interrupt(fiber, Interrupted.new("process waiter delivery failed"))
        end

        def join_or_kill_workers(workers, err)
          deadline = monotonic + @join_timeout
          workers.each do |thread|
            remaining = deadline - monotonic
            thread.join(remaining) if remaining.positive? && thread.alive?
          end

          killed_jobs = []
          workers.each do |thread|
            next unless thread.alive?

            job = @mutex.synchronize { @active_jobs.delete(thread) }
            killed_jobs << job if job
            thread.kill
            thread.join(0.1)
          rescue StandardError
            nil
          end

          killed_jobs.each { |(fiber, blocker)| deliver_result(blocker, fiber, err) }
        end

        def monotonic
          ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
        end
      end

      module_function

      def wait(pid, flags, loop)
        # Process.wait returns the PID (Integer); the Process::Status the VM
        # requires as the hook's return lives in $? after the call. ECHILD
        # means another reaper (usually Open3's wait_thr) got the status
        # first; a StatusLike with a NIL exitstatus stands in — truthy for
        # the VM's done-check without fabricating a success/failure code.
        if flags.anybits?(::Process::WNOHANG)
          begin
            reaped = ::Process.wait(pid, flags)
            return reaped.nil? ? nil : $CHILD_STATUS
          rescue Errno::ECHILD
            return StatusLike.new(pid: pid, exitstatus: nil)
          end
        end

        loop.wait_process(pid)
      end
    end
  end
end
