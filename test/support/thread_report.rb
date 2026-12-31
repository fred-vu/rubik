# frozen_string_literal: true

# Issue #1369: per-suite thread-leak reporting for in-process unit workers.
#
# `dev/run_unit_once.rb` loads every file of a worker's slice into ONE Ruby
# process, so any thread a test leaves behind accumulates for the whole worker
# lifetime. Under heavy leaked-thread load the Windows/Ruby 4.0 segfault in
# #1368 reproduces with thread counts 13..240 at crash time. This module makes
# those leaks visible per test suite and captures the *origin* backtraces of
# threads still alive when a suite ends, so the leaks can be fixed at the source.
#
# Environment flags (all optional; reporting never alters pass/fail by default):
#   RUBIK_THREAD_REPORT=1   print every suite's delta (not just leaks > 2)
#   RUBIK_THREAD_ASSERT=1   fail the worker if exit thread count exceeds the cap
#   RUBIK_THREAD_ASSERT_MAX=N  cap for the assert (default 12)
#
# The worker-exit summary line is always printed so CI-shaped runs show it:
#   [thread-report] worker exit: baseline=1 current=9 delta=+8

module RubikTestThreadReport
  BASELINE = Thread.list.size
  VERBOSE = ENV["RUBIK_THREAD_REPORT"] == "1"
  ASSERT = ENV["RUBIK_THREAD_ASSERT"] == "1"
  MAX_THREADS = Integer(ENV.fetch("RUBIK_THREAD_ASSERT_MAX", "12"), 10)
  LEAK_THRESHOLD = 2
  ROOT_PREFIX = "#{File.expand_path('../..', __dir__)}/".freeze

  class << self
    def short(path)
      path.delete_prefix(ROOT_PREFIX)
    end

    def suites
      @suites ||= []
    end

    def record(entry)
      suites << entry
    end

    def source_file(suite)
      suite.runnable_methods.each do |name|
        loc = suite.instance_method(name).source_location
        return short(loc.first) if loc
      end
      suite.name
    rescue NameError
      suite.name
    end

    # Leaked threads are usually parked in sleep/select; the *last* frames of
    # their backtrace show where they were spawned (the root cause), while the
    # first frames only show the wait primitive.
    def origin(thread, frames: 5)
      bt = thread.backtrace
      return "(no backtrace)" unless bt

      short(bt.last(frames).join(" | "))
    rescue StandardError => e
      "(backtrace unavailable: #{e.class})"
    end

    def report
      current = Thread.list.size
      delta = current - BASELINE
      puts "[thread-report] worker exit: baseline=#{BASELINE} current=#{current} delta=+#{delta}"
      entries = VERBOSE ? suites : suites.select { |e| e[:delta] > LEAK_THRESHOLD }
      entries.sort_by { |e| -e[:delta] }.each do |entry|
        kind = entry[:delta] > LEAK_THRESHOLD ? "leak" : "suite"
        puts "[thread-report] #{kind}: suite=#{entry[:suite]} file=#{entry[:file]} delta=+#{entry[:delta]}"
        entry[:threads].each_with_index do |thread, idx|
          puts "[thread-report]   #{idx + 1}. #{origin(thread)}"
        end
      end
      $stdout.flush
      return unless ASSERT && current > MAX_THREADS

      raise "thread leak: worker exited with #{current} live threads (baseline #{BASELINE}, cap #{MAX_THREADS})"
    end
  end

  # Prepending to the parent's singleton class intercepts `suite.run` on every
  # Minitest::Runnable subclass (verified with Ruby 3.4 / Minitest 5.26).
  module SuiteHook
    def run(reporter, options)
      before = Thread.list
      super
    ensure
      after = Thread.list
      leaked = after - before
      delta = after.size - before.size
      if VERBOSE || delta > RubikTestThreadReport::LEAK_THRESHOLD
        RubikTestThreadReport.record(
          suite: name, file: RubikTestThreadReport.source_file(self),
          delta: delta, threads: leaked.first(8)
        )
      end
    end
  end
end

Minitest::Runnable.singleton_class.prepend(RubikTestThreadReport::SuiteHook)
Minitest.after_run { RubikTestThreadReport.report }
