# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"

class TestSubagentLifecycleEvents < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("rubik_subagent_lifecycle_events")
    @dmesg = Rubik::Kernel::Dmesg.new
    @dispatcher = Rubik::Kernel::Dispatcher.new(dmesg: @dmesg)
    @bus = Rubik::EventBus.new(dispatcher: @dispatcher)
    @ctx = Rubik::Runtime::Context.new
    @supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: @ctx,
      root_dir: @dir,
      event_bus: @bus
    )
  end

  def teardown
    @ctx&.dispose
    @bus&.stop
    remove_temp_dir(@dir) if @dir
  end

  def test_spawn_emits_subagent_started_with_minimal_sanitized_payload
    started = []
    @bus.subscribe(Rubik::Events::SUBAGENT_STARTED) { |p| started << p }

    secret_prompt = "do secret work with sk-1234567890abcdef"
    secret_system = "SYSTEM_SECRET_TOKEN=xyz"
    inst = @supervisor.spawn(
      role: "Researcher",
      prompt: secret_prompt,
      system_prompt: secret_system,
      type_name: "research",
      max_steps: 7
    )
    @supervisor.wait(inst.id, timeout: 5)
    @bus.drain!

    assert_equal 1, started.size
    payload = started.first
    expected_keys = [:id, :parent_id, :role, :type, :state, :max_steps, :storage_id, :started_at].sort
    assert_equal expected_keys, payload.keys.sort
    assert_equal inst.id, payload[:id]
    assert_equal "agent-0", payload[:parent_id]
    assert_equal "Researcher", payload[:role]
    assert_equal "research", payload[:type]
    assert_equal 7, payload[:max_steps]
    assert_equal inst.storage_id, payload[:storage_id]
    refute_nil payload[:started_at]
    refute_includes payload.inspect, "sk-1234567890abcdef"
    refute_includes payload.inspect, "SYSTEM_SECRET_TOKEN"
    refute_includes payload.inspect, secret_prompt
    refute_includes payload.inspect, secret_system
  end

  def test_spawn_and_transitions_emit_state_changed_with_from_and_to
    changes = []
    @bus.subscribe(Rubik::Events::SUBAGENT_STATE_CHANGED) { |p| changes << p }

    inst = @supervisor.spawn(
      role: "Transition Tester",
      prompt: "run quickly",
      type_name: "research",
      max_steps: 5
    )
    @supervisor.wait(inst.id, timeout: 5)
    @bus.drain!

    edges = changes.map { |p| [p[:from_state], p[:to_state]] }
    assert_includes edges, [:pending, :running]
    assert_includes edges, [:running, :completed]

    first = changes.find { |p| p[:from_state] == :pending && p[:to_state] == :running }
    expected_keys = [:id, :parent_id, :role, :type, :state, :max_steps, :storage_id, :started_at, :from_state, :to_state].sort
    assert_equal expected_keys, first.keys.sort
    assert_equal inst.id, first[:id]
    assert_equal :running, first[:state]
    assert_equal inst.storage_id, first[:storage_id]
  end

  def test_noop_self_transition_and_illegal_transition_do_not_emit
    changes = []
    @bus.subscribe(Rubik::Events::SUBAGENT_STATE_CHANGED) { |p| changes << p }

    inst = build_bare_instance(event_bus: @bus)
    inst.transition!(:pending) # self-transition no-op
    @bus.drain!
    assert_empty changes

    assert_raises(Rubik::Orchestrator::Subagent::Lifecycle::StateError) do
      inst.transition!(:completed) # illegal from :pending
    end
    @bus.drain!
    assert_empty changes

    inst.transition!(:running)
    inst.transition!(:waiting_budget)
    inst.transition!(:waiting_budget) # self-transition no-op
    @bus.drain!

    assert_equal([[:pending, :running], [:running, :waiting_budget]], changes.map { |p| [p[:from_state], p[:to_state]] })
  end

  def test_rolled_back_spawn_does_not_emit_subagent_started
    started = []
    @bus.subscribe(Rubik::Events::SUBAGENT_STARTED) { |p| started << p }

    assert_raises(ArgumentError) do
      @supervisor.spawn(role: "Bad", prompt: "fail", type_name: "nonexistent_type")
    end
    @bus.drain!

    assert_empty started
  end

  def test_redeploy_emits_subagent_started
    started = []
    @bus.subscribe(Rubik::Events::SUBAGENT_STARTED) { |p| started << p }

    inst = @supervisor.spawn(role: "Reusable", prompt: "first task", type_name: "research")
    @supervisor.wait(inst.id, timeout: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    sleep 0.01 until inst.redeployable? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    @supervisor.redeploy(inst.id, prompt: "second task")
    @supervisor.wait(inst.id, timeout: 5)
    @bus.drain!

    assert_equal 2, started.size
    assert_equal([inst.id, inst.id], started.map { |p| p[:id] })
  end

  def test_dmesg_records_subagent_subsystem_and_info_level
    inst = @supervisor.spawn(role: "Observer", prompt: "check dmesg", type_name: "research")
    @supervisor.wait(inst.id, timeout: 5)
    @bus.drain!

    records = @dmesg.to_a
    started_rec = records.find { |r| r.message.include?(Rubik::Events::SUBAGENT_STARTED.to_s) }
    changed_rec = records.find { |r| r.message.include?(Rubik::Events::SUBAGENT_STATE_CHANGED.to_s) }
    refute_nil started_rec
    refute_nil changed_rec
    assert_equal :subagent, started_rec.subsystem
    assert_equal :info, started_rec.level
    assert_equal :subagent, changed_rec.subsystem
    assert_equal :info, changed_rec.level
  end

  def test_lifecycle_events_excluded_from_notice_router_wake_and_history
    refute_includes Rubik::REPL::NoticeRouter::WAKE_KINDS, Rubik::Events::SUBAGENT_STARTED
    refute_includes Rubik::REPL::NoticeRouter::WAKE_KINDS, Rubik::Events::SUBAGENT_STATE_CHANGED
    refute_includes Rubik::REPL::NoticeRouter::WAKE_KINDS, :started
    refute_includes Rubik::REPL::NoticeRouter::WAKE_KINDS, :state_changed
    refute_includes Rubik::SubagentContract::Notices::EVENTS.keys, Rubik::Events::SUBAGENT_STARTED
    refute_includes Rubik::SubagentContract::Notices::EVENTS.keys, Rubik::Events::SUBAGENT_STATE_CHANGED

    output = StringIO.new
    shell = build_bare_shell(output: output)
    router = Rubik::REPL::NoticeRouter.new(shell)

    router.handle_subagent_event(Rubik::Events::SUBAGENT_STARTED, { id: "subagent-1", role: "R", state: :running })
    router.handle_subagent_event(Rubik::Events::SUBAGENT_STATE_CHANGED,
                                 { id: "subagent-1", role: "R", state: :running, from_state: :pending, to_state: :running })

    assert_empty output.string
    assert_empty shell.conversation_history
    refute router.pending_wake_notices?
  end

  def test_nil_event_bus_and_raising_subscriber_or_bus_do_not_break_lifecycle
    nil_supervisor = Rubik::Orchestrator::Subagent::Supervisor.new(
      root_context: Rubik::Runtime::Context.new,
      root_dir: @dir,
      event_bus: nil
    )
    inst = nil_supervisor.spawn(role: "Silent", prompt: "no bus", type_name: "research")
    nil_supervisor.wait(inst.id, timeout: 5)
    assert inst.completed?

    @bus.subscribe(Rubik::Events::SUBAGENT_STARTED) { raise "subscriber boom" }
    @bus.subscribe(Rubik::Events::SUBAGENT_STATE_CHANGED) { raise "subscriber boom" }
    inst2 = @supervisor.spawn(role: "Resilient", prompt: "survive boom", type_name: "research")
    @supervisor.wait(inst2.id, timeout: 5)
    assert inst2.completed?

    raising_bus = Object.new
    raising_bus.define_singleton_method(:post) { |*_a, **_kw| raise "post boom" }
    raising_bus.define_singleton_method(:emit) { |*_a, **_kw| raise "emit boom" }
    bare = build_bare_instance(event_bus: raising_bus)
    bare.transition!(:running)
    assert bare.executing?
    Rubik::Orchestrator::Subagent::LifecycleEvents.started(bare, raising_bus)
  end

  def test_legacy_emit_only_bus_receives_lifecycle_events
    emitted = []
    legacy_bus = Object.new
    legacy_bus.define_singleton_method(:emit) { |name, payload| emitted << [name, payload] }

    bare = build_bare_instance(event_bus: legacy_bus)
    bare.transition!(:running)
    Rubik::Orchestrator::Subagent::LifecycleEvents.started(bare, legacy_bus)

    assert_equal [Rubik::Events::SUBAGENT_STATE_CHANGED, Rubik::Events::SUBAGENT_STARTED], emitted.map(&:first)
    assert_equal :pending, emitted[0][1][:from_state]
    assert_equal :running, emitted[0][1][:to_state]
    assert_equal :running, emitted[1][1][:state]
  end

  private

  def build_bare_instance(event_bus:)
    Rubik::Orchestrator::Subagent::Instance.new(
      id: "subagent-bare",
      parent_id: "agent-0",
      role: "Bare",
      type_name: "research",
      prompt: "secret prompt",
      context: Rubik::Runtime::Context.new,
      tool_registry: nil,
      root_dir: @dir,
      event_bus: event_bus
    )
  end

  def build_bare_shell(output:)
    Struct.new(:running?, :output, :replaying?, :autonomous_turn?, :active_loop,
               :terminal_guard, :conversation_history, :config, :event_bus, :runtime_manager)
          .new(true, output, false, false, nil, nil, [], nil, @bus, nil)
  end
end
