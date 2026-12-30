# frozen_string_literal: true

require_relative "../test_helper"

# Pruner::Service.bind (vakanüvis service emsali): knob kapalıysa (explicit
# opt-out) nil, SHELL/SUPERVISOR coeffect'leri yoksa dürüst nil + warn;
# varsayılan (ON, 2026-10-10) child ctx + worker + aboneliklerle kurulur,
# PRUNER coeffect'i köke sağlanır, dispose cascade'i worker'ı kapatır.
class TestPrunerService < Minitest::Test
  def setup
    @old_force = ENV.fetch("RUBIK_PRUNER_FORCE", nil)
    @old_test = ENV.fetch("RUBIK_TEST", nil)
    ENV["RUBIK_TEST"] = "1"
    ENV["RUBIK_PRUNER_FORCE"] = "1"
  end

  def teardown
    ENV["RUBIK_PRUNER_FORCE"] = @old_force
    ENV["RUBIK_TEST"] = @old_test
  end

  class SpyBus
    attr_reader :subscriptions

    def initialize
      @subscriptions = []
    end

    def subscribe(name, **_kwargs)
      @subscriptions << name
    end
  end

  ShellStub = Struct.new(:conversation_history)

  def enabled_cfg
    { "subagents" => { "pruner" => { "enabled" => true } } }
  end

  def wired_ctx(shell: ShellStub.new([]))
    ctx = Rubik::Runtime::Context.new
    ctx.provide(Rubik::Coeffects::SHELL, shell)
    ctx.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR, Object.new)
    ctx
  end

  def test_bind_is_nil_when_the_knob_is_off
    refute Rubik::REPL::Pruner::Service.bind(
      wired_ctx, config: { "subagents" => { "pruner" => { "enabled" => false } } }, event_bus: SpyBus.new
    ), "explicit opt-out → no harness, no coeffect (kill-switch preserved)"
  end

  def test_bind_boots_by_default_without_explicit_config
    ctx = wired_ctx
    bus = SpyBus.new
    harness = Rubik::REPL::Pruner::Service.bind(ctx, config: nil, event_bus: bus)
    assert harness.is_a?(Rubik::REPL::Pruner::Harness), "DEFAULT ON (2026-10-10): no config → the harness boots"
    assert_equal harness, ctx.get(Rubik::Coeffects::PRUNER)
    ctx.dispose
    assert_predicate harness, :stopped?
  end

  def test_bind_is_nil_under_test_armor_without_force
    ENV["RUBIK_PRUNER_FORCE"] = nil
    refute Rubik::REPL::Pruner::Service.bind(wired_ctx, config: enabled_cfg, event_bus: SpyBus.new),
           "RUBIK_TEST=1 armor keeps the suite pruner-free"
  end

  def test_bind_without_shell_or_supervisor_returns_nil
    ctx = Rubik::Runtime::Context.new
    ctx.provide(Rubik::Coeffects::SUBAGENT_SUPERVISOR, Object.new)
    assert_nil Rubik::REPL::Pruner::Service.bind(ctx, config: enabled_cfg, event_bus: SpyBus.new),
               "no SHELL coeffect → honest nil (boot-order gap)"

    ctx2 = Rubik::Runtime::Context.new
    ctx2.provide(Rubik::Coeffects::SHELL, ShellStub.new([]))
    assert_nil Rubik::REPL::Pruner::Service.bind(ctx2, config: enabled_cfg, event_bus: SpyBus.new),
               "no SUBAGENT_SUPERVISOR coeffect → honest nil (no spawn path)"
  end

  def test_bind_provides_the_coeffect_subscribes_and_disposes_cleanly
    ctx = wired_ctx
    bus = SpyBus.new
    harness = Rubik::REPL::Pruner::Service.bind(ctx, config: enabled_cfg, event_bus: bus)
    assert harness.is_a?(Rubik::REPL::Pruner::Harness)
    assert_equal harness, ctx.get(Rubik::Coeffects::PRUNER), "the tool/!prune plane resolves this coeffect"
    assert_includes bus.subscriptions, :turn_finished, "auto gate subscribes to turn boundaries"
    assert_includes bus.subscriptions, :subagent_completed, "harvest subscribes to completions"
    ctx.dispose
    assert_predicate harness, :stopped?, "ctx dispose cascade must shut the worker down"
  end

  def test_service_and_gate_honor_pruner_env_overrides_and_preserve_force_guard
    env_keys = [
      "RUBIK_SUBAGENTS_PRUNER_ENABLED",
      "RUBIK_SUBAGENTS_PRUNER_TRIGGER_RATIO",
      "RUBIK_SUBAGENTS_PRUNER_TARGET_RATIO",
      "RUBIK_SUBAGENTS_PRUNER_MAX_STEPS",
      "RUBIK_SUBAGENTS_PRUNER_MIN_TURNS_BETWEEN",
      "RUBIK_SUBAGENTS_PRUNER_MODEL"
    ]
    snapshot = snapshot_env(*env_keys)
    temp_root = Dir.mktmpdir("rubik-pruner-svc-root-")
    temp_home = Dir.mktmpdir("rubik-pruner-svc-home-")

    ENV["RUBIK_SUBAGENTS_PRUNER_ENABLED"] = "true"
    ENV["RUBIK_SUBAGENTS_PRUNER_TRIGGER_RATIO"] = "0.75"
    ENV["RUBIK_SUBAGENTS_PRUNER_TARGET_RATIO"] = "0.4"
    ENV["RUBIK_SUBAGENTS_PRUNER_MAX_STEPS"] = "24"
    ENV["RUBIK_SUBAGENTS_PRUNER_MIN_TURNS_BETWEEN"] = "3"
    ENV["RUBIK_SUBAGENTS_PRUNER_MODEL"] = "fast-pruner"

    cfg = Rubik::Config.new(root_dir: temp_root, home_dir: temp_home)
    ctx = wired_ctx
    harness = Rubik::REPL::Pruner::Service.bind(ctx, config: cfg, event_bus: SpyBus.new)
    assert_instance_of Rubik::REPL::Pruner::Harness, harness
    gate = harness.gate
    assert_equal 24, gate.max_steps
    assert_equal "fast-pruner", gate.model
    assert_equal 3, gate.status_bits[:turns_since_prune]
    assert_in_delta 0.75, gate.instance_variable_get(:@trigger_ratio)
    assert_in_delta 0.4, gate.instance_variable_get(:@target_ratio)
    ctx.dispose

    # Blank RUBIK_SUBAGENTS_PRUNER_MODEL normalizes to nil (inherits root model).
    ENV["RUBIK_SUBAGENTS_PRUNER_MODEL"] = "   "
    blank_cfg = Rubik::Config.new(root_dir: temp_root, home_dir: temp_home)
    blank_gate = Rubik::REPL::Pruner::Gate.new(shell: ShellStub.new([]), config: blank_cfg, ceiling_resolver: -> { 1000 })
    assert_nil blank_gate.model

    # RUBIK_SUBAGENTS_PRUNER_ENABLED=false disables bind even with RUBIK_PRUNER_FORCE=1.
    ENV["RUBIK_SUBAGENTS_PRUNER_ENABLED"] = "false"
    disabled_cfg = Rubik::Config.new(root_dir: temp_root, home_dir: temp_home)
    assert_nil Rubik::REPL::Pruner::Service.bind(wired_ctx, config: disabled_cfg, event_bus: SpyBus.new)

    # Without RUBIK_PRUNER_FORCE=1 under RUBIK_TEST=1, RUBIK_SUBAGENTS_PRUNER_ENABLED=true does not bypass armor.
    ENV["RUBIK_SUBAGENTS_PRUNER_ENABLED"] = "true"
    ENV["RUBIK_PRUNER_FORCE"] = nil
    reenabled_cfg = Rubik::Config.new(root_dir: temp_root, home_dir: temp_home)
    assert_nil Rubik::REPL::Pruner::Service.bind(wired_ctx, config: reenabled_cfg, event_bus: SpyBus.new)
  ensure
    restore_env(snapshot)
    remove_temp_dir(temp_root) if temp_root
    remove_temp_dir(temp_home) if temp_home
  end
end
