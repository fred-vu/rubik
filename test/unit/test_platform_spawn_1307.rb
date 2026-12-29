# frozen_string_literal: true

require_relative "../test_helper"
require "minitest/mock"

# Issue #1307: spawning a forward-slashed .cmd/.bat shim on Windows made the
# child print "The system cannot find the path specified." before any pipe was
# wired, so the operator only ever saw "handshake failed: <class>: <message>".
# These tests pin the spawn-boundary guard (Rubik::Platform::Spawn), the stderr
# tail now attached to the failure log, and that a spawn-level Errno surfaces
# as itself instead of as a generic handshake failure. Platform-specific
# behaviour is asserted through the injectable windows: argument so the suite
# is not dead on a POSIX CI box.
class TestPlatformSpawn1307 < Minitest::Test
  NOOP = ->(*_args) {}

  def setup
    @tmp = Dir.mktmpdir("rubik_spawn_1307")
  end

  def teardown
    remove_temp_dir(@tmp) if File.directory?(@tmp)
  end

  # --- (c) Windows backslash normalisation helper ---------------------------

  def test_normalize_binary_flips_slashes_only_on_windows
    assert_equal "C:\\Tools\\ruby-lsp.cmd",
                 Rubik::Platform::Spawn.normalize_binary("C:/Tools/ruby-lsp.cmd", windows: true)
    assert_equal "C:/Tools/ruby-lsp.cmd",
                 Rubik::Platform::Spawn.normalize_binary("C:/Tools/ruby-lsp.cmd", windows: false)
  end

  def test_prepare_argv_rewrites_argv0_only_and_never_mutates_the_input
    argv = ["C:/Tools/ruby-lsp.cmd", "--stdio", "a/b/c"]
    prepared = Rubik::Platform::Spawn.prepare_argv(argv, windows: true)

    assert_equal "C:\\Tools\\ruby-lsp.cmd", prepared[0]
    assert_equal ["--stdio", "a/b/c"], prepared[1..]
    assert_equal "C:/Tools/ruby-lsp.cmd", argv[0], "input argv must not be mutated in place"
  end

  # --- (a) chdir validation before Open3.popen3 -----------------------------

  def test_validate_chdir_raises_catchable_error_for_a_missing_directory
    missing = File.join(@tmp, "no-such-dir")
    logged = []
    error = nil
    Rubik::Log.stub(:error, ->(area, message) { logged << [area, message] }) do
      error = assert_raises(Rubik::Error) do
        Rubik::Platform::Spawn.validate_chdir!(missing, context: "LSP server")
      end
    end

    assert_kind_of Rubik::Platform::SpawnError, error
    assert_includes error.message, "working directory does not exist"
    assert_includes error.message, missing
    assert_equal 1, logged.size, "the missing chdir must be reported through Rubik::Log"
    assert_equal :platform, logged.first[0]
  end

  def test_validate_chdir_accepts_nil_and_an_existing_directory
    assert_nil Rubik::Platform::Spawn.validate_chdir!(nil, context: "x")
    assert_equal @tmp, Rubik::Platform::Spawn.validate_chdir!(@tmp, context: "x")
  end

  # --- (e) TOCTOU revalidation of argv[0] ----------------------------------

  def test_validate_binary_raises_when_a_resolved_path_vanished
    gone = File.join(@tmp, "ruby-lsp.cmd")
    Rubik::Log.stub(:error, NOOP) do
      error = assert_raises(Rubik::Platform::SpawnError) do
        Rubik::Platform::Spawn.validate_binary!(gone, context: "LSP server")
      end
      assert_includes error.message, "no longer exists"
    end
  end

  def test_validate_binary_reports_directory_path_separately
    Rubik::Log.stub(:error, NOOP) do
      error = assert_raises(Rubik::Platform::SpawnError) do
        Rubik::Platform::Spawn.validate_binary!(@tmp, context: "LSP server")
      end
      assert_includes error.message, "executable path is a directory"
    end
  end

  def test_validate_binary_leaves_bare_path_lookup_names_alone
    assert_equal "ruby", Rubik::Platform::Spawn.validate_binary!("ruby", context: "x")
    assert_nil Rubik::Platform::Spawn.validate_binary!(nil, context: "x")
  end

  # --- (b)/(e) failure summary carries the child's stderr tail ---------------

  def test_failure_summary_labels_spawn_errors_and_appends_the_stderr_tail
    error = Errno::ENOENT.new("No such file or directory - C:/Tools/ruby-lsp.cmd")
    line = Rubik::Platform::Spawn.failure_summary(
      error, ["The system cannot find the path specified.", "  "]
    )

    assert_includes line, "spawn failed: Errno::ENOENT"
    assert_includes line, "The system cannot find the path specified."
    refute_match(/\bhandshake failed\b/, line, "a spawn-level failure must not read as a handshake failure")
  end

  def test_failure_summary_keeps_handshake_label_for_non_spawn_errors
    line = Rubik::Platform::Spawn.failure_summary(ArgumentError.new("protocol boom"), [])

    assert_equal "handshake failed: ArgumentError: protocol boom", line
  end

  def test_failure_summary_treats_spawn_error_as_a_spawn_failure
    line = Rubik::Platform::Spawn.failure_summary(Rubik::Platform::SpawnError.new("bad chdir"))

    assert_includes line, "spawn failed: Rubik::Platform::SpawnError: bad chdir"
  end

  # --- (b) IoDrain bounded tail ---------------------------------------------

  def test_io_drain_keeps_a_bounded_tail_that_survives_stop
    rd, wr = IO.pipe
    drain = Rubik::Platform::IoDrain.start(rd)
    wr.write((1..400).map { |i| "line-#{i}\n" }.join)
    wr.close

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    sleep 0.02 until drain.tail.any? { |l| l.include?("line-400") } ||
                     Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    drain.stop

    tail = drain.tail
    refute_empty tail
    assert tail.size <= Rubik::Platform::IoDrain::TAIL_LIMIT, "tail must stay bounded"
    assert_includes tail.last, "line-400"
    rd.close unless rd.closed?
  end

  def test_io_drain_handles_lines_longer_than_read_limit
    rd, wr = IO.pipe
    drain = Rubik::Platform::IoDrain.start(rd)
    long_line = "#{'x' * 5000}END_MARKER\n"
    wr.write(long_line)
    wr.close

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    sleep 0.02 until drain.tail.any? { |l| l.include?("END_MARKER") } ||
                     Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    drain.stop

    tail = drain.tail
    refute_empty tail
    assert tail.all? { |l| l.bytesize <= 4096 }, "each drained chunk must respect the 4096-byte read limit"
    assert_includes tail.last, "END_MARKER"
    rd.close unless rd.closed?
  end

  # --- (f) MCP StdioSpawner wraps SpawnError into ConnectionError -----------

  def test_mcp_stdio_spawner_wraps_spawn_error_into_connection_error
    missing_dir = File.join(@tmp, "no-such-mcp-dir")
    guard = Object.new
    guard.define_singleton_method(:verify_command_safety!) { |*, **| true }
    spawner = Rubik::MCP::Transport::StdioSpawner.new(
      command: RbConfig.ruby,
      args: ["--version"],
      env: {},
      inherit_env: true,
      root_dir: missing_dir,
      guard: guard
    )

    Rubik::Log.stub(:error, NOOP) do
      error = assert_raises(Rubik::MCP::ConnectionError) { spawner.spawn }
      assert_includes error.message, "working directory does not exist"
    end
  end

  # --- (a)/(e) LSP Transport spawn boundary ---------------------------------

  def test_lsp_transport_spawn_refuses_a_missing_chdir_before_popen3
    transport = Rubik::LSP::Transport.new(root_dir: File.join(@tmp, "missing"), on_message: NOOP)
    called = false
    boom = lambda do |*, **|
      called = true
      raise "popen3 must not be reached"
    end
    Rubik::Log.stub(:error, NOOP) do
      Open3.stub(:popen3, boom) do
        assert_raises(Rubik::Platform::SpawnError) { transport.spawn([RbConfig.ruby, "--version"]) }
      end
    end

    refute called, "Open3.popen3 must be gated behind the chdir check"
  end

  def test_lsp_transport_spawn_refuses_a_vanished_binary
    transport = Rubik::LSP::Transport.new(root_dir: @tmp, on_message: NOOP)
    Rubik::Log.stub(:error, NOOP) do
      assert_raises(Rubik::Platform::SpawnError) do
        transport.spawn([File.join(@tmp, "gone.cmd"), "--stdio"])
      end
    end
  end

  def test_lsp_transport_spawn_wraps_errno_into_spawn_error
    transport = Rubik::LSP::Transport.new(root_dir: @tmp, on_message: NOOP)
    [Errno::ENOENT, Errno::ENOTDIR].each do |errno_class|
      error = Open3.stub(:popen3, ->(*, **) { raise errno_class, "simulated #{errno_class}" }) do
        assert_raises(Rubik::Platform::SpawnError) { transport.spawn([RbConfig.ruby, "--version"]) }
      end
      assert_kind_of errno_class, error.cause
      assert_includes error.message, "LSP spawn failed for"
      assert_includes error.message, errno_class.name
    end
  end

  # --- (e) spawn-level Errno surfaces as itself, not as handshake failed ----

  def test_lsp_client_start_logs_errno_as_a_spawn_failure
    skip "ruby path contains spaces" if RbConfig.ruby.include?(" ")
    client = Rubik::LSP::Client.new("ruby", root_dir: @tmp, server_cmd: RbConfig.ruby.to_s)
    skip "interpreter did not resolve" unless client.available?

    logged = []
    Rubik::Log.stub(:error, ->(area, message) { logged << [area, message] }) do
      Open3.stub(:popen3, ->(*, **) { raise Errno::ENOENT, "simulated spawn failure" }) do
        assert_equal false, client.start
      end
    end

    assert_equal 1, logged.size
    assert_equal :lsp, logged.first[0]
    assert_includes logged.first[1], "spawn failed: Rubik::Platform::SpawnError"
    assert_includes logged.first[1], "Errno::ENOENT"
    assert_includes logged.first[1], "simulated spawn failure"
    refute client.alive?
  end

  def test_lsp_client_start_logs_enotdir_as_a_spawn_failure
    skip "ruby path contains spaces" if RbConfig.ruby.include?(" ")
    client = Rubik::LSP::Client.new("ruby", root_dir: @tmp, server_cmd: RbConfig.ruby.to_s)
    skip "interpreter did not resolve" unless client.available?

    logged = []
    Rubik::Log.stub(:error, ->(area, message) { logged << [area, message] }) do
      Open3.stub(:popen3, ->(*, **) { raise Errno::ENOTDIR, "simulated not-a-directory" }) do
        assert_equal false, client.start
      end
    end

    assert_includes logged.first[1], "spawn failed: Rubik::Platform::SpawnError"
    assert_includes logged.first[1], "Errno::ENOTDIR"
  end

  # --- Issue #1310: remaining spawn sites -----------------------------------

  def test_repair_probe_refuses_missing_chdir_before_spawn
    ctx = Rubik::Runtime::Context.new
    probe = Rubik::LSP::RepairProbe.new(root_dir: File.join(@tmp, "missing-probe-dir"))
    called = false
    boom = lambda do |*, **|
      called = true
      raise "Process.spawn must not be reached"
    end

    Rubik::Log.stub(:error, NOOP) do
      Process.stub(:spawn, boom) do
        error = assert_raises(Rubik::Platform::SpawnError) do
          probe.send(:run_probe_process, [RbConfig.ruby], ["--version"], RbConfig.ruby, ctx)
        end
        assert_includes error.message, "working directory does not exist"
      end
    end

    refute called, "Process.spawn must be gated behind validate_chdir!"
  ensure
    ctx&.dispose
  end

  def test_repair_probe_refuses_vanished_binary_before_spawn
    ctx = Rubik::Runtime::Context.new
    probe = Rubik::LSP::RepairProbe.new(root_dir: @tmp)
    gone = File.join(@tmp, "gone-probe-bin")
    called = false
    boom = lambda do |*, **|
      called = true
      raise "Process.spawn must not be reached"
    end

    Rubik::Log.stub(:error, NOOP) do
      Process.stub(:spawn, boom) do
        error = assert_raises(Rubik::Platform::SpawnError) do
          probe.send(:run_probe_process, [gone], ["--help"], gone, ctx)
        end
        assert_includes error.message, "no longer exists"
      end
    end

    refute called, "Process.spawn must be gated behind validate_binary!"
  ensure
    ctx&.dispose
  end

  def test_popen_capture_preserves_exit_127_for_missing_chdir
    missing_dir = File.join(@tmp, "missing-capture-dir")
    called = false
    boom = lambda do |*, **|
      called = true
      raise "popen3 must not be reached"
    end
    result = nil

    Rubik::Log.stub(:error, NOOP) do
      Open3.stub(:popen3, boom) do
        result = Rubik::Platform.popen_capture(RbConfig.ruby, "--version", chdir: missing_dir)
      end
    end

    refute called, "Open3.popen3 must be gated behind validate_chdir!"
    refute result[:ok]
    assert_equal 127, result[:exit_code]
    assert_includes result[:stderr], "working directory does not exist"
  end

  def test_popen_capture_preserves_exit_127_for_vanished_binary
    gone = File.join(@tmp, "gone-capture-bin")
    called = false
    boom = lambda do |*, **|
      called = true
      raise "popen3 must not be reached"
    end
    result = nil

    Rubik::Log.stub(:error, NOOP) do
      Open3.stub(:popen3, boom) do
        result = Rubik::Platform.popen_capture(gone, "--version", chdir: @tmp)
      end
    end

    refute called, "Open3.popen3 must be gated behind validate_binary!"
    refute result[:ok]
    assert_equal 127, result[:exit_code]
    assert_includes result[:stderr], "no longer exists"
  end

  def test_popen_capture_validates_binary_with_env_hash_prefix
    gone = File.join(@tmp, "gone-env-capture-bin")
    result = nil

    Rubik::Log.stub(:error, NOOP) do
      result = Rubik::Platform.popen_capture({ "FOO" => "1" }, gone, "--version", chdir: @tmp)
    end

    refute result[:ok]
    assert_equal 127, result[:exit_code]
    assert_includes result[:stderr], "no longer exists"
  end

  def test_popen_capture_does_not_reject_shell_string_command
    result = Rubik::Platform.popen_capture("#{RbConfig.ruby} -e 'puts 42'", chdir: @tmp)
    assert result[:ok], "single shell-string commands must bypass validate_binary!: #{result[:stderr]}"
    assert_equal "42", result[:stdout].strip
  end

  def test_popen_capture_preserves_trailing_options_hash
    opts = { close_others: true }
    captured = nil
    fake_popen3 = lambda do |*spawn_args, **_spawn_opts|
      captured = spawn_args
      raise Errno::ENOENT, "stubbed stop"
    end

    Open3.stub(:popen3, fake_popen3) do
      Rubik::Platform.popen_capture(RbConfig.ruby, "--version", opts, chdir: @tmp)
    end

    assert_kind_of Hash, captured.last, "trailing options Hash must not be stringified by prepare_argv"
    assert_equal opts, captured.last
    assert_equal "--version", captured[-2]
  end

  def test_popen_capture_validates_exe_argv0_tuple_and_preserves_argv0
    gone = File.join(@tmp, "gone-tuple-bin")
    called = false
    boom = lambda do |*, **|
      called = true
      raise "popen3 must not be reached"
    end
    result = nil

    Rubik::Log.stub(:error, NOOP) do
      Open3.stub(:popen3, boom) do
        result = Rubik::Platform.popen_capture([gone, "custom-argv0"], "--version", chdir: @tmp)
      end
    end

    refute called, "Open3.popen3 must be gated behind validate_binary! for [exe, argv0] tuples"
    refute result[:ok]
    assert_equal 127, result[:exit_code]
    assert_includes result[:stderr], "no longer exists"

    prepared = Rubik::Platform.send(:prepare_capture_args, [[RbConfig.ruby, "custom-argv0"], "--version", { close_others: true }])
    assert_equal [Rubik::Platform::Spawn.normalize_binary(RbConfig.ruby), "custom-argv0"], prepared[0]
    assert_equal "--version", prepared[1]
    assert_equal({ close_others: true }, prepared[2])
  end
end
