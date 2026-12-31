# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1369: pins the test-suite thread-hygiene safety net. Dispatchers created
# through Rubik::EventBus.new / Rubik::Kernel::Dispatcher.new spawn a named
# "rubik-kworker" thread; without #stop they outlive the test that created them.
class TestThreadHygiene < Minitest::Test
  def test_event_bus_creation_without_stop_is_tracked_and_hook_is_prepended
    assert_includes Minitest::Test.ancestors, RubikTestThreadHygiene::TestRunHook
    assert_includes Rubik::Kernel::Dispatcher.singleton_class.ancestors, RubikTestThreadHygiene::TrackedNew

    baseline = kworker_threads.size
    before = RubikTestThreadHygiene.dispatchers.size
    bus = Rubik::EventBus.new # intentionally no #stop in body; the run hook owns disposal

    assert_equal before + 1, RubikTestThreadHygiene.dispatchers.size
    assert_equal baseline + 1, kworker_threads.size
  ensure
    bus&.stop
  end

  def test_dispose_dispatchers_stops_unstopped_event_bus_kworker
    baseline = kworker_threads.size
    Rubik::EventBus.new # no handle, no #stop: dispose_dispatchers is the sole owner

    assert_equal baseline + 1, kworker_threads.size
    RubikTestThreadHygiene.dispose_dispatchers
    assert wait_for_kworker_count(baseline), "expected #{baseline} rubik-kworker threads after disposal"
  ensure
    RubikTestThreadHygiene.dispose_dispatchers
  end

  def test_thread_report_verbose_prints_suites_below_leak_threshold
    original_verbose = RubikTestThreadReport::VERBOSE
    original_suites = RubikTestThreadReport.suites.dup
    RubikTestThreadReport.send(:remove_const, :VERBOSE)
    RubikTestThreadReport.const_set(:VERBOSE, true)
    entries = [
      { suite: "TestQuiet", file: "test/unit/test_quiet.rb", delta: 0, threads: [] },
      { suite: "TestLeaky", file: "test/unit/test_leaky.rb", delta: 5, threads: [] }
    ]
    RubikTestThreadReport.suites.replace(entries)

    out, = capture_io { RubikTestThreadReport.report }

    assert_includes out, "[thread-report] suite: suite=TestQuiet file=test/unit/test_quiet.rb delta=+0"
    assert_includes out, "[thread-report] leak: suite=TestLeaky file=test/unit/test_leaky.rb delta=+5"
  ensure
    RubikTestThreadReport.suites.replace(original_suites) if original_suites
    RubikTestThreadReport.send(:remove_const, :VERBOSE)
    RubikTestThreadReport.const_set(:VERBOSE, original_verbose)
  end

  private

  def kworker_threads
    Thread.list.select { |thread| thread.name == "rubik-kworker" }
  end

  def wait_for_kworker_count(expected, timeout: 0.5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      return true if kworker_threads.size == expected
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      Thread.pass
    end
  end
end
