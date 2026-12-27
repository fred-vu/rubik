# frozen_string_literal: true

require "test_helper"
require "rubik/orchestrator/loop"
require "rubik/orchestrator/task_cancellation"
require "rubik/orchestrator/cancelled_error"

class TestLoopCancellation < Minitest::Test
  def setup
    @events = []
    @disposed = false
    @tool_registry = Struct.new(:schemas) do
      def get(_name) = nil
    end.new([])
    @provider = Object.new
    def @provider.complete(_history, _opts)
      Struct.new(:text, :tool_calls, :usage).new("done", [], { input: 1, output: 1 })
    end
  end

  def test_run_raises_cancelled_error_and_emits_event_when_token_pre_cancelled
    token = Rubik::Orchestrator::TaskCancellation.new
    token.cancel!("host cancelled")
    loop_obj = Rubik::Orchestrator::Loop.new(
      provider: @provider,
      tool_registry: @tool_registry,
      on_step: ->(evt) { @events << evt }
    )

    err = assert_raises(Rubik::Orchestrator::CancelledError) do
      loop_obj.run("do something", cancellation_token: token)
    end

    assert_equal "host cancelled", err.reason
    cancelled_evt = @events.find { |e| e[:type] == :turn_cancelled }
    refute_nil cancelled_evt
    assert_equal "host cancelled", cancelled_evt[:reason]
  end

  def test_run_raises_cancelled_error_when_cancel_check_returns_true
    calls = 0
    check = lambda do
      calls += 1
      calls >= 1
    end
    loop_obj = Rubik::Orchestrator::Loop.new(
      provider: @provider,
      tool_registry: @tool_registry,
      on_step: ->(evt) { @events << evt }
    )

    assert_raises(Rubik::Orchestrator::CancelledError) do
      loop_obj.run("do something", cancel_check: check)
    end

    assert(@events.any? { |e| e[:type] == :turn_cancelled })
  end

  def test_run_disposes_caller_provided_child_context_on_cancellation
    ctx = Rubik::Runtime::Context.new
    child_parent = ctx
    token = Rubik::Orchestrator::TaskCancellation.new
    token.cancel!("stop")

    loop_obj = Rubik::Orchestrator::Loop.new(provider: @provider, tool_registry: @tool_registry)
    assert_raises(Rubik::Orchestrator::CancelledError) do
      loop_obj.run("do something", cancellation_token: token, context: child_parent)
    end

    assert_empty child_parent.instance_variable_get(:@children)
  end
end
