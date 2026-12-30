# frozen_string_literal: true

require_relative "../../log"

module Rubik
  module MCP
    module Transport
      # Bounded reaper for MCP child waiters that remain alive after kill_tree
      # and the initial join_thread in Stdio#close (issue #1362). Tracks live
      # reaper threads under a fixed concurrency cap, waits with a bounded
      # join before close returns, and supports explicit disposal via ctx.
      class StdioReaper
        MAX_CONCURRENT_REAPERS = 4
        REAPER_WAIT_TIMEOUT = 2.5
        CLOSE_JOIN_TIMEOUT = 0.5

        def initialize(max_concurrent: MAX_CONCURRENT_REAPERS,
                       reaper_timeout: REAPER_WAIT_TIMEOUT,
                       close_join_timeout: CLOSE_JOIN_TIMEOUT)
          limit = Integer(max_concurrent)
          raise ArgumentError, "max_concurrent must be positive" unless limit.positive?

          @max_concurrent = limit
          @reaper_timeout = reaper_timeout.to_f
          @close_join_timeout = close_join_timeout.to_f
          @mutex = Mutex.new
          @threads = []
        end

        def active_count
          @mutex.synchronize do
            prune_finished_unlocked
            @threads.size
          end
        end

        def reap(wait_thr, pid:)
          thr = @mutex.synchronize do
            prune_finished_unlocked
            if @threads.size >= @max_concurrent
              Rubik::Log.warn(
                :mcp,
                "abandoned child process pid #{pid} did not exit within reaper window (reaper cap #{@max_concurrent} reached)"
              )
              return nil
            end

            spawn_reaper_unlocked(wait_thr, pid)
          end

          join_bounded(thr, @close_join_timeout)
          thr
        end

        def drain(timeout: @close_join_timeout)
          snapshot = @mutex.synchronize do
            prune_finished_unlocked
            @threads.dup
          end
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout.to_f
          snapshot.each do |thr|
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            join_bounded(thr, [remaining, 0.0].max)
            next unless thr.alive?

            begin
              thr.kill
              thr.join(0.1)
            rescue StandardError
              nil
            end
          end
          @mutex.synchronize { prune_finished_unlocked }
        end

        private

        def spawn_reaper_unlocked(wait_thr, pid)
          thr = Thread.new do
            begin
              wait_thr.join(@reaper_timeout)
            rescue StandardError
              nil
            end
            Rubik::Log.warn(:mcp, "abandoned child process pid #{pid} did not exit within reaper window") if wait_thr.alive?
          ensure
            @mutex.synchronize { @threads.delete(Thread.current) }
          end
          @threads << thr
          thr
        end

        def prune_finished_unlocked
          @threads.select!(&:alive?)
        end

        def join_bounded(thr, timeout)
          thr.join(timeout)
        rescue StandardError
          nil
        end
      end
    end
  end
end
