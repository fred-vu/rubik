# frozen_string_literal: true

require_relative "../test_helper"
require "socket"
require_relative "../../lib/rubik/concurrency"

# Issue #1343: Platform IO.select FD_SETSIZE ceiling/warning on Windows and
# cross-platform (Windows-compatible) scheduler smoke test.
class TestConcurrencyWindowsIoLimit < Minitest::Test
  def teardown
    Rubik::Concurrency.reset_disabled_cache!
    refute Rubik::Concurrency.active?, "boundary must not leak past the call"
    assert_nil ::Fiber.scheduler, "scheduler must be uninstalled after every call"
  end

  def test_default_io_waiter_limit_matches_platform
    assert_equal 64, Rubik::Concurrency::EventLoop::WINDOWS_FD_SETSIZE
    assert_equal 63, Rubik::Concurrency::EventLoop::WINDOWS_IO_WAITER_LIMIT

    loop = Rubik::Concurrency::EventLoop.new
    if Gem.win_platform?
      assert_equal Rubik::Concurrency::EventLoop::WINDOWS_IO_WAITER_LIMIT, loop.io_waiter_limit
    else
      assert_nil loop.io_waiter_limit
    end
  ensure
    loop&.shutdown
  end

  def test_io_waiter_limit_warns_near_ceiling_and_raises_actionable_error_when_exceeded
    assert_operator Rubik::Concurrency::IoWaiterLimitError, :<, Rubik::Concurrency::Error

    loop = Rubik::Concurrency::EventLoop.new(io_waiter_limit: 5)
    scheduler = Rubik::Concurrency::Scheduler.new(loop)
    ::Fiber.set_scheduler(scheduler)

    pipes = 6.times.map { ::IO.pipe }
    warnings = []
    limit_error = nil
    second_waiter_same_io_ok = false

    orig_warn = Rubik::Log.method(:warn)
    Rubik::Log.define_singleton_method(:warn) do |subsystem, msg = nil|
      warnings << [subsystem, msg]
      orig_warn.call(subsystem, msg)
    end

    begin
      # Park 5 fibers on 5 distinct IOs (ceiling = 5; 80% warning threshold = 4).
      5.times do |i|
        loop.spawn_fiber { pipes[i][0].wait_readable(5.0) }
      end

      # A second waiter on an already-watched IO must NOT trip the unique-IO cap.
      loop.spawn_fiber do
        sleep 0.01
        pipes[0][0].wait_readable(0.02)
        second_waiter_same_io_ok = true
      end

      # A 6th distinct IO exceeds io_waiter_limit (5) and must raise IoWaiterLimitError.
      loop.spawn_fiber do
        sleep 0.02
        begin
          pipes[5][0].wait_readable(0.5)
        rescue Rubik::Concurrency::IoWaiterLimitError => e
          limit_error = e
        end
        # Unblock the 5 waiting fibers so the loop drains cleanly.
        5.times { |i| pipes[i][1].write("x") }
      end

      loop.run_until_drained(timeout: 2.0)
    ensure
      Rubik::Log.define_singleton_method(:warn, orig_warn)
      ::Fiber.set_scheduler(nil)
      loop.shutdown
      pipes.flatten.each do |io|
        io.close unless io.closed?
      rescue StandardError
        nil
      end
    end

    assert second_waiter_same_io_ok, "second fiber on an already-watched IO must not trip the unique-IO limit"
    refute_nil limit_error, "exceeding io_waiter_limit must raise IoWaiterLimitError"
    assert_match(/Cannot watch more than 5 concurrent IOs/, limit_error.message)
    assert_match(/FD_SETSIZE=6/, limit_error.message)
    assert_match(/concurrency:/, limit_error.message)

    limit_warnings = warnings.select { |(sub, msg)| sub == :concurrency && msg.to_s.include?("approaching platform IO.select limit") }
    assert_equal 1, limit_warnings.size, "approaching-limit warning must fire once per loop lifecycle (got #{limit_warnings.size})"
  end

  # Cross-platform smoke test (runs on Linux, macOS, and Windows CI Ruby 4.0):
  # exercises timers, TCP loopback socket I/O, self-pipe cross-thread wakes,
  # and bounded Rubik::Concurrency.map without POSIX-only primitives.
  def test_windows_compatible_scheduler_smoke
    begin
      server = TCPServer.new("127.0.0.1", 0)
    rescue Errno::EPERM, Errno::EACCES => e
      skip "Socket binding not permitted in this environment (#{e.class}: #{e.message})"
    end

    port = server.addr[1]
    accept_thread = Thread.new do
      4.times do
        sock = server.accept
        req = sock.gets
        sock.write("echo:#{req}")
        sock.close
      end
    rescue StandardError
      nil
    end

    results = Rubik::Concurrency.map((1..4).to_a, concurrency: 4) do |n|
      sock = TCPSocket.new("127.0.0.1", port)
      begin
        sock.write("msg-#{n}\n")
        sock.gets&.strip
      ensure
        sock.close
      end
    end

    assert_equal ["echo:msg-1", "echo:msg-2", "echo:msg-3", "echo:msg-4"], results
  ensure
    accept_thread&.join(1)
    accept_thread&.kill if accept_thread&.alive?
    begin
      server&.close
    rescue StandardError
      nil
    end
  end
end
