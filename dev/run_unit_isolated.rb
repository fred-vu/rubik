# frozen_string_literal: true

# One-process-per-file unit runner for Windows CI (issue #1368).
#
# Ruby 4.0.10 x64-mingw-ucrt segfaults inside memcpy from
# rb_str_no_gvl_safe_acquire while writing a freshly interpolated log line
# (`Rubik::Log.emit` -> IO#puts) when hundreds of test files share one heap.
# The fault is independent of the stderr target identity and thread count, so
# isolating each test file in its own process keeps the per-process workload
# below the corruption threshold while preserving full test coverage.
#
# Suite selection matches dev/run_unit_once.rb: `RUBIK_TEST_SUITE=fast`,
# `slow`, or `stable`. `RUBIK_TEST_WORKERS` sets concurrent child processes
# (default 4). Child output is echoed with the file name, and one aggregate
# Minitest summary line is printed for CI's log parser.

require "open3"
require "rbconfig"
require_relative "slow_unit_files"
require_relative "timing_sensitive_files"

files = Dir["test/unit/**/test_*.rb"]
case ENV.fetch("RUBIK_TEST_SUITE", nil)
when "fast"
  files -= SLOW_UNIT_FILES
when "slow"
  files &= SLOW_UNIT_FILES
when "stable"
  files -= SLOW_UNIT_FILES
  files -= TIMING_SENSITIVE_FILES
end

workers = Integer(ENV.fetch("RUBIK_TEST_WORKERS", "4"), 10)
abort "RUBIK_TEST_WORKERS must be >= 1" if workers < 1

summary_pattern = /(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips/n
totals = [0, 0, 0, 0, 0]
failures = []
queue = Queue.new
files.each { |file| queue << file }
workers.times { queue << nil }

t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
runner = lambda do
  loop do
    file = queue.pop
    break unless file

    env = {
      "RUBIK_TEST_PERF_RELAX" => "1",
      "RUBYOPT" => "-rbundler/setup #{ENV.fetch('RUBYOPT', nil)}".strip
    }
    env["RUBIK_TEST_SUITE"] = ENV["RUBIK_TEST_SUITE"] if ENV["RUBIK_TEST_SUITE"]
    begin
      output, status = Open3.capture2e(env, RbConfig.ruby, "-Ilib", "-Itest", file)
    rescue StandardError => e
      failures << "#{file}: runner failed (#{e.class}: #{e.message})"
      next
    end
    exit_label = status.exitstatus || status.termsig
    # Child output may contain arbitrary bytes (including invalid UTF-8 from
    # test fixtures); echo and match the summary in binary so a stray byte can
    # never crash the harness regardless of stdout encoding (issue #1368).
    binary_output = output.b
    $stdout.write("=== #{file} (exit #{exit_label}) ===\n#{binary_output}")
    $stdout.flush

    summary = begin
      summary_pattern.match(binary_output.rpartition("Finished in ").last)&.captures
    rescue StandardError => e
      failures << "#{file}: summary extraction failed (#{e.class}: #{e.message})"
      nil
    end
    if summary
      summary.each_with_index { |value, i| totals[i] += value.to_i }
    elsif status.success?
      failures << "#{file}: no Minitest summary line (exit #{exit_label})"
    end
    failures << "#{file}: exit #{exit_label}" unless status.success?
  end
end

threads = Array.new(workers) { Thread.new(&runner) }
threads.each(&:join)
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

puts format("%<runs>d runs, %<assertions>d assertions, %<failures>d failures, %<errors>d errors, %<skips>d skips",
            runs: totals[0], assertions: totals[1], failures: totals[2], errors: totals[3], skips: totals[4])
puts format("test:isolated wall: %<wall>.1fs (%<files>d files, %<workers>d workers, %<failed>d failed processes)",
            wall: wall, files: files.size, workers: workers, failed: failures.size)
failures.each { |entry| puts "test:isolated failure: #{entry}" }
$stdout.flush
exit(failures.empty? ? 0 : 1)
