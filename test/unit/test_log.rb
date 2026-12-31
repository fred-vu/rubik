# frozen_string_literal: true

require_relative "../test_helper"
require "timeout"

# G6 structured logging core: level filtering, env override, single-line
# format, and emit error-isolation.
class TestLog < Minitest::Test
  # Splits each write in two with a thread yield between halves: without
  # serialized emit, concurrent writers interleave fragments deterministically.
  class YieldingSink
    attr_reader :chunks

    def initialize
      @chunks = []
    end

    def puts(line)
      midpoint = line.length / 2
      @chunks << line[0, midpoint]
      Thread.pass
      @chunks << line[midpoint..]
    end
    alias write puts

    def flush; end
  end

  def with_log_level(level)
    old = ENV.fetch("RUBIK_LOG_LEVEL", nil)
    ENV["RUBIK_LOG_LEVEL"] = level
    yield
  ensure
    if old.nil?
      ENV.delete("RUBIK_LOG_LEVEL")
    else
      ENV["RUBIK_LOG_LEVEL"] = old
    end
  end

  def test_warn_and_error_emit_by_default
    out, err = capture_io do
      Rubik::Log.warn(:runtime, "beware")
      Rubik::Log.error(:runtime, "broken")
      Rubik::Log.info(:runtime, "quiet")
      Rubik::Log.debug(:runtime, "quieter")
    end

    assert_empty out
    assert_includes err, "[rubik] warn runtime: beware"
    assert_includes err, "[rubik] error runtime: broken"
    refute_includes err, "quiet"
  end

  def test_log_level_env_opens_info_and_debug
    with_log_level("info") do
      _out, err = capture_io do
        Rubik::Log.info(:test, "visible now")
        Rubik::Log.debug(:test, "still hidden")
      end
      assert_includes err, "[rubik] info test: visible now"
      refute_includes err, "still hidden"
    end
  end

  def test_invalid_log_level_falls_back_to_warn
    with_log_level("shout") do
      _out, err = capture_io do
        Rubik::Log.warn(:test, "still warned")
        Rubik::Log.info(:test, "filtered")
      end
      assert_includes err, "still warned"
      refute_includes err, "filtered"
    end
  end

  def test_emit_never_raises
    broken_stderr = ->(_line) { raise IOError, "io dead" }
    assert_silent do
      # stub inside the capture: assert_silent swaps $stderr to a StringIO,
      # and the stub must patch THAT object to intercept the write
      $stderr.stub(:puts, broken_stderr) { Rubik::Log.warn(:test, "ok") }
    end
  end

  def test_warn_once_caps_keys_and_reset_clears_state
    Rubik::Log.reset_warn_once!
    cap = Rubik::Log::MAX_WARN_ONCE_KEYS

    _out, err = capture_io do
      cap.times { |i| Rubik::Log.warn_once("k-#{i}", :test, "msg-#{i}") }
      Rubik::Log.warn_once("k-0", :test, "dup-msg-0")
      Rubik::Log.warn_once("overflow-key", :test, "should-not-emit")
    end

    assert_equal cap, err.lines.size, "warn_once must cap distinct keys at MAX_WARN_ONCE_KEYS"
    refute_includes err, "dup-msg-0"
    refute_includes err, "should-not-emit"

    Rubik::Log.reset_warn_once!
    _out, after_reset = capture_io do
      Rubik::Log.warn_once("k-0", :test, "after-reset")
    end
    assert_includes after_reset, "after-reset"
  ensure
    Rubik::Log.reset_warn_once!
  end

  def test_forwarder_supports_message_and_block_forms_and_level_gating
    forwarder = Rubik::Log.forwarder(:fw)
    block_called_at_debug = false

    _out, err = capture_io do
      forwarder.warn("plain message")
      forwarder.warn { "block message" }
      forwarder.warn("progname") { "progname block message" }
      forwarder.debug do
        block_called_at_debug = true
        "hidden debug"
      end
    end

    assert_includes err, "[rubik] warn fw: plain message"
    assert_includes err, "[rubik] warn fw: block message"
    assert_includes err, "[rubik] warn fw: progname block message"
    refute_includes err, "hidden debug"
    refute block_called_at_debug, "Forwarder must not evaluate block when level is filtered"
  end

  def test_concurrent_emits_serialize_writes_without_interleaving
    sink = YieldingSink.new
    worker_count = 8
    lines_per_worker = 25
    start = Queue.new
    workers = Array.new(worker_count) do |worker|
      Thread.new do
        start.pop
        lines_per_worker.times { |i| Rubik::Log.warn(:test, "t#{worker}-i#{i}") }
      end
    end
    worker_count.times { start << :go }

    RubikTestStderrSafety.swap(sink) do
      joined = workers.map { |worker| worker.join(5) }
      assert joined.all?, "concurrent emits must finish without deadlock"
    end
    assert_equal worker_count * lines_per_worker * 2, sink.chunks.size

    expected = Array.new(worker_count) do |worker|
      Array.new(lines_per_worker) { |i| "[rubik] warn test: t#{worker}-i#{i}" }
    end.flatten
    assert_equal expected.sort, sink.chunks.each_slice(2).map(&:join).sort
  end

  def test_reentrant_emit_completes_without_deadlock
    lines = []
    nested_sink = StringIO.new
    nested = false
    sink = Object.new
    sink.define_singleton_method(:write) { |_data| nil }
    sink.define_singleton_method(:flush) { nil }
    sink.define_singleton_method(:puts) do |line|
      lines << line
      next if nested

      nested = true
      RubikTestStderrSafety.swap(nested_sink) { Rubik::Log.warn(:test, "nested") }
    end
    RubikTestStderrSafety.swap(sink) do
      Timeout.timeout(3) { Rubik::Log.warn(:test, "outer") }
    end

    assert_equal ["[rubik] warn test: outer"], lines
    assert_equal "[rubik] warn test: nested\n", nested_sink.string
  end

  # Issue #1368: a leaked emitting thread must survive another thread swapping
  # and closing the swapped-in capture IO. Serializing swap/close with emit
  # prevents the write-vs-close overlap that segfaults inside MRI's IO write
  # path on Windows (not rescuable as a Ruby exception).
  def test_emit_survives_stderr_swap_and_close_under_concurrency
    stop = Queue.new
    emitted = 0
    worker = Thread.new do
      loop do
        break unless stop.empty?

        Rubik::Log.warn(:test, "race-#{emitted += 1}")
        Thread.pass
      end
    end

    # A real fd-backed sink exercises IO close (the Windows segfault path);
    # drain the reader so a full pipe buffer never stalls the emitting thread.
    reader, pipe_writer = IO.pipe
    drain = Thread.new { reader.read until reader.eof? }
    previous = pipe_writer
    last_capture = nil
    RubikTestStderrSafety.swap(pipe_writer) do
      20.times do
        capture = RubikTestStderrSafety.wrap(StringIO.new)
        Rubik::Log::EMIT_MONITOR.synchronize do
          $stderr = capture
          previous.close unless previous.closed?
        end
        previous = capture
        last_capture = capture
        Thread.pass
      end
    end

    stop << :done
    assert worker.join(5), "concurrent emit must finish without deadlock"
    assert_operator emitted, :>, 0
    assert last_capture.string.lines.all? { |line| line.start_with?("[rubik] warn test: race-") && line.end_with?("\n") },
           "lines reaching the final capture must be intact"
  ensure
    previous&.close unless previous&.closed?
    pipe_writer.close unless pipe_writer.closed?
    drain&.join(2)
    reader.close unless reader.closed?
  end

  # Issue #1368: $stderr is process-global, so a leaked thread's Log.warn can
  # hit a capture sink owned by a later test after that test has restored
  # $stderr and dropped its reference. Guarded swaps keep writes, restores,
  # and GC from overlapping on the same sink.
  def test_leaked_emitter_survives_repeated_captures_and_gc
    stop = Queue.new
    emitted = 0
    worker = Thread.new do
      loop do
        break unless stop.empty?

        Rubik::Log.warn(:test, "leaked-#{emitted += 1}")
        Thread.pass
      end
    end

    final_capture = nil
    30.times do
      RubikTestStderrSafety.swap(StringIO.new) do |sink|
        $stderr.puts "direct-#{sink.object_id}" # rubocop:disable Style/StderrPuts
        final_capture = sink
      end
      GC.start
    end

    stop << :done
    assert worker.join(5), "leaked emitter must finish without deadlock"
    assert_operator emitted, :>, 0
    assert(final_capture.string.lines.all? do |line|
      line.end_with?("\n") && (line.start_with?("[rubik] warn test: leaked-") || line.start_with?("direct-"))
    end, "lines reaching capture sinks must stay intact")
  end

  # GuardedSink#string hands back a detached snapshot: returning StringIO's
  # live buffer would let a caller mutate it (or GC/realloc it under a
  # concurrent leaked emitter) while the sink appends to the same String.
  def test_guarded_sink_string_returns_a_detached_snapshot
    sink = RubikTestStderrSafety.wrap(StringIO.new)
    sink.puts "first"
    snapshot = sink.string
    snapshot << "corrupted"
    snapshot.clear
    sink.puts "second"

    assert_equal "first\nsecond\n", sink.string
    refute_same sink.string, sink.string
  end

  def test_stable_stderr_uses_a_private_handle
    refute_same Rubik::Log::DEFAULT_STDERR, Rubik::Log::STABLE_STDERR
    assert Rubik::Log::STABLE_STDERR.sync
    return if Rubik::Log::STABLE_STDERR.equal?(Rubik::Log::DEFAULT_STDERR)

    refute_equal Rubik::Log::DEFAULT_STDERR.fileno, Rubik::Log::STABLE_STDERR.fileno,
                 "STABLE_STDERR must not alias fd 2, which callers can reopen or close"
  end
end
