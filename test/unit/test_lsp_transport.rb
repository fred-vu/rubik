# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Focused unit tests for Rubik::LSP::Transport (issue #470). The transport
# was extracted from LSP::Client precisely so these phases — framing writes,
# response correlation, reader-thread lifecycle and the stop/shutdown
# inverse — can be exercised WITHOUT stubbing the whole client. No process
# is spawned: a pipe pair doubles the server side of the stdio channel.
class TestLSPTransport < Minitest::Test
  def setup
    @to_server_r, @to_server_w = IO.pipe
    @from_server_r, @from_server_w = IO.pipe
    # Binary mode on BOTH ends of both pipes: LSP JSON-RPC framing is
    # byte-exact CRLF, and Windows text-mode IO silently rewrites it —
    # the read side translates CRLF→LF (a framed header arrives as
    # "Content-Length: 45\n" and the framing assertion fails), while the
    # write side expands every \n to \r\n, corrupting Content-Length
    # counts. Production Transport#spawn binmodes its pipes for exactly
    # this reason; the test fixture must match.
    [@to_server_r, @to_server_w, @from_server_r, @from_server_w].each(&:binmode)
    @protocol_messages = []
    @transport = Rubik::LSP::Transport.new(
      root_dir: Dir.pwd,
      on_message: ->(msg) { @protocol_messages << msg }
    )
    @transport.instance_variable_set(:@stdin, @to_server_w)
    @transport.instance_variable_set(:@stdout, @from_server_r)
  end

  def teardown
    begin
      @to_server_r.close
    rescue
      nil
    end
    begin
      @to_server_w.close
    rescue
      nil
    end
    begin
      @from_server_r.close
    rescue
      nil
    end
    begin
      @from_server_w.close
    rescue
      nil
    end
    @transport.shutdown
  end

  def framed(body)
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
  end

  def test_new_transport_is_inert
    refute @transport.running
    refute @transport.alive?
    refute @transport.crashed?
    refute @transport.stale?
    assert_equal 0, @protocol_messages.size
  end

  def test_write_message_frames_bytes_exactly
    assert @transport.write_message({ jsonrpc: "2.0", method: "ping", params: {} })
    header = @to_server_r.gets
    assert_match(/\AContent-Length: \d+\r\n\z/, header)
    len = header.split(":", 2).last.strip.to_i
    assert_equal "\r\n", @to_server_r.read(2)
    body = @to_server_r.read(len)
    parsed = JSON.parse(body)
    assert_equal "ping", parsed["method"]
    assert_equal "2.0", parsed["jsonrpc"]
  end

  def test_reader_thread_correlates_response_and_wakes_waiter
    @transport.start_reader_thread
    @transport.instance_variable_get(:@pending_requests)[7] = 0.0
    @from_server_w.write(framed({ "jsonrpc" => "2.0", "id" => 7, "result" => { "ok" => true } }.to_json))
    @from_server_w.flush

    result = @transport.wait_for_response(7, timeout: 2)
    assert_equal({ "ok" => true }, result)
  end

  def test_server_request_and_notification_go_to_on_message_not_correlation
    @transport.start_reader_thread
    @transport.instance_variable_get(:@pending_requests)[3] = 0.0

    @from_server_w.write(framed({ "jsonrpc" => "2.0", "id" => 3, "method" => "workspace/configuration", "params" => {} }.to_json))
    @from_server_w.write(framed({ "jsonrpc" => "2.0", "method" => "textDocument/publishDiagnostics", "params" => { "uri" => "file:///x.rb", "diagnostics" => [] } }.to_json))
    @from_server_w.flush

    wait_until { @protocol_messages.size == 2 }
    assert_equal "workspace/configuration", @protocol_messages.first["method"]
    assert_equal "textDocument/publishDiagnostics", @protocol_messages.last["method"]
    # Server request IDs must never satisfy a pending client request (issue #206).
    error = assert_raises(Rubik::LSP::Transport::RequestError) do
      @transport.wait_for_response(3, timeout: 0.05)
    end
    assert_equal :timeout, error.reason
  end

  def test_late_response_for_non_pending_id_is_discarded
    @transport.start_reader_thread
    @from_server_w.write(framed({ "jsonrpc" => "2.0", "id" => 99, "result" => nil }.to_json))
    @from_server_w.flush
    wait_until { !@transport.instance_variable_get(:@responses).empty? }

    error = assert_raises(Rubik::LSP::Transport::RequestError) do
      @transport.wait_for_response(1, timeout: 0.05)
    end
    assert_equal :timeout, error.reason
  end

  def test_reader_eof_marks_crashed_and_fails_pending_requests
    @transport.instance_variable_set(:@running, true)
    @transport.start_reader_thread
    @transport.instance_variable_get(:@pending_requests)[1] = 0.0

    @from_server_w.close # EOF for the reader

    error = assert_raises(Rubik::LSP::Transport::RequestError) do
      @transport.wait_for_response(1, timeout: 2)
    end
    assert_equal :reader_failure, error.reason
    assert @transport.crashed?, "reader EOF while running must mark the transport crashed"
    refute @transport.alive?
  end

  # Dead waiter double: shutdown skips its kill_tree branch when the waiter
  # reports dead (mirrors the DeadWaiter pattern in the client error paths).
  class FakeWaiter
    def pid = 4_242_424

    def alive? = false

    def join(*) = nil

    def kill = nil
  end

  # Never makes write progress: write_until must hit its deadline instead of
  # parking forever on @write_mutex (issue #555).
  class StalledStdin
    def closed? = false
    def write_nonblock(*) = :wait_writable
    def wait_writable(*) = true
    def flush; end
    def close; end
  end

  def fake_waiter
    @fake_waiter ||= FakeWaiter.new
  end

  def test_shutdown_retracts_resources_and_is_idempotent_safe
    reader = Thread.new { sleep 30 }
    @transport.instance_variable_set(:@reader_thr, reader)
    @transport.instance_variable_set(:@wait_thr, fake_waiter)
    @transport.instance_variable_set(:@running, true)

    @transport.shutdown

    refute @transport.running
    refute @transport.crashed?
    assert @to_server_w.closed?
    assert @from_server_r.closed?
    assert_nil @transport.instance_variable_get(:@reader_thr)
  end

  def test_write_message_uses_deadline_bounded_write
    @transport.instance_variable_set(:@stdin, StalledStdin.new)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @transport.stub(:write_timeout, 0.05) do
      refute @transport.write_message({ jsonrpc: "2.0", method: "ping", params: {} })
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 2.0, "a full pipe must fail at the deadline, not park forever"
    assert_match(/write failed/, @transport.instance_variable_get(:@reader_failure))
  end

  # --- Issue #601: bounded Content-Length framing ----------------------------

  def assert_reader_failed_for_frame(frame, failure_pattern)
    @transport.instance_variable_set(:@running, true)
    @transport.start_reader_thread
    @transport.instance_variable_get(:@pending_requests)[1] = 0.0

    @from_server_w.write(frame)
    @from_server_w.close

    error = assert_raises(Rubik::LSP::Transport::RequestError) do
      @transport.wait_for_response(1, timeout: 2)
    end
    assert_equal :reader_failure, error.reason
    assert_match(failure_pattern, @transport.instance_variable_get(:@reader_failure))
    assert @transport.crashed?, "invalid framing must break the reader loop, not park it"
  end

  def test_non_positive_content_length_fails_reader
    assert_reader_failed_for_frame(
      "Content-Length: 0\r\n\r\n",
      /invalid Content-Length: 0/
    )
  end

  def test_oversized_content_length_fails_reader_instead_of_blocking
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_reader_failed_for_frame(
      "Content-Length: #{Rubik::LSP::Transport::MAX_FRAME_SIZE + 1}\r\n\r\n",
      /invalid Content-Length: #{Regexp.escape((Rubik::LSP::Transport::MAX_FRAME_SIZE + 1).to_s)}/
    )
    # The garbage header must fail fast, not park on an unbounded read.
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, :<, 2.0
  end

  def test_max_frame_size_boundary_payload_is_accepted
    @transport.instance_variable_set(:@running, true)
    @transport.start_reader_thread
    @transport.instance_variable_get(:@pending_requests)[7] = 0.0

    body = JSON.dump(jsonrpc: "2.0", id: 7, result: { "ok" => true })
    @from_server_w.write(framed(body))
    @from_server_w.close

    msg = @transport.wait_for_response(7, timeout: 2)
    assert_equal({ "ok" => true }, msg, "a legal frame must still correlate normally")
  end

  # Issue #631: a valid Content-Length followed by a stalled body used to park
  # the reader forever while alive? kept reporting a healthy server.
  def test_stalled_body_read_times_out_and_fails_reader
    @transport.instance_variable_set(:@running, true)
    @transport.stub(:body_read_timeout, 0.05) do
      @transport.start_reader_thread
      @from_server_w.write("Content-Length: 100\r\n\r\npartial")
      @from_server_w.flush

      stopped = wait_until(2) { !@transport.instance_variable_get(:@reader_alive) }
      assert stopped, "reader must give up on a stalled body instead of parking forever"
    end

    assert_match(/body read timed out/, @transport.instance_variable_get(:@reader_failure))
    assert @transport.crashed?, "a stalled body must break the reader loop"
    refute @transport.alive?, "a parked reader must not report a healthy server"
  end

  def test_eof_mid_body_marks_reader_failed
    @transport.instance_variable_set(:@running, true)
    @transport.start_reader_thread
    @from_server_w.write("Content-Length: 100\r\n\r\npartial")
    @from_server_w.close

    assert wait_until(2) { !@transport.instance_variable_get(:@reader_alive) }
    assert_match(/mid-body/, @transport.instance_variable_get(:@reader_failure))
    refute @transport.alive?
  end

  def test_slow_continuous_body_read_resets_inactivity_deadline
    @transport.instance_variable_set(:@running, true)
    @transport.instance_variable_get(:@pending_requests)[42] = 0.0
    body = JSON.dump(jsonrpc: "2.0", id: 42, result: { "streamed" => true, "pad" => "x" * 16 })
    chunks = body.scan(/.{1,16}/m)

    @transport.stub(:body_read_timeout, 0.15) do
      @transport.start_reader_thread
      writer = Thread.new do
        @from_server_w.write("Content-Length: #{body.bytesize}\r\n\r\n")
        @from_server_w.flush
        chunks.each do |chunk|
          sleep 0.05
          @from_server_w.write(chunk)
          @from_server_w.flush
        end
      end

      msg = @transport.wait_for_response(42, timeout: 2)
      writer.join
      assert_equal({ "streamed" => true, "pad" => "x" * 16 }, msg)
    end
  end

  def test_content_length_with_garbage_suffix_fails_reader
    assert_reader_failed_for_frame(
      "Content-Length: 10abc\r\n\r\n0123456789",
      /invalid Content-Length: "10abc"/
    )
  end

  def test_duplicate_content_length_header_fails_reader
    assert_reader_failed_for_frame(
      "Content-Length: 5\r\nContent-Length: 5\r\n\r\nhello",
      /duplicate Content-Length header/
    )
  end

  def test_oversized_header_line_fails_reader
    huge_header = "X-Pad: #{'a' * (Rubik::LSP::Transport::ReadFramer::MAX_HEADER_LINE_BYTES + 16)}\r\n\r\n"
    assert_reader_failed_for_frame(huge_header, /header line exceeded/)

    failures = []
    framer = Rubik::LSP::Transport::ReadFramer.new(
      stdout: -> { StringIO.new(huge_header) },
      on_failure: ->(msg) { failures << msg },
      reader_failed: -> { !failures.empty? }
    )
    assert_nil framer.read_frame
    assert_match(/header line exceeded/, failures.first)
  end

  def test_excessive_header_count_fails_reader
    headers = (1..(Rubik::LSP::Transport::ReadFramer::MAX_HEADER_COUNT + 2)).map { |i| "X-H-#{i}: 1\r\n" }.join
    assert_reader_failed_for_frame("#{headers}\r\n", /too many headers/)
  end

  def test_shutdown_clears_handles_and_bounds_wait_join
    stub_waiter = Object.new
    join_args = []
    stub_waiter.define_singleton_method(:alive?) { true }
    stub_waiter.define_singleton_method(:pid) { 999_999 }
    stub_waiter.define_singleton_method(:join) do |timeout = nil|
      join_args << timeout
      nil
    end

    @transport.instance_variable_set(:@wait_thr, stub_waiter)
    @transport.instance_variable_set(:@stdin, StringIO.new)
    @transport.instance_variable_set(:@stdout, StringIO.new)
    @transport.instance_variable_set(:@stderr, StringIO.new)

    logged = []
    Rubik::Platform.stub(:kill_tree, nil) do
      Rubik::Log.stub(:warn, ->(sub, msg) { logged << [sub, msg] }) do
        @transport.shutdown
      end
    end

    assert_equal [Rubik::LSP::Transport::WAIT_JOIN_TIMEOUT], join_args
    assert_nil @transport.instance_variable_get(:@wait_thr)
    assert_nil @transport.instance_variable_get(:@stdin)
    assert_nil @transport.instance_variable_get(:@stdout)
    assert_nil @transport.instance_variable_get(:@stderr)
    assert(logged.any? { |sub, msg| sub == :lsp && msg.include?("did not exit") })
  end

  def test_shutdown_continues_to_kill_tree_when_earlier_steps_fail
    steps = []
    failing_drain = Object.new
    failing_drain.define_singleton_method(:stop) do
      steps << :stderr_drain_stop
      raise IOError, "drain stop boom"
    end

    failing_reader = Object.new
    failing_reader.define_singleton_method(:kill) do
      steps << :reader_kill
      raise "reader kill boom"
    end
    failing_reader.define_singleton_method(:join) do |_timeout = nil|
      steps << :reader_join
      raise "reader join boom"
    end

    make_failing_pipe = lambda do |label|
      io = Object.new
      io.define_singleton_method(:close) do
        steps << label
        raise IOError, "#{label} boom"
      end
      io
    end

    stub_waiter = Object.new
    stub_waiter.define_singleton_method(:alive?) { true }
    stub_waiter.define_singleton_method(:pid) { 888_888 }
    stub_waiter.define_singleton_method(:join) do |timeout = nil|
      steps << [:wait_join, timeout]
      self
    end

    @transport.instance_variable_set(:@stderr_drain, failing_drain)
    @transport.instance_variable_set(:@reader_thr, failing_reader)
    @transport.instance_variable_set(:@stdin, make_failing_pipe.call(:stdin_close))
    @transport.instance_variable_set(:@stdout, make_failing_pipe.call(:stdout_close))
    @transport.instance_variable_set(:@stderr, make_failing_pipe.call(:stderr_close))
    @transport.instance_variable_set(:@wait_thr, stub_waiter)
    @transport.instance_variable_set(:@server_identity, "ident-888")

    killed = []
    logged = []
    Rubik::Platform.stub(:kill_tree, lambda { |pid, **kwargs|
      steps << :kill_tree
      killed << [pid, kwargs[:identity]]
    }) do
      Rubik::Log.stub(:warn, ->(sub, msg) { logged << [sub, msg] }) do
        @transport.shutdown
      end
    end

    assert_equal [
      :stderr_drain_stop,
      :reader_kill,
      :stdin_close,
      :stdout_close,
      :stderr_close,
      :reader_join,
      :kill_tree,
      [:wait_join, Rubik::LSP::Transport::WAIT_JOIN_TIMEOUT]
    ], steps
    assert_equal [[888_888, "ident-888"]], killed
    assert_nil @transport.instance_variable_get(:@stderr_drain)
    assert_nil @transport.instance_variable_get(:@reader_thr)
    assert_nil @transport.instance_variable_get(:@stdin)
    assert_nil @transport.instance_variable_get(:@stdout)
    assert_nil @transport.instance_variable_get(:@stderr)
    assert_nil @transport.instance_variable_get(:@wait_thr)
    assert_nil @transport.instance_variable_get(:@server_identity)

    ["drain stop boom", "reader kill boom", "stdin_close boom", "stdout_close boom", "stderr_close boom", "reader join boom"].each do |needle|
      assert(logged.any? { |sub, msg| sub == :lsp && msg.include?(needle) }, "expected :lsp warning for #{needle}, got #{logged.inspect}")
    end
  end

  def test_shutdown_logs_kill_tree_failure_and_still_joins_waiter
    join_called = false
    stub_waiter = Object.new
    stub_waiter.define_singleton_method(:alive?) { true }
    stub_waiter.define_singleton_method(:pid) { 777_777 }
    stub_waiter.define_singleton_method(:join) do |_timeout = nil|
      join_called = true
      self
    end

    @transport.instance_variable_set(:@wait_thr, stub_waiter)
    @transport.instance_variable_set(:@server_identity, "ident-777")

    logged = []
    Rubik::Platform.stub(:kill_tree, ->(*_args, **_kwargs) { raise Errno::EPERM, "kill_tree denied" }) do
      Rubik::Log.stub(:warn, ->(sub, msg) { logged << [sub, msg] }) do
        @transport.shutdown
      end
    end

    assert join_called, "waiter join must still run after kill_tree raises"
    assert_nil @transport.instance_variable_get(:@wait_thr)
    assert_nil @transport.instance_variable_get(:@server_identity)
    assert(logged.any? { |sub, msg| sub == :lsp && msg.include?("kill_tree") && msg.include?("kill_tree denied") },
           "expected :lsp warning for kill_tree failure, got #{logged.inspect}")
  end

  def test_repair_probe_spawns_with_credential_free_env
    dir = Dir.mktmpdir("rubik_probe_env")
    ctx = Rubik::Runtime::Context.new
    captured_env = nil
    orig_spawn = Process.method(:spawn)
    fake_spawn = lambda do |env, *_argv, **_opts|
      captured_env = env
      orig_spawn.call(RbConfig.ruby, "-e", "exit 0")
    end

    probe = Rubik::LSP::RepairProbe.new(root_dir: dir)
    env_snap = snapshot_env("OPENAI_API_KEY")
    ENV["OPENAI_API_KEY"] = "sk-probe-secret-test"
    begin
      Process.stub(:spawn, fake_spawn) do
        ok, _diag = probe.verify("command", "ruby", RbConfig.ruby, ctx, probe_args: ["--version"])
        assert ok
      end
      assert_kind_of Hash, captured_env
      assert_nil captured_env["OPENAI_API_KEY"], "RepairProbe must strip host credentials before spawning"
    ensure
      ctx.dispose
      restore_env(env_snap)
      remove_temp_dir(dir)
    end
  end

  def test_diagnostics_reset_pull_state_terminates_live_pull_threads
    doc_mutex = Mutex.new
    store = Rubik::LSP::DocumentStore.new(Mutex.new, ConditionVariable.new)
    started = Queue.new
    blocking_transport = Object.new
    blocking_transport.define_singleton_method(:send_request) do |_method, _params, timeout: 5|
      started << true
      sleep(timeout)
      nil
    end

    diagnostics = Rubik::LSP::Diagnostics.new(
      document_store: store,
      document_mutex: doc_mutex,
      transport: blocking_transport,
      alive: -> { true },
      normalize_path: ->(p) { p },
      document_uri: ->(p) { "file://#{p}" }
    )

    assert diagnostics.send_pull_diagnostics_unlocked("/tmp/a.rb", 1)
    started.pop
    tracked = diagnostics.instance_variable_get(:@pull_threads).to_a
    assert_equal 1, tracked.size
    assert tracked.first.alive?

    diagnostics.reset_pull_state!
    refute tracked.first.alive?, "reset_pull_state! must kill and join live pull threads"
    assert_empty diagnostics.instance_variable_get(:@pull_threads)
  end

  def test_diagnostics_stale_pull_spawn_killed_when_reset_interleaves
    doc_mutex = Mutex.new
    store = Rubik::LSP::DocumentStore.new(Mutex.new, ConditionVariable.new)
    spawned_thread = nil
    reset_called = false

    blocking_transport = Object.new
    blocking_transport.define_singleton_method(:send_request) do |_method, _params, timeout: 5|
      sleep(timeout)
      nil
    end

    diagnostics = Rubik::LSP::Diagnostics.new(
      document_store: store,
      document_mutex: doc_mutex,
      transport: blocking_transport,
      alive: -> { true },
      normalize_path: ->(p) { p },
      document_uri: ->(p) { "file://#{p}" }
    )

    # Simulate reset_pull_state! interleaving between Thread.new and the
    # post-spawn @pull_threads registration.
    orig_thread_new = Thread.method(:new)
    Thread.stub(:new, lambda { |&blk|
      thr = orig_thread_new.call(&blk)
      spawned_thread = thr
      unless reset_called
        reset_called = true
        diagnostics.reset_pull_state!
      end
      thr
    }) do
      assert diagnostics.send_pull_diagnostics_unlocked("/tmp/race.rb", 1)
    end

    refute_nil spawned_thread
    refute spawned_thread.alive?, "pull thread spawned across a generation reset must be killed rather than orphaned"
    assert_empty diagnostics.instance_variable_get(:@pull_threads)
  end
end
