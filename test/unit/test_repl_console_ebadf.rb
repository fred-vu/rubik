# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/repl/console_io_errors"
require "rubik/repl/terminal_guard"
require "rubik/repl/input_loop"
require "rubik/repl/confirmations"
require "rubik/repl/paste_support"
require "rubik/repl/command_parser"

# Regression guard for the Windows-only `[REPL Error] Errno::EBADF` leak: a
# stale console read must recover or report a bounded failure,
# while a genuine bug still surfaces through the generic rescue and the log.
class TestReplConsoleEbadf < Minitest::Test
  # Console double whose writes raise. Used both as a REPL output and as the
  # TerminalGuard output (the guard only needs print/puts/flush).
  class BrokenOutput
    attr_reader :writes

    def initialize(error: Errno::EBADF.new("Bad file descriptor"))
      @error = error
      @writes = []
    end

    def print(*args)
      @writes << [:print, args]
      raise @error
    end

    def puts(*args)
      @writes << [:puts, args]
      raise @error
    end

    def flush
      @writes << [:flush]
      raise @error
    end
  end

  # Minimal Reline stand-in: no screen to redisplay, so the guard exercises
  # only its own write path (the EBADF leak site).
  module SilentReline
    def self.redisplay = nil
    def self.line_editor = nil
  end

  # Mirrors test/unit/test_prompt_grace_dispatch.rb: an InputLoop host with
  # @output plus a @reline module exposing HISTORY.
  class Target
    include Rubik::REPL::InputLoop
    include Rubik::REPL::PasteSupport

    attr_reader :output

    def initialize(output)
      @output = output
      @interactive_prompt_loop = false
      @reline = Module.new
      @reline.const_set(:HISTORY, [])
    end

    def prepare_prompt_line(_heredoc_active) = ["rubik> ", false]
    def paste_clock = 1.0
    def paste_burst_eligible? = false
    def print_banner = nil
    def stop(**)
      @running = false
    end

    def on_read(&reader)
      @reline.define_singleton_method(:readline, &reader)
    end
  end

  def setup
    # The rate limiter is process-global: reset it so each test observes the
    # first occurrence of its own key.
    Rubik::Log.reset_warn_once!
  end

  def teardown
    Rubik::Log.reset_warn_once!
  end

  def test_transient_classification_covers_console_handles_only
    [Errno::EBADF, Errno::EPIPE, Errno::EINVAL, IOError].each do |klass|
      assert Rubik::REPL::ConsoleIoErrors.transient?(klass.new("boom")), "#{klass} must be transient"
    end
    refute Rubik::REPL::ConsoleIoErrors.transient?(EOFError.new("end of file"))
    refute Rubik::REPL::ConsoleIoErrors.transient?(RuntimeError.new("real bug"))
    refute Rubik::REPL::ConsoleIoErrors.transient?(NoMethodError.new("typo"))
  end

  def test_log_once_is_rate_limited_and_returns_nil
    error = Errno::EBADF.new("Bad file descriptor")
    emitted = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { emitted << [subsystem, message] }) do
      3.times { assert_nil Rubik::REPL::ConsoleIoErrors.log_once(:ebadf_test_key, error) }
    end

    assert_equal 1, emitted.size, "a console fault must be logged once, not once per prompt"
    assert_equal :repl, emitted.first.first
    assert_includes emitted.first.last, "Errno::EBADF"
    assert_includes emitted.first.last, "Bad file descriptor"
  end

  def test_describe_includes_header_and_bounded_backtrace
    error = RuntimeError.new("kaboom")
    error.set_backtrace((1..20).map { |i| "frame#{i}.rb:#{i}" })
    text = Rubik::REPL::ConsoleIoErrors.describe(error, frames: 3)
    lines = text.split("\n")

    assert_equal "RuntimeError: kaboom", lines.first
    assert_equal 4, lines.size
    assert_includes text, "frame3.rb:3"
    refute_includes text, "frame4.rb:4"
  end

  def test_describe_omits_trailing_colon_when_message_is_empty
    error = RuntimeError.new("")
    assert_equal "RuntimeError", Rubik::REPL::ConsoleIoErrors.describe(error, frames: 3)
  end

  def test_notice_write_swallows_transient_console_failure
    result = Rubik::REPL::ConsoleIoErrors.notice_write(:ebadf_notice) { raise Errno::EBADF, "Bad file descriptor" }

    assert_nil result
  end

  def test_notice_write_propagates_real_bugs
    assert_raises(RuntimeError) do
      Rubik::REPL::ConsoleIoErrors.notice_write(:ebadf_notice_bug) { raise "real bug" }
    end
  end

  def test_terminal_guard_notice_write_survives_stale_console
    output = BrokenOutput.new
    guard = Rubik::REPL::TerminalGuard.new(output: output, reline: SilentReline)

    assert guard.print_safe_notice("notice one", force: true)
    assert guard.print_safe_notice("notice two", force: true)
    refute_nil output.writes.find { |kind, _| kind == :puts },
               "the guard really attempted a write on the stale console"
  end

  def test_terminal_guard_notice_write_propagates_non_console_errors
    output = BrokenOutput.new(error: RuntimeError.new("real bug"))
    guard = Rubik::REPL::TerminalGuard.new(output: output, reline: SilentReline)

    assert_raises(RuntimeError) { guard.print_safe_notice("hello", force: true) }
  end

  def test_readline_recovers_on_the_second_retry
    target = Target.new(StringIO.new)
    resets = 0
    target.on_read do |*_args|
      raise Errno::EBADF if resets < 2

      "recovered"
    end
    Rubik::REPL::ConsoleIoErrors.stub(:record_read_failure, nil) do
      Rubik::UI::InterruptHandler.stub(:restore_console_after_interrupt, -> { resets += 1 }) do
        assert_equal "recovered", target.safe_readline("rubik> ")
      end
    end
    assert_equal 2, resets
    assert_empty target.output.string
  end

  def test_exhausted_read_reports_failure_and_persists_redacted_attempts
    target = Target.new(StringIO.new)
    target.on_read do |*_args|
      error = Errno::EBADF.new("password=private-value")
      error.set_backtrace(["frame-one", "frame-two", "frame-three", "frame-four", "frame-five", "frame-six"])
      raise error
    end
    warnings = []
    home = Dir.mktmpdir("rubik_console")
    path = File.join(home, ".rubik", "crash.log")
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, "x" * Rubik::REPL::ConsoleIoErrors::CRASH_LOG_LIMIT)
    Rubik::Platform.stub(:home_dir, home) do
      Rubik::Log.stub(:warn, ->(_subsystem, message) { warnings << message }) do
        Rubik::UI::InterruptHandler.stub(:restore_console_after_interrupt, nil) do
          assert_equal :console_failed, target.run_interactive
        end
      end
    end

    assert_equal 1, target.output.string.lines.size
    assert_includes target.output.string, "Errno::EBADF"
    assert_includes target.output.string, "~/.rubik/crash.log"
    assert_equal 3, warnings.size
    assert_equal Rubik::REPL::ConsoleIoErrors::CRASH_LOG_LIMIT, File.size("#{path}.1")
    persisted = File.read(path)
    assert_equal 3, persisted.scan("Errno::EBADF").size
    [persisted, *warnings].each do |diagnostic|
      assert_includes diagnostic, "frame-five"
      refute_includes diagnostic, "frame-six"
      refute_includes diagnostic, "private-value"
    end
  ensure
    remove_temp_dir(home)
  end

  def test_real_eof_stops_silently_without_retry
    [nil, "\x04", "\x1a"].each do |eof|
      target = Target.new(StringIO.new)
      target.on_read { |*_args| eof }
      assert_equal true, target.run_interactive
      assert_empty target.output.string
    end
  end

  def test_console_failure_never_submits_a_partial_paste
    target = Target.new(StringIO.new)
    target.define_singleton_method(:execute_input) { |_text| flunk "partial paste was submitted" }
    target.define_singleton_method(:safe_readline) { |*_args, **_kwargs| :console_failed }
    assert_equal true, target.collect_paste_burst("partial")[:console_failed]
    target.request_paste!
    assert_equal true, target.read_and_process_line([], nil)[:console_failed]
  end

  def test_prompt_loop_stops_and_logs_once_on_console_ebadf_outside_safe_readline
    target = Target.new(BrokenOutput.new)
    target.define_singleton_method(:prepare_prompt_line) { |_h| raise Errno::EBADF, "Bad file descriptor" }
    warned = []
    errors = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      Rubik::Log.stub(:error, ->(subsystem, message) { errors << [subsystem, message] }) do
        2.times do
          result = target.read_and_process_line([], nil, last_line_at: 1.0)
          assert_equal true, result[:stop]
          assert_equal [], result[:buffer]
          assert_nil result[:delimiter]
        end
      end
    end

    assert_equal 1, warned.size, "a console fault must be logged once, not once per prompt"
    assert_empty errors, "a transient console failure must never be reported as a REPL error"
  end

  def test_turn_execution_ioerror_is_not_swallowed_as_console_error
    logged = []
    result = Rubik::Log.stub(:error, ->(subsystem, message) { logged << [subsystem, message] }) do
      target = Target.new(BrokenOutput.new)
      target.define_singleton_method(:safe_readline) { |*_args, **_kwargs| "hello" }
      target.define_singleton_method(:execute_input) { |_text| raise IOError, "socket closed" }
      target.read_and_process_line([], nil, last_line_at: 1.0)
    end

    assert_equal false, result[:stop]
    assert_equal 1, logged.size
    assert_equal :repl, logged.first.first
    assert_includes logged.first.last, "IOError: socket closed"
  end

  # Minimal Confirmations host with interactive_input? enabled.
  class ConfirmationTarget
    include Rubik::REPL::Confirmations

    def initialize(output:, reline:)
      @output = output
      @reline = reline
      @ui_theme = nil
      @terminal_guard = nil
      @runtime_manager = nil
    end

    def interactive_input? = true
  end

  # Minimal PasteSupport host WITHOUT safe_readline so the fallback path runs.
  class PasteTarget
    include Rubik::REPL::PasteSupport

    def initialize(output:, reline:)
      @output = output
      @reline = reline
      @terminal_guard = nil
    end
  end

  def test_confirmation_readline_returns_default_on_transient_error
    reline = Object.new
    reline.define_singleton_method(:readline) { |*_args| raise Errno::EBADF, "Bad file descriptor" }
    target = ConfirmationTarget.new(output: BrokenOutput.new, reline: reline)

    warned = []
    answer = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      [target.ask_yes_no("Continue?", default: "y"), target.ask_yes_no("Continue?", default: "n")]
    end

    assert_equal ["y", "n"], answer
    assert_equal 1, warned.size, "stale confirmation readline must log once"
    assert_equal :repl, warned.first.first
    assert_includes warned.first.last, "Errno::EBADF"
  end

  def test_confirmation_readline_propagates_non_transient_error
    reline = Object.new
    reline.define_singleton_method(:readline) { |*_args| raise "real bug" }
    target = ConfirmationTarget.new(output: BrokenOutput.new, reline: reline)

    assert_raises(RuntimeError) { target.ask_yes_no("Continue?", default: "n") }
  end

  def test_confirmation_interrupt_echo_survives_stale_console
    reline = Object.new
    reline.define_singleton_method(:readline) { |*_args| raise Interrupt }
    output = BrokenOutput.new(error: Errno::EPIPE.new("Broken pipe"))
    target = ConfirmationTarget.new(output: output, reline: reline)

    warned = []
    answer = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      target.ask_yes_no("Continue?", default: "n")
    end

    assert_equal "n", answer
    assert_equal 1, warned.size
    assert_includes warned.first.last, "Errno::EPIPE"
    refute_nil(output.writes.find { |kind, _| kind == :puts })
  end

  def test_paste_banner_and_fallback_readline_survive_transient_console_errors
    output = BrokenOutput.new(error: Errno::EBADF.new("Bad file descriptor"))
    lines = ["first line"]
    reline = Object.new
    reline.define_singleton_method(:readline) do |*_args|
      line = lines.shift
      raise Errno::EBADF, "Bad file descriptor" if line.nil?

      line
    end
    target = PasteTarget.new(output: output, reline: reline)

    warned = []
    text = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      target.read_paste_block
    end

    assert_equal "first line", text
    assert_equal 2, warned.size, "banner and fallback readline each log once under their own keys"
    refute_nil(output.writes.find { |kind, _| kind == :puts })
  end

  def test_paste_fallback_readline_propagates_non_transient_error
    output = StringIO.new
    reline = Object.new
    reline.define_singleton_method(:readline) { |*_args| raise "real bug" }
    target = PasteTarget.new(output: output, reline: reline)

    assert_raises(RuntimeError) { target.read_paste_block }
  end

  def test_handle_eof_multiline_cancel_notice_survives_stale_console
    output = BrokenOutput.new(error: Errno::EBADF.new("Bad file descriptor"))
    target = Target.new(output)

    warned = []
    result = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      target.handle_eof(["draft"], "EOF")
    end

    assert_equal({ stop: false, buffer: [], delimiter: nil }, result)
    assert_equal 1, warned.size
    assert_includes warned.first.last, "Errno::EBADF"
    refute_nil(output.writes.find { |kind, _| kind == :puts })
  end

  def test_submit_mixed_bang_block_refusal_survives_stale_console
    output = BrokenOutput.new(error: Errno::EPIPE.new("Broken pipe"))
    target = Target.new(output)
    target.define_singleton_method(:execute_input) { |_text| flunk "mixed bang block must not execute" }

    warned = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      target.submit_interactive_prompt("!status\njust prose")
    end

    assert_equal 1, warned.size
    assert_includes warned.first.last, "Errno::EPIPE"
    refute_nil(output.writes.find { |kind, _| kind == :puts })
  end

  def test_prompt_loop_logs_real_bugs_once_with_class_and_message
    logged = []
    result = Rubik::Log.stub(:error, ->(subsystem, message) { logged << [subsystem, message] }) do
      target = Target.new(BrokenOutput.new)
      target.define_singleton_method(:safe_readline) { |*_args, **_kwargs| raise "real bug" }
      target.read_and_process_line([], nil, last_line_at: 1.0)
    end

    assert_equal false, result[:stop]
    assert_equal 1, logged.size
    assert_equal :repl, logged.first.first
    assert_includes logged.first.last, "prompt loop error:"
    assert_includes logged.first.last, "RuntimeError: real bug"
  end
end
