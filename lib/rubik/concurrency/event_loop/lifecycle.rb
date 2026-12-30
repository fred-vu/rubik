# frozen_string_literal: true

module Rubik
  module Concurrency
    class EventLoop
      # Fiber spawning, reactor run/drain loop, batch dispatch, and idempotent
      # shutdown teardown for EventLoop.
      module Lifecycle
        # Scheduler.fiber hook (Ruby 4.0): we create the fiber. Errors from the
        # block never escape into the reactor — they are captured per spawn
        # ordinal and raised by the boundary after the drain (K7), including
        # Interrupt-level deaths so teardown can finish cleanly first.
        def spawn_fiber(&block)
          @next_ordinal += 1
          ordinal = @next_ordinal
          fiber = nil
          fiber = ::Fiber.new(blocking: false) do
            block.call
          rescue ::Exception => e # rubocop:disable Lint/RescueException -- boundary re-raises after drain
            @spawn_errors << [ordinal, e]
          ensure
            @live.delete(fiber)
            @gen.delete(fiber)
          end
          @live[fiber] = true
          push(fiber, value: nil)
          fiber
        end

        # Runs the boundary body as a fiber and drains everything it spawned.
        # Returns [body_result, body_error]; spawned-fiber errors live in
        # #spawn_errors for the boundary to raise after the fact.
        def run(deadline: nil, timeout: nil, &body)
          @loop_thread = ::Thread.current
          result = nil
          body_error = nil
          runner = nil
          runner = ::Fiber.new(blocking: false) do
            result = body.call
          rescue ::Exception => e # rubocop:disable Lint/RescueException -- re-raised by Boundary after drain
            body_error = e
          ensure
            @live.delete(runner)
            @gen.delete(runner)
          end
          @live[runner] = true
          push(runner, value: nil)
          run_until_drained(deadline: deadline, timeout: timeout)
          [result, body_error]
        ensure
          if runner
            @live.delete(runner)
            @gen.delete(runner)
          end
        end

        def run_until_drained(deadline: nil, timeout: nil)
          @loop_thread = ::Thread.current
          deadline ||= monotonic + timeout if timeout
          until idle?
            raise_drain_timeout! if deadline && monotonic >= deadline

            run_batch
            break if idle?

            raise_drain_timeout! if deadline && monotonic >= deadline

            if runnable?
              fire_due_timers
            else
              select_or_wait(deadline: deadline)
            end
          end
        end

        def idle?
          @mutex.synchronize { @runnable.empty? && @parked.empty? } &&
            @timers.empty? && @io_waiters.empty?
        end

        # Idempotent teardown. Never raises (mirrors Platform::IoDrain):
        # stops the DNS and process-waiter pools (joining with a bounded
        # timeout and killing stragglers), closes the self-pipe, and reports
        # any pending work left behind by an abandoned drain instead of hiding it.
        def shutdown
          @mutex.synchronize do
            return if @closed

            @closed = true
          end
          @dns_pool&.shutdown
          @process_waiter_pool&.shutdown
          leak = pending_work_snapshot
          Rubik::Log.warn(:concurrency, "event loop closed with pending work: #{leak.inspect}") if leak.values.sum.positive?
          @gen.clear
          @spawn_errors.clear
          [@wake_read, @wake_write].each do |io|
            io.close unless io.closed?
          rescue StandardError
            nil
          end
        end

        private

        def run_batch
          resumed = 0
          while resumed < BATCH_QUANTUM && (item = @mutex.synchronize { @runnable.shift })
            fiber, value, generation = item
            next if generation && @gen[fiber] != generation

            resumed += 1

            # A resumed fiber is definitionally no longer parked; dropping the
            # registration here keeps interrupt-style wakes from leaking parks.
            # Bumping the park generation invalidates every OTHER outstanding
            # registration the fiber still holds (io_wait timeout timer, io
            # interests) so dead entries cannot gate draining.
            @mutex.synchronize { @parked.delete(fiber) }
            @gen[fiber] += 1
            drop_io_interest(fiber)
            begin
              fiber.resume(value)
            rescue ::FiberError
              @gen.delete(fiber) # stale wakeup for a finished fiber
            rescue StandardError => e
              # A failure of the resume machinery itself (not the fiber's block
              # — those are captured in spawn_fiber): record it so the
              # boundary's raise policy surfaces it instead of only a log line.
              Rubik::Log.warn(:concurrency, "fiber resume failed: #{e.class}: #{e.message} @ #{(e.backtrace || []).first}")
              @spawn_errors << [@next_ordinal += 1, e]
            end
          end
        end
      end
    end
  end
end
