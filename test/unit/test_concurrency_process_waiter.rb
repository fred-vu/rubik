# frozen_string_literal: true

require "English"
require_relative "../test_helper"
require_relative "../../lib/rubik/concurrency"

# Issue #1344: Bounded ProcessWaiter pool and clean kill-mid-wait shutdown.
class TestConcurrencyProcessWaiter < Minitest::Test
  def teardown
    Rubik::Concurrency.reset_disabled_cache!
    refute Rubik::Concurrency.active?, "boundary must not leak past the call"
    assert_nil ::Fiber.scheduler, "scheduler must be uninstalled after every call"
  end

  def clock
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def test_many_pids_stay_bounded_by_worker_cap
    cap = 3
    pid_count = 10
    loop = Rubik::Concurrency::EventLoop.new(max_process_waiters: cap)
    scheduler = Rubik::Concurrency::Scheduler.new(loop)
    ::Fiber.set_scheduler(scheduler)

    peak_workers = 0
    statuses = Array.new(pid_count)
    pids = []

    begin
      loop.run do
        pid_count.times do |i|
          ::Fiber.schedule do
            pid = ::Process.spawn(RbConfig.ruby, "-e", "sleep 0.03; exit #{i % 5}")
            pids << pid
            ::Process.wait(pid)
            statuses[i] = $CHILD_STATUS.exitstatus
            pool = loop.process_waiter_pool
            peak_workers = [peak_workers, pool.worker_count].max if pool
          end
        end
      end
    ensure
      ::Fiber.set_scheduler(nil)
      loop.shutdown
      pids.each do |pid|
        ::Process.wait(pid, ::Process::WNOHANG)
      rescue Errno::ECHILD
        nil
      end
    end

    assert_equal pid_count.times.map { |i| i % 5 }, statuses
    assert_operator peak_workers, :>=, 1, "pool must spawn at least one waiter worker"
    assert_operator peak_workers, :<=, cap, "live waiter threads (#{peak_workers}) must not exceed cap (#{cap})"
  end

  def test_kill_mid_wait_shutdown_cleans_up_active_and_queued_waiters_without_hangs
    cap = 2
    loop = Rubik::Concurrency::EventLoop.new(max_process_waiters: cap)
    scheduler = Rubik::Concurrency::Scheduler.new(loop)
    ::Fiber.set_scheduler(scheduler)

    # Spawn 4 long-lived children: 2 active in Process.wait + 2 queued behind cap.
    pids = 4.times.map { ::Process.spawn(RbConfig.ruby, "-e", "sleep 30") }
    interrupted = []

    begin
      pids.each do |pid|
        loop.spawn_fiber do
          ::Process.wait(pid)
        rescue Rubik::Concurrency::Interrupted => e
          interrupted << e
        end
      end

      # Let all 4 fibers enter ProcessWaiter#wait (2 active workers, 2 queued).
      loop.run_until_drained(timeout: 0.08)
    rescue Rubik::Concurrency::DrainTimeoutError
      # Expected: children are still sleeping for 30s.
    ensure
      pool = loop.process_waiter_pool
      threads_before_shutdown = pool ? pool.instance_variable_get(:@workers).dup : []
      ::Fiber.set_scheduler(nil)

      shutdown_t0 = clock
      loop.shutdown
      shutdown_elapsed = clock - shutdown_t0

      pids.each do |pid|
        begin
          ::Process.kill("KILL", pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
        begin
          ::Process.wait(pid)
        rescue Errno::ECHILD
          nil
        end
      end
    end

    refute_empty threads_before_shutdown, "expected active waiter workers before shutdown"
    assert_operator threads_before_shutdown.size, :<=, cap
    assert_operator shutdown_elapsed, :<, 1.0, "shutdown must bound join and kill stragglers promptly (took #{shutdown_elapsed.round(3)}s)"
    assert threads_before_shutdown.none?(&:alive?), "all waiter threads must terminate cleanly on shutdown"
    assert loop.closed?
  end

  def test_pool_shutdown_unparks_queued_and_active_fibers_with_interrupted
    cap = 1
    loop = Rubik::Concurrency::EventLoop.new(max_process_waiters: cap)
    scheduler = Rubik::Concurrency::Scheduler.new(loop)
    ::Fiber.set_scheduler(scheduler)

    pids = 2.times.map { ::Process.spawn(RbConfig.ruby, "-e", "sleep 30") }
    caught = []

    begin
      pids.each do |pid|
        loop.spawn_fiber do
          ::Process.wait(pid)
        rescue Rubik::Concurrency::Interrupted => e
          caught << e
        end
      end

      # Schedule a timer on the loop to shut down only the waiter pool mid-wait
      # while the loop itself is still running, so both active and queued fibers
      # resume with Rubik::Concurrency::Interrupted.
      loop.spawn_fiber do
        sleep 0.06
        loop.process_waiter_pool&.shutdown
      end

      loop.run_until_drained(timeout: 2.0)
    ensure
      ::Fiber.set_scheduler(nil)
      loop.shutdown
      pids.each do |pid|
        begin
          ::Process.kill("KILL", pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end
        begin
          ::Process.wait(pid)
        rescue Errno::ECHILD
          nil
        end
      end
    end

    assert_equal 2, caught.size, "both active and queued waiters must wake with Interrupted on pool shutdown"
    assert caught.all?(Rubik::Concurrency::Interrupted)
  end

  def test_wnohang_echild_returns_status_like
    loop = Rubik::Concurrency::EventLoop.new
    # Wait on a non-existent pid with WNOHANG — must return StatusLike, not NameError.
    result = Rubik::Concurrency::ProcessWaiter.wait(999_999_999, ::Process::WNOHANG, loop)
    assert_instance_of Rubik::Concurrency::StatusLike, result
    assert_equal 999_999_999, result.pid
    assert_nil result.exitstatus
  ensure
    loop&.shutdown
  end
end
