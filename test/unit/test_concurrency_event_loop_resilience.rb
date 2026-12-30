# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/concurrency"

# Resilience contracts for Rubik::Concurrency::EventLoop & Boundary:
# - Issue #1357: @gen prunes dead Fiber keys and shutdown clears @gen/@spawn_errors
# - Issue #1340: drain_timeout / deadline fails loud with DrainTimeoutError
# - Issue #1342: run_batch fairness quantum prevents timer starvation
class TestConcurrencyEventLoopResilience < Minitest::Test
  def teardown
    Rubik::Concurrency.reset_disabled_cache!
    refute Rubik::Concurrency.active?, "boundary must not leak past the call"
    assert_nil ::Fiber.scheduler, "scheduler must be uninstalled after every call"
  end

  def clock
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # ---- Issue #1357: Prune dead Fiber keys from @gen -------------------------

  def test_gen_stays_bounded_after_sequential_fibers_in_one_boundary
    gen_size_mid = nil
    Rubik::Concurrency::Boundary.open do
      loop = ::Thread.current.thread_variable_get(Rubik::Concurrency::Boundary::ACTIVE_KEY).loop
      50.times do
        done = false
        ::Fiber.schedule do
          sleep 0.001
          done = true
        end
        sleep 0.002 until done
      end
      gen_size_mid = loop.instance_variable_get(:@gen).size
    end

    assert_operator gen_size_mid, :<=, 2,
                    "dead fibers must be pruned from @gen (got #{gen_size_mid} entries after 50 sequential fibers)"
  end

  def test_stale_timer_and_io_wakeups_for_finished_fiber_are_dropped
    loop = Rubik::Concurrency::EventLoop.new
    scheduler = Rubik::Concurrency::Scheduler.new(loop)
    reader, writer = ::IO.pipe
    ::Fiber.set_scheduler(scheduler)

    finished_fiber = loop.spawn_fiber do
      # Park once so @gen[finished_fiber] >= 1, then finish normally.
      sleep 0.001
    end
    loop.run_until_drained

    refute loop.instance_variable_get(:@gen).key?(finished_fiber),
           "finished fiber key must be removed from @gen"

    # Inject a stale timer (gen 1) and stale IO interest (gen 1) for the finished fiber.
    timers = loop.instance_variable_get(:@timers)
    timers.add(clock - 1.0, finished_fiber, :stale_timer, 1)
    assert timers.empty?, "stale timer for pruned finished fiber must be considered stale"

    io_waiters = loop.instance_variable_get(:@io_waiters)
    io_waiters[reader] = { read: { finished_fiber => 1 }, write: {} }
    writer.write("x")
    loop.send(:wake_io, reader, Rubik::Concurrency::EventLoop::READABLE)
    assert io_waiters.empty?, "stale IO interest for pruned finished fiber must be dropped"

    # A generation-less stale wakeup (e.g. late interrupt) must not re-leak into @gen.
    loop.interrupt(finished_fiber)
    loop.run_until_drained
    refute loop.instance_variable_get(:@gen).key?(finished_fiber),
           "stale generation-less wakeup must not re-insert finished fiber into @gen"
  ensure
    ::Fiber.set_scheduler(nil)
    loop&.shutdown
    [reader, writer].each do |io|
      io&.close
    rescue StandardError
      nil
    end
  end

  def test_shutdown_clears_gen_and_spawn_errors_while_boundary_surfaces_error
    loop = Rubik::Concurrency::EventLoop.new
    scheduler = Rubik::Concurrency::Scheduler.new(loop)
    ::Fiber.set_scheduler(scheduler)
    loop.spawn_fiber { raise "boom" }
    loop.run_until_drained
    assert_equal 1, loop.spawn_errors.size

    ::Fiber.set_scheduler(nil)
    loop.shutdown
    assert_empty loop.instance_variable_get(:@gen), "shutdown must clear @gen"
    assert_empty loop.spawn_errors, "shutdown must clear @spawn_errors"

    # Boundary.open must still raise the spawned error after shutdown clears it.
    err = assert_raises RuntimeError do
      Rubik::Concurrency::Boundary.open do
        ::Fiber.schedule { raise "boundary-boom" }
      end
    end
    assert_equal "boundary-boom", err.message
  ensure
    ::Fiber.set_scheduler(nil)
  end

  # ---- Issue #1340: Drain deadline on Boundary / run_until_drained ----------

  def test_boundary_drain_timeout_raises_promptly_for_permanently_parked_fiber
    assert_operator Rubik::Concurrency::DrainTimeoutError, :<, Rubik::Error

    t0 = clock
    err = assert_raises Rubik::Concurrency::DrainTimeoutError do
      Rubik::Concurrency::Boundary.open(drain_timeout: 0.08) do
        ::Fiber.schedule { sleep }
      end
    end
    elapsed = clock - t0

    assert_operator elapsed, :>=, 0.05, "must wait for the drain timeout before failing"
    assert_operator elapsed, :<, 1.0, "must fail promptly without hanging or retrying forever"
    assert_match(/parked(?:=>|: )1/, err.message)
    assert_match(/live(?:=>|: )1/, err.message)
  end

  def test_silently_and_boundary_healthy_drain_with_timeout_succeeds
    done = []
    val = Rubik::Concurrency.silently(drain_timeout: 1.0) do
      ::Fiber.schedule do
        sleep 0.01
        done << :ok
      end
      :healthy
    end

    assert_equal :healthy, val
    assert_equal [:ok], done
  end

  def test_run_until_drained_timeout_raises_drain_timeout_error
    loop = Rubik::Concurrency::EventLoop.new
    scheduler = Rubik::Concurrency::Scheduler.new(loop)
    ::Fiber.set_scheduler(scheduler)
    loop.spawn_fiber { sleep 30 }

    t0 = clock
    err = assert_raises Rubik::Concurrency::DrainTimeoutError do
      loop.run_until_drained(timeout: 0.06)
    end
    elapsed = clock - t0

    assert_operator elapsed, :<, 1.0, "select_or_wait must not sleep past the drain deadline"
    assert_match(/timers(?:=>|: )1/, err.message)
  ensure
    ::Fiber.set_scheduler(nil)
    loop&.shutdown
  end

  # ---- Issue #1342: Fairness quantum in run_batch ---------------------------

  def test_run_batch_fairness_quantum_prevents_timer_starvation
    mutex = ::Mutex.new
    cv = ::ConditionVariable.new
    running = true
    guard = clock + 0.4
    woke_at = nil
    stopped_by_sleeper = false
    t0 = clock

    Rubik::Concurrency.silently do
      # Sleeper fiber: must wake promptly despite the ping-ponging fibers.
      ::Fiber.schedule do
        sleep 0.03
        woke_at = clock
        stopped_by_sleeper = running
        running = false
        mutex.synchronize { cv.broadcast }
      end

      # Two fibers ping-ponging on a ConditionVariable keep @runnable non-empty
      # on every resume; without a batch quantum, run_batch never yields back to
      # fire_due_timers until the guard expires.
      2.times do
        ::Fiber.schedule do
          mutex.synchronize do
            while running && clock < guard
              cv.signal
              cv.wait(mutex)
            end
            cv.broadcast
          end
        end
      end
    end

    elapsed = woke_at - t0
    assert stopped_by_sleeper, "sleeper must wake and stop the spinning fibers before the guard expires (elapsed=#{elapsed.round(3)}s)"
    assert_operator elapsed, :<, 0.35, "sleeper must not be starved by spinning fibers (elapsed=#{elapsed.round(3)}s)"
  end
end
