# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/repl/prompt_grace"

class TestPromptGrace < Minitest::Test
  class Console
    attr_accessor :console_mode, :queued

    def initialize
      @console_mode = :cooked
    end

    def raw!
      @console_mode = :raw
    end

    def nread = @queued.to_s.bytesize
    def iflush = (@queued = "")
  end

  def setup
    @input = Console.new
    @output = StringIO.new
    @ctx = Rubik::Runtime::Context.new
    @now = 0.0
    @reads = []
  end

  def gate(events = [])
    reader = lambda do |timeout|
      @reads << timeout
      delay, byte = events.shift || [timeout, nil]
      @now += delay
      byte
    end
    Rubik::REPL::PromptGrace.new(input: @input, output: @output, context: @ctx,
                                 clock: -> { @now }, reader: reader)
  end

  def test_deadlines_use_monotonic_clock_and_custom_duration
    [1000, 2000].each do |duration|
      @now = 0.0
      assert_equal :execute, gate.wait(duration)
      assert_equal duration / 1000.0, @now
      assert_clean
    end
  end

  def test_zero_has_no_terminal_effects_or_reads
    assert_equal :execute, gate.wait(0)
    assert_empty @reads
    assert_empty @output.string
    assert_clean
  end

  def test_escape_cancels_and_cleans_up
    assert_equal :edit, gate([[0.1, "\e"]]).wait(1000)
    assert_operator @now, :<, 1.0
    assert_clean
  end

  def test_arrows_and_enter_are_rejected_with_feedback_and_do_not_cancel
    events = [[0.1, "\e"], [0, "["], [0, "A"], [0.1, "\r"], [0.1, "x"]]
    assert_equal :execute, gate(events).wait(1000)
    assert_equal 1.0, @now
    assert_equal 3, @output.string.count("\a")
    assert_includes @output.string, "Key ignored"
    assert_clean
  end

  def test_ctrl_c_and_eof_cancel_without_execution
    ["\x03", :eof].each do |byte|
      assert_equal :cancel, gate([[0.1, byte]]).wait(1000)
      assert_clean
    end
  end

  def test_ctrl_c_inside_an_escape_sequence_still_cancels
    assert_equal :cancel, gate([[0.1, "\e"], [0, "["], [0, "\x03"]]).wait(1000)
    assert_clean
  end

  def test_a_spurious_reader_wakeup_cannot_execute_early
    assert_equal :execute, gate([[0.1, nil]]).wait(1000)
    assert_equal 1.0, @now
  end

  def test_queued_deadline_input_cannot_submit_the_next_prompt
    @input.queued = "accidental\r"
    assert_equal :execute, gate.wait(1000)
    assert_empty @input.queued
    assert_includes @output.string, "Keys received while waiting were ignored."
    assert_clean
  end

  def test_escape_received_at_deadline_has_only_one_outcome
    assert_equal :edit, gate([[1.0, "\e"]]).wait(1000)
    assert_clean
    @now = 0
    assert_equal :execute, gate.wait(1000)
    assert_clean
  end

  def test_reader_errors_restore_terminal_and_context
    broken = Rubik::REPL::PromptGrace.new(input: @input, output: @output, context: @ctx,
                                          reader: ->(_) { raise IOError, "broken" })
    assert_equal :execute, broken.wait(1000)
    assert_clean
  end

  # Windows-only leak path: a stale console handle raises Errno::EBADF from the
  # mode snapshot or raw! entry. The submitted line must still execute.
  def test_stale_console_handle_on_mode_read_still_executes
    stale = StaleConsole.new(fail_on: :console_mode)
    assert_equal :execute, stale_gate(stale).wait(1000)
    assert_equal 0, @ctx.disposable_count
  end

  def test_stale_console_handle_on_raw_bang_still_executes_and_restores_mode
    stale = StaleConsole.new(fail_on: :raw!)
    assert_equal :execute, stale_gate(stale).wait(1000)
    assert_equal :cooked, stale.console_mode
    assert_equal 0, @ctx.disposable_count
  end

  def test_stale_console_handle_during_dispose_is_swallowed
    stale = StaleConsole.new(fail_on: :restore)
    assert_equal :execute, stale_gate(stale).wait(1000)
    assert_equal 0, @ctx.disposable_count
  end

  def test_dispose_exception_is_logged_once_and_swallowed
    Rubik::Log.reset_warn_once!
    failing_scope = @ctx.extend
    failing_scope.define_singleton_method(:dispose) { raise Errno::EBADF, "Bad file descriptor" }
    warned = []
    @ctx.stub(:extend, failing_scope) do
      Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
        assert_equal :execute, gate.wait(1000)
      end
    end

    assert_equal 1, warned.size
    assert_includes warned.first.last, "Errno::EBADF"
  ensure
    Rubik::Log.reset_warn_once!
  end

  # The grace window must expire on its own: a frozen clock plus a nil reader
  # would spin forever, so the clock advances past the deadline.
  def stale_gate(stale)
    Rubik::REPL::PromptGrace.new(input: stale, output: @output, context: @ctx,
                                 clock: -> { @now += 1.0 }, reader: ->(_) {})
  end

  # Console double whose handle is stale on one specific call.
  class StaleConsole
    def initialize(fail_on:)
      @fail_on = fail_on
      @console_mode = :cooked
    end

    def console_mode
      raise Errno::EBADF, "Bad file descriptor" if @fail_on == :console_mode

      @console_mode
    end

    def console_mode=(mode)
      raise Errno::EBADF, "Bad file descriptor" if @fail_on == :restore

      @console_mode = mode
    end

    def raw!
      raise Errno::EBADF, "Bad file descriptor" if @fail_on == :raw!

      @console_mode = :raw
    end

    def nread = 0
    def iflush = nil
  end

  def test_interrupt_restores_terminal
    interrupted = Rubik::REPL::PromptGrace.new(input: @input, output: @output, context: @ctx,
                                               reader: ->(_) { raise Interrupt })
    assert_equal :cancel, interrupted.wait(1000)
    assert_clean
  end

  def test_repeated_cancellation_does_not_accumulate_resources
    20.times do
      assert_equal :edit, gate([[0, "\e"]]).wait(1000)
      assert_clean
    end
  end

  def test_windows_console_reads_byte_even_when_wait_readable_returns_nil
    console = FakeIo.new(tty: true, wait_results: [nil], read_results: [:wait_readable, "\e"])
    grace = Rubik::REPL::PromptGrace.new(input: console, output: @output, context: @ctx,
                                         clock: -> { @now })
    console.on_wait = ->(slice) { @now += slice }

    Rubik::Platform.stub(:windows?, true) do
      assert_equal :edit, grace.wait(1000)
    end
    assert_operator console.wait_calls.first, :<=, Rubik::REPL::PromptGrace::WINDOWS_POLL_SLICE
    assert_operator @now, :<, 1.0
    assert_clean_for(console)
  end

  def test_windows_console_handles_wait_readable_symbol_and_exception_until_deadline
    console = FakeIo.new(tty: true, wait_results: [nil, nil],
                         read_results: [:wait_readable, :wait_readable, IO::EAGAINWaitReadable])
    grace = Rubik::REPL::PromptGrace.new(input: console, output: @output, context: @ctx,
                                         clock: -> { @now })
    console.on_wait = ->(slice) { @now += slice }

    Rubik::Platform.stub(:windows?, true) do
      assert_equal :execute, grace.wait(40)
    end
    assert_operator @now, :>=, 0.04
    assert_operator console.wait_calls.size, :>=, 2
    assert_clean_for(console)
  end

  def test_windows_console_treats_nil_and_eof_error_as_cancel
    [nil, EOFError].each do |eof_result|
      @now = 0.0
      console = FakeIo.new(tty: true, wait_results: [nil], read_results: [eof_result])
      grace = Rubik::REPL::PromptGrace.new(input: console, output: @output, context: @ctx,
                                           clock: -> { @now })

      Rubik::Platform.stub(:windows?, true) do
        assert_equal :cancel, grace.wait(1000)
      end
      assert_clean_for(console)
    end
  end

  def test_non_windows_and_non_tty_keep_wait_readable_contract
    [true, false].each do |tty|
      @now = 0.0
      console = FakeIo.new(tty: tty, wait_results: [nil], read_results: ["\e"])
      grace = Rubik::REPL::PromptGrace.new(input: console, output: @output, context: @ctx,
                                           clock: -> { @now })
      console.on_wait = ->(slice) { @now += slice }

      Rubik::Platform.stub(:windows?, !tty) do
        assert_equal :execute, grace.wait(250)
      end
      assert_equal [0.25], console.wait_calls
      assert_empty console.read_calls
      assert_clean_for(console)
    end
  end

  def assert_clean_for(console)
    assert_equal :cooked, console.console_mode
    assert_equal 0, @ctx.disposable_count
  end

  def assert_clean
    assert_clean_for(@input)
  end

  # Minimal IO double for testing PromptGrace#read_byte directly.
  class FakeIo
    attr_accessor :console_mode, :on_wait
    attr_reader :wait_calls, :read_calls

    def initialize(tty:, wait_results:, read_results:)
      @console_mode = :cooked
      @tty = tty
      @wait_results = wait_results.dup
      @read_results = read_results.dup
      @wait_calls = []
      @read_calls = []
    end

    def tty? = @tty
    def raw! = (@console_mode = :raw)
    def nread = 0
    def iflush = nil

    def wait_readable(timeout)
      @wait_calls << timeout
      @on_wait&.call(timeout)
      @wait_results.shift
    end

    def read_nonblock(size, exception: true)
      @read_calls << [size, exception]
      return :wait_readable if @read_results.empty?

      result = @read_results.shift
      raise result if result.is_a?(Class) && result <= Exception

      result
    end
  end
end
