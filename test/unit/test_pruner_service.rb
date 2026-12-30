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

  def test_effective_mode_matrix_and_backward_compatibility
    svc = Rubik::REPL::Pruner::Service
    assert_equal "auto", svc.effective_mode(nil)
    assert_equal "auto", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "auto", "enabled" => true } } })
    assert_equal "off", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "auto", "enabled" => false } } })
    assert_equal "manual", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "manual", "enabled" => true } } })
    assert_equal "manual", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "manual", "enabled" => false } } })
    assert_equal "off", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "off", "enabled" => true } } })
    assert_equal "off", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "off", "enabled" => false } } })

    assert svc.auto_enabled?({ "subagents" => { "pruner" => { "mode" => "auto", "enabled" => true } } })
    refute svc.auto_enabled?({ "subagents" => { "pruner" => { "mode" => "manual", "enabled" => true } } })
    assert svc.enabled?({ "subagents" => { "pruner" => { "mode" => "manual", "enabled" => true } } })
    assert svc.enabled?({ "subagents" => { "pruner" => { "mode" => "manual", "enabled" => false } } })
    refute svc.enabled?({ "subagents" => { "pruner" => { "mode" => "off", "enabled" => true } } })
    refute svc.enabled?({ "subagents" => { "pruner" => { "mode" => "auto", "enabled" => false } } })
  end

  def test_manual_mode_binds_skips_auto_trigger_and_allows_manual_prune
    subscribers = Hash.new { |h, k| h[k] = [] }
    bus = Object.new
    bus.define_singleton_method(:subscribe) { |name, **_kwargs, &blk| subscribers[name] << blk }

    spec = { "provider" => "fake", "name" => "m1" }
    reg = Object.new
    reg.define_singleton_method(:effective_input_limit_for) { |_p, _n| 100 }
    shell = Struct.new(:conversation_history, :current_model_spec, :llm_registry).new(
      Array.new(10) { { role: "user", content: "x" * 200 } }, spec, reg
    )

    cfg = { "subagents" => { "pruner" => { "mode" => "manual", "enabled" => false } } }
    ctx = wired_ctx(shell: shell)
    harness = Rubik::REPL::Pruner::Service.bind(ctx, config: cfg, event_bus: bus)
    assert_instance_of Rubik::REPL::Pruner::Harness, harness
    assert_equal harness, ctx.get(Rubik::Coeffects::PRUNER)
    assert_equal "manual", harness.mode
    refute_predicate harness, :auto_enabled?
    assert_includes harness.status_text, "mode: manual"

    # Turn finished must NOT stage an automatic prune job in manual mode.
    subscribers[:turn_finished].each { |blk| blk.call({}) }
    refute harness.gate.status_bits[:in_flight], "manual mode must not auto-trigger on turn_finished"

    # Explicit manual prune MUST still queue a job.
    receipt = harness.prune(reason: "user")
    assert_includes receipt, "Prune queued (async)"
    ctx.dispose
  end

  def test_off_mode_does_not_bind_even_when_enabled_is_true
    cfg = { "subagents" => { "pruner" => { "mode" => "off", "enabled" => true } } }
    assert_nil Rubik::REPL::Pruner::Service.bind(wired_ctx, config: cfg, event_bus: SpyBus.new)
  end

  def test_mode_schema_validation_and_env_override
    snapshot = snapshot_env("RUBIK_SUBAGENTS_PRUNER_MODE")
    temp_root = Dir.mktmpdir("rubik-pruner-mode-root-")
    temp_home = Dir.mktmpdir("rubik-pruner-mode-home-")

    cfg = Rubik::Config.new(root_dir: temp_root, home_dir: temp_home)
    assert_equal "auto", Rubik::Config.get(cfg, "subagents.pruner.mode")
    ["auto", "manual", "off"].each do |m|
      cfg.set("subagents.pruner.mode", m, persist: false)
      assert_equal m, Rubik::Config.get(cfg, "subagents.pruner.mode")
    end
    assert_raises(ArgumentError) { cfg.set("subagents.pruner.mode", "bogus", persist: false) }

    ENV["RUBIK_SUBAGENTS_PRUNER_MODE"] = "manual"
    env_cfg = Rubik::Config.new(root_dir: temp_root, home_dir: temp_home)
    assert_equal "manual", Rubik::Config.get(env_cfg, "subagents.pruner.mode")
    assert_equal "manual", Rubik::REPL::Pruner::Service.effective_mode(env_cfg)

    ENV["RUBIK_SUBAGENTS_PRUNER_MODE"] = "invalid"
    bad_env_cfg = Rubik::Config.new(root_dir: temp_root, home_dir: temp_home)
    assert_equal "auto", Rubik::Config.get(bad_env_cfg, "subagents.pruner.mode")
    assert(bad_env_cfg.warnings.any? { |w| w.include?("subagents.pruner.mode") })
  ensure
    restore_env(snapshot)
    remove_temp_dir(temp_root) if temp_root
    remove_temp_dir(temp_home) if temp_home
  end

  def test_unbound_message_matches_disable_cause_and_suggestions_reenable
    svc = Rubik::REPL::Pruner::Service
    cmd = Rubik::REPL::Commands::Pruner
    ctx_for = ->(cfg) { Struct.new(:config).new(cfg) }

    # 1. Explicit mode: "off" with enabled: true
    mode_off_cfg = { "subagents" => { "pruner" => { "mode" => "off", "enabled" => true } } }
    msg_mode_off = cmd.unbound_message(ctx_for.call(mode_off_cfg))
    assert_includes msg_mode_off, "!config set subagents.pruner.mode auto (or manual)"
    assert_equal "auto", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "auto", "enabled" => true } } })
    assert_equal "manual", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "manual", "enabled" => true } } })

    # 2. Legacy enabled: false with mode: "auto" (default)
    legacy_off_cfg = { "subagents" => { "pruner" => { "mode" => "auto", "enabled" => false } } }
    msg_legacy_off = cmd.unbound_message(ctx_for.call(legacy_off_cfg))
    assert_includes msg_legacy_off, "!config set subagents.pruner.enabled true"
    assert_includes msg_legacy_off, "!config set subagents.pruner.mode manual"
    refute_includes msg_legacy_off, "!config set subagents.pruner.mode auto"
    assert_equal "auto", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "auto", "enabled" => true } } })
    assert_equal "manual", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "manual", "enabled" => false } } })

    # 3. Both mode: "off" and enabled: false
    both_off_cfg = { "subagents" => { "pruner" => { "mode" => "off", "enabled" => false } } }
    msg_both_off = cmd.unbound_message(ctx_for.call(both_off_cfg))
    assert_includes msg_both_off, "!config set subagents.pruner.mode auto"
    assert_includes msg_both_off, "!config set subagents.pruner.enabled true"
    assert_includes msg_both_off, "!config set subagents.pruner.mode manual"
    assert_equal "auto", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "auto", "enabled" => true } } })
    assert_equal "manual", svc.effective_mode({ "subagents" => { "pruner" => { "mode" => "manual", "enabled" => false } } })

    # 4. Enabled but unbound
    enabled_unbound_cfg = { "subagents" => { "pruner" => { "mode" => "manual", "enabled" => false } } }
    msg_unbound = cmd.unbound_message(ctx_for.call(enabled_unbound_cfg))
    assert_includes msg_unbound, "ENABLED but did not bind (mode: manual"
  end

  def test_bind_rolls_back_child_worker_and_subscriptions_when_provide_raises
    ctx = wired_ctx
    bus = Rubik::EventBus.new
    captured_child = nil
    orig_extend = ctx.method(:extend)
    ctx.define_singleton_method(:extend) do
      captured_child = orig_extend.call
    end
    orig_provide = ctx.method(:provide)
    ctx.define_singleton_method(:provide) do |key, value|
      raise "provide boom" if key == Rubik::Coeffects::PRUNER

      orig_provide.call(key, value)
    end

    err = assert_raises(RuntimeError) do
      Rubik::REPL::Pruner::Service.bind(ctx, config: enabled_cfg, event_bus: bus)
    end
    assert_equal "provide boom", err.message
    refute_nil captured_child
    assert_predicate captured_child, :disposed?, "child context must be disposed on provide failure"
    assert_nil ctx.get(Rubik::Coeffects::PRUNER)
    assert_equal 0, bus.dispatcher.all_subscribers.values.sum(&:size),
                 "event bus subscriptions must return to baseline after rollback"
    refute(Thread.list.any? { |t| t.name == "rubik-pruner" && t.alive? },
           "pruner worker thread must be stopped after provide rollback")
  ensure
    bus&.stop
    ctx&.dispose unless ctx&.disposed?
  end

  def test_bind_rolls_back_coeffect_child_worker_and_subscriptions_when_reconcile_raises
    ctx = wired_ctx
    bus = Rubik::EventBus.new
    captured_child = nil
    orig_extend = ctx.method(:extend)
    ctx.define_singleton_method(:extend) do
      captured_child = orig_extend.call
    end
    manager = Rubik::Runtime::Manager.new(ctx)
    manager.define_singleton_method(:reconcile_all) { raise "reconcile boom" }

    err = assert_raises(RuntimeError) do
      Rubik::REPL::Pruner::Service.bind(manager, config: enabled_cfg, event_bus: bus)
    end
    assert_equal "reconcile boom", err.message
    refute_nil captured_child
    assert_predicate captured_child, :disposed?, "child context must be disposed on reconcile failure"
    assert_nil ctx.get(Rubik::Coeffects::PRUNER), "PRUNER coeffect must be unprovided on rollback"
    assert_equal 0, bus.dispatcher.all_subscribers.values.sum(&:size),
                 "event bus subscriptions must return to baseline after rollback"
    refute(Thread.list.any? { |t| t.name == "rubik-pruner" && t.alive? },
           "pruner worker thread must be stopped after reconcile rollback")
  ensure
    bus&.stop
    ctx&.dispose unless ctx&.disposed?
  end

  def test_bind_and_harness_start_clean_up_partial_subscriptions_on_midway_failure
    ctx = wired_ctx
    bus = Rubik::EventBus.new
    captured_child = nil
    orig_extend = ctx.method(:extend)
    ctx.define_singleton_method(:extend) do
      captured_child = orig_extend.call
    end

    subscribe_calls = 0
    orig_subscribe = bus.method(:subscribe)
    bus.define_singleton_method(:subscribe) do |event_name, **kwargs, &blk|
      subscribe_calls += 1
      raise "subscribe boom" if subscribe_calls == 2

      orig_subscribe.call(event_name, **kwargs, &blk)
    end

    err = assert_raises(RuntimeError) do
      Rubik::REPL::Pruner::Service.bind(ctx, config: enabled_cfg, event_bus: bus)
    end
    assert_equal "subscribe boom", err.message
    assert_predicate captured_child, :disposed?
    assert_equal 0, bus.dispatcher.all_subscribers.values.sum(&:size),
                 "partial subscriptions must be unsubscribed when start! fails midway"

    # Also verify direct Harness#start! without a child context cleans up partial subscriptions.
    subscribe_calls = 0
    standalone = Rubik::REPL::Pruner::Harness.new(
      shell: ShellStub.new([]), config: enabled_cfg, event_bus: bus, supervisor: Object.new, context: nil
    )
    assert_raises(RuntimeError) { standalone.start! }
    assert_equal 0, bus.dispatcher.all_subscribers.values.sum(&:size),
                 "standalone Harness#start! must roll back partial subscriptions on error"
  ensure
    bus&.stop
    ctx&.dispose unless ctx&.disposed?
  end
end
