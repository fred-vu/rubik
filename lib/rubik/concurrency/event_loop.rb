# frozen_string_literal: true

require_relative "errors"
require_relative "timers"
require_relative "dns_pool"
require_relative "process_waiter"
require_relative "event_loop/io_interest"
require_relative "event_loop/timers_and_parking"
require_relative "event_loop/lifecycle"

module Rubik
  module Concurrency
    # The reactor backing a Scheduler: one OS thread, N non-blocking fibers.
    #
    # Thread discipline (load-bearing — verified against Ruby 4.0.6 probes,
    # see _plan/fiber-scheduler-silent-concurrency-2026-10-05.md):
    #   * VM hooks (io_wait, kernel_sleep, block, fiber creation) always run
    #     on the loop thread, inside a resume. Timers, the io-interest
    #     registry, park generations and spawn bookkeeping are therefore
    #     touched only by the loop thread — no locks.
    #   * Foreign threads (dying join targets, process waiters, DNS workers)
    #     wake fibers through #push / #unpark, which guard @runnable/@parked
    #     with @mutex and write a self-pipe byte so a blocked IO.select on
    #     the loop thread wakes immediately.
    #   * Wake staleness is handled by park generations: every registration
    #     stamps @gen[fiber]; timer fires and io dispatch only push when the
    #     generation still matches at dispatch, including queued wakeups,
    #     so a fiber that timed out and re-parked
    #     elsewhere can never be resumed by a stale source.
    #
    # Drain model (waiters, not liveness — Fiber#alive? does not exist on
    # Ruby 4.0): the loop runs while anything is runnable, parked (Mutex/CV/
    # Thread#join/block), io-waiting, or timer-pending. Finished fibers leave
    # no registration, so "is anything waiting?" answers "are we done?".
    class EventLoop
      # The VM's io_wait hook passes and expects the scheduler-protocol wait
      # mask — the same domain as ::IO::READABLE / ::IO::WRITABLE (1 and 4;
      # 2 is IO::PRIORITY). A local 1/2 pair silently drops WRITABLE
      # interests (5.anybits?(2) is false): connects park forever until a
      # deadline fires — the mis-aimed-watchdog crash of #102 never even
      # needed the watchdog. Aliased to the real constants so a protocol
      # drift surfaces as a NameError, not a hang.
      READABLE = ::IO::READABLE
      WRITABLE = ::IO::WRITABLE

      # Timer generation slot for deadline registrations that must survive
      # re-parks (Timeout.timeout spans many io waits within ONE timed
      # operation). Sticky entries never go stale — they are cancelled
      # explicitly by the owning fiber's ensure.
      STICKY = :sticky

      # Maximum fiber resumes per run_batch slice before yielding back to
      # check due timers and drain deadlines (prevents timer starvation).
      BATCH_QUANTUM = 64

      # Windows Winsock IO.select FD_SETSIZE default is 64 descriptors;
      # reserve 1 slot for @wake_read so safe_select never trips Errno::EINVAL.
      WINDOWS_FD_SETSIZE = 64
      WINDOWS_IO_WAITER_LIMIT = WINDOWS_FD_SETSIZE - 1

      include IoInterest
      include TimersAndParking
      include Lifecycle

      attr_reader :spawn_errors, :process_waiter_pool, :io_waiter_limit

      def initialize(max_process_waiters: ProcessWaiter::Pool::DEFAULT_MAX_WORKERS,
                     io_waiter_limit: default_io_waiter_limit)
        @mutex = ::Mutex.new
        @runnable = []       # [[fiber, resume_value, park_generation]] — guarded by @mutex
        @parked = {}         # fiber => generation (block-hook parks) — guarded
        @max_process_waiters = max_process_waiters
        @process_waiter_pool = nil
        @io_waiter_limit = io_waiter_limit
        @io_waiter_warned = false
        # Stale timers (fiber re-parked or resumed since registration) must
        # not gate draining — @gen is bumped on every resume, so any of this
        # fiber's outstanding registrations becomes inert at that moment.
        @timers = Timers.new do |fiber, gen|
          next false if gen == STICKY

          @gen[fiber] != gen
        end
        @io_waiters = {}     # io => { read: {fiber=>gen}, write: {fiber=>gen} }
        @gen = ::Hash.new(0) # fiber => park generation (loop thread only)
        @live = {}           # fiber => true while a spawned fiber runs
        @next_ordinal = 0
        @spawn_errors = []   # [[ordinal, exception]] — body/spawn lifecycle
        @loop_thread = nil
        @closed = false
        @wake_read, @wake_write = ::IO.pipe
      end

      def closed?
        @closed
      end

      # ---- Any-thread API ---------------------------------------------------

      # Queues a fiber to be resumed with value. Safe from foreign threads:
      # pushes write a self-pipe byte so the loop's IO.select wakes at once.
      def push(fiber, value: true, generation: nil)
        @mutex.synchronize do
          return if @closed

          @runnable << [fiber, value, generation]
        end
        kick unless ::Thread.current.equal?(@loop_thread)
      end

      # unblock-hook counterpart for programmatically parked fibers (DNS
      # jobs, fan-out latches): removes the park and delivers value. Park
      # removal and resume append happen under ONE lock section — a split
      # update could let the drain's idle? check observe both sets empty in
      # the gap and exit, stranding the resume (and the fiber's ensures).
      def unpark(_blocker, fiber, value: true)
        @mutex.synchronize do
          return if @closed

          generation = @parked.delete(fiber)
          @runnable << [fiber, value, generation]
        end
        kick unless ::Thread.current.equal?(@loop_thread)
      end

      # DNS resolution parks the fiber; the DnsPool worker delivers the list
      # of IP strings (or an exception instance to raise) via unpark.
      def resolve_address(hostname)
        pool = (@dns_pool ||= DnsPool.new(self))
        pool.resolve(hostname)
      rescue StandardError => e
        # Pool unusable (thread creation blocked, shutdown racing): resolve
        # inline — correct, just not interleaved.
        Rubik::Log.warn(:concurrency, "dns pool unavailable, resolving inline: #{e.class}: #{e.message}")
        ::Addrinfo.getaddrinfo(hostname, nil).map(&:ip_address).uniq
      end

      # Blocking process wait runs on a bounded ProcessWaiter::Pool worker so
      # many concurrent subprocesses never spawn unbounded OS threads (#1344).
      def wait_process(pid)
        pool = (@process_waiter_pool ||= ProcessWaiter::Pool.new(self, max_workers: @max_process_waiters))
        pool.wait(pid)
      end

      # True while this thread is inside run/run_until_drained (a boundary
      # is draining). Timeout deadlines are fiber-native only in this
      # window — outside it no loop consumes the timers, so the patch falls
      # back to the stock Timeout watchdog.
      def draining?
        !@closed && !@loop_thread.nil?
      end

      private

      def runnable?
        @mutex.synchronize { !@runnable.empty? }
      end

      def pending_work_snapshot
        @mutex.synchronize do
          { runnable: @runnable.size, parked: @parked.size, timers: @timers.size,
            io_waiters: @io_waiters.size, live: @live.size }
        end
      end

      def raise_drain_timeout!
        raise DrainTimeoutError, "event loop drain timed out with pending work: #{pending_work_snapshot.inspect}"
      end

      def default_io_waiter_limit
        ::Gem.win_platform? ? WINDOWS_IO_WAITER_LIMIT : nil
      end

      # Enforces the platform IO.select FD_SETSIZE cap (issue #1343): warns
      # once at 80% capacity and raises an actionable IoWaiterLimitError before
      # IO.select would fail with raw Errno::EINVAL.
      def enforce_io_waiter_limit!
        return unless @io_waiter_limit

        next_count = @io_waiters.size + 1
        if next_count > @io_waiter_limit
          raise IoWaiterLimitError,
                "Cannot watch more than #{@io_waiter_limit} concurrent IOs " \
                "(platform FD_SETSIZE=#{@io_waiter_limit + 1} reserves 1 slot for the wake pipe). " \
                "To fix, pass concurrency: to Rubik::Concurrency.map or reduce concurrent IO handles."
        end

        warn_threshold = [(@io_waiter_limit * 0.8).floor, 1].max
        return if @io_waiter_warned || next_count < warn_threshold

        @io_waiter_warned = true
        Rubik::Log.warn(:concurrency,
                        "io_waiters approaching platform IO.select limit " \
                        "(#{next_count}/#{@io_waiter_limit}; FD_SETSIZE=#{@io_waiter_limit + 1})")
      end
    end
  end
end
