# frozen_string_literal: true

require "test_helper"
require "rubik/coeffects"
require "rubik/repl/confirmations"
require "rubik/runtime/context"
require "rubik/llm/tool_call_id"

class TestUiApprovalCoeffect < Minitest::Test
  class DummyShell
    include Rubik::REPL::Confirmations

    attr_reader :runtime_manager

    def initialize(context)
      @runtime_manager = Struct.new(:context).new(context)
      @output = StringIO.new
      @input = StringIO.new
    end
  end

  def test_delegates_to_ui_approval_coeffect_with_string_return
    ctx = Rubik::Runtime::Context.new
    captured = nil
    ctx.provide(Rubik::Coeffects::UI_APPROVAL, lambda { |prompt, default:|
      captured = [prompt, default]
      " YES "
    })
    shell = DummyShell.new(ctx)

    assert_equal "yes", shell.ask_yes_no("Proceed?", default: "n")
    assert_equal ["Proceed?", "n"], captured
  end

  def test_delegates_to_ui_approval_coeffect_with_boolean_return
    ctx = Rubik::Runtime::Context.new
    ctx.provide(Rubik::Coeffects::UI_APPROVAL, ->(_prompt, _default = nil) { true })
    shell = DummyShell.new(ctx)
    assert_equal "y", shell.ask_yes_no("Allow?", default: "n")

    ctx.provide(Rubik::Coeffects::UI_APPROVAL, ->(_prompt, _default = nil) { false })
    assert_equal "n", shell.ask_yes_no("Allow?", default: "y")
  end

  def test_falls_back_to_default_when_coeffect_returns_nil
    ctx = Rubik::Runtime::Context.new
    ctx.provide(Rubik::Coeffects::UI_APPROVAL, ->(_prompt, _default = nil) {})
    shell = DummyShell.new(ctx)
    assert_equal "n", shell.ask_yes_no("Allow?", default: "n")
  end

  def test_falls_back_to_default_when_coeffect_absent_and_non_interactive
    ctx = Rubik::Runtime::Context.new
    shell = DummyShell.new(ctx)
    assert_equal "y", shell.ask_yes_no("Allow?", default: "y")
  end
end
