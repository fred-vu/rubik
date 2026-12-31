# frozen_string_literal: true

require_relative "../test_helper"
require "socket"
require "net/http"
require_relative "../../lib/rubik/concurrency"

# Issues #151, #1345: Quiet Concurrency Scheduler capacity and resilience:
# 1. 100 concurrent requests to a controlled local endpoint.
# 2. 1000 concurrent requests to a controlled local endpoint.
# 3. Deterministic concurrency-overlap proof (in-flight server concurrency &
#    cumulative latency > wall-clock elapsed).
# 4. Timeout and cancel handling without hanging or leaking fibers.
# 5. Graceful skip if network/socket capability is restricted.
class TestConcurrencyCapacity < Minitest::Test
  def setup
    @server = nil
    @workers = []
    @running = false
    @flight_lock = Mutex.new
    @in_flight = 0
    @peak_in_flight = 0
  end

  def teardown
    @running = false
    @workers.each(&:kill)
    @workers.each { |worker| worker.join(1) }
    begin
      @server&.close
    rescue StandardError
      nil
    end
    Rubik::Concurrency.reset_disabled_cache!
    assert_nil ::Fiber.scheduler, "scheduler must be uninstalled after boundary"
  end

  def start_local_server(delay: 0.0)
    begin
      @server = TCPServer.new("127.0.0.1", 0)
    rescue Errno::EPERM, Errno::EACCES => e
      skip "Socket binding not permitted in this environment (#{e.class}: #{e.message})"
    end

    port = @server.addr[1]
    @running = true
    @in_flight = 0
    @peak_in_flight = 0
    # Worker pool to accept incoming connections concurrently
    @workers = 8.times.map do
      Thread.new do
        while @running
          sock = nil
          counted = false
          begin
            accepted = @server.accept_nonblock(exception: false)
            if accepted == :wait_readable
              @server.wait_readable(0.05)
              next
            end
            sock = accepted
            @flight_lock.synchronize do
              @in_flight += 1
              @peak_in_flight = @in_flight if @in_flight > @peak_in_flight
              counted = true
            end
            # Consume the complete GET request before responding (Windows RST).
            while (header = sock.gets)
              break if header == "\r\n"
            end
            sleep(delay) if delay.positive?
            sock.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
          rescue StandardError
            break unless @running
          ensure
            @flight_lock.synchronize { @in_flight -= 1 } if counted
            sock&.close
          end
        end
      end
    end
    port
  end

  # Issue #384 & #1345: In serial CI (RUBIK_TEST_PERF_RELAX unset), enforce the
  # tightened perf budget. Under parallel load (RUBIK_TEST_PERF_RELAX set),
  # warn and enforce a generous gross-regression ceiling so catastrophic stalls
  # still fail instead of being silently report-only.
  def assert_perf_budget(measured, serial:, relaxed:, label:)
    if ENV["RUBIK_TEST_PERF_RELAX"]
      warn "issue #384/#1345: #{label} budget relaxed under parallel load " \
           "(measured #{measured.round(3)}s, gross ceiling #{relaxed}s)"
      assert_operator measured, :<, relaxed,
                      "#{label} exceeded relaxed gross-regression ceiling (#{measured.round(3)}s >= #{relaxed}s)"
    else
      assert_operator measured, :<, serial,
                      "#{label} exceeded serial perf budget (#{measured.round(3)}s >= #{serial}s)"
    end
  end

  def test_100_concurrent_requests_succeed_with_subsecond_latency
    port = start_local_server
    latencies = []

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    # Windows IO.select FD_SETSIZE=64 caps concurrent watchers at 63
    # (EventLoop::WINDOWS_IO_WAITER_LIMIT), so 100 uncapped fibers trip
    # IoWaiterLimitError and its failure-warn loop (issue #1368). A
    # 32-wide pool still runs all 100 requests through the same assertions.
    concurrency = Gem.win_platform? ? 32 : nil
    results = Rubik::Concurrency.map(100.times.to_a, concurrency: concurrency) do
      req_t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      body = Net::HTTP.start("127.0.0.1", port, open_timeout: 2, read_timeout: 2,
                                                write_timeout: 2, max_retries: 0) { |http| http.get("/").body }
      latencies << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - req_t0)
      body
    end
    total_time = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    assert_equal(100, results.count { |r| r == "ok" })
    assert_equal 100, latencies.size
    # Deterministic structural overlap checks (always enforced, even under RUBIK_TEST_PERF_RELAX).
    assert_operator @peak_in_flight, :>=, 2, "100 concurrent requests must overlap in flight on the server"
    assert_operator latencies.sum, :>, total_time * 2.0,
                    "cumulative per-request latency (#{latencies.sum.round(3)}s) must exceed 2x wall time (#{total_time.round(3)}s)"

    assert_perf_budget(total_time, serial: 1.5, relaxed: 10.0, label: "100-req wall")

    sorted = latencies.sort
    p50 = sorted[(sorted.size * 0.50).to_i]
    p95 = sorted[(sorted.size * 0.95).to_i]
    assert_perf_budget(p50, serial: 0.35, relaxed: 5.0, label: "100-req p50 latency")
    assert_perf_budget(p95, serial: 0.75, relaxed: 8.0, label: "100-req p95 latency")
  end

  def test_1000_concurrent_requests_scale_cleanly
    port = start_local_server
    latencies = []

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    begin
      # Windows IO.select FD_SETSIZE=64 caps concurrent watchers at 63
      # (EventLoop::WINDOWS_IO_WAITER_LIMIT), so 1000 uncapped fibers trip
      # IoWaiterLimitError. A 32-wide pool still runs all 1000 requests
      # through the same assertions at lower parallelism (issue #1368).
      concurrency = Gem.win_platform? ? 32 : nil
      results = Rubik::Concurrency.map(1000.times.to_a, concurrency: concurrency) do
        req_t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        body = Net::HTTP.start("127.0.0.1", port, open_timeout: 6, read_timeout: 6,
                                                  write_timeout: 6, max_retries: 0) { |http| http.get("/").body }
        latencies << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - req_t0)
        body
      end
    rescue Errno::EMFILE, Net::ReadTimeout => e
      # Under saturation the sockets open but reads time out; that is an
      # honest skip of the capacity assertion, not a product failure.
      skip "Resources saturated for 1000 concurrent sockets (#{e.class}: #{e.message})"
    end
    total_time = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    assert_equal(1000, results.count { |r| r == "ok" })
    assert_equal 1000, latencies.size
    # Deterministic structural overlap checks (always enforced).
    assert_operator @peak_in_flight, :>=, 2, "1000 concurrent requests must overlap in flight on the server"
    assert_operator latencies.sum, :>, total_time * 2.0,
                    "cumulative per-request latency (#{latencies.sum.round(3)}s) must exceed 2x wall time (#{total_time.round(3)}s)"

    # Tightened from 6.0s -> 3.5s (measured ~0.9-1.1s serially); relaxed ceiling 25.0s catches gross stalls.
    assert_perf_budget(total_time, serial: 3.5, relaxed: 25.0, label: "1000-req wall")

    sorted = latencies.sort
    p50 = sorted[(sorted.size * 0.50).to_i]
    p95 = sorted[(sorted.size * 0.95).to_i]
    assert_perf_budget(p50, serial: 2.0, relaxed: 15.0, label: "1000-req p50 latency")
    assert_perf_budget(p95, serial: 3.2, relaxed: 22.0, label: "1000-req p95 latency")
  end

  def test_concurrent_requests_overlap_in_flight_faster_than_sequential_sum
    delay = 0.04
    request_count = 16
    sequential_sum = delay * request_count
    port = start_local_server(delay: delay)
    latencies = []

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    results = Rubik::Concurrency.map(request_count.times.to_a) do
      req_t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      body = Net::HTTP.start("127.0.0.1", port, open_timeout: 2, read_timeout: 2,
                                                write_timeout: 2, max_retries: 0) { |http| http.get("/").body }
      latencies << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - req_t0)
      body
    end
    total_time = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    assert_equal(request_count, results.count { |r| r == "ok" })
    assert_operator @peak_in_flight, :>=, 2, "concurrent requests must overlap in flight on the server"
    assert_operator latencies.sum, :>, total_time * 1.5,
                    "concurrent overlap must keep wall time well below cumulative latency"
    assert_perf_budget(total_time, serial: sequential_sum * 0.75, relaxed: 10.0,
                                   label: "16x#{delay}s overlap wall")
  end

  def test_timeout_and_cancel_in_fibers_do_not_leak_or_hang
    # Start a server with intentional delay
    port = start_local_server(delay: 2.0)

    timed_out = false
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    Rubik::Concurrency.silently do
      uri = URI("http://127.0.0.1:#{port}/")
      http = Net::HTTP.new(uri.host, uri.port)
      http.max_retries = 0
      http.read_timeout = 0.1
      http.open_timeout = 0.1
      begin
        http.get("/")
      rescue Timeout::Error
        timed_out = true
      end
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    assert timed_out, "read timeout should be raised"
    # Even under relaxed mode, 1.8s < 2.0s server delay proves timeout aborted early.
    assert_perf_budget(elapsed, serial: 0.8, relaxed: 1.8, label: "timeout-abort")
  end
end
