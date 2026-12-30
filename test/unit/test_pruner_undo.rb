# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Pruner undo (issue #1334): deep-cloned pre-apply window snapshots in a
# bounded LIFO UndoStack, stale-window rejection via SHA-256 fingerprint,
# chained apply/undo order, Harness#undo! API, receipt undoable flag, and
# !prune undo command integration.
class TestPrunerUndo < Minitest::Test
  PRUNER_ROLE = Rubik::REPL::Pruner::Harness::PRUNER_ROLE

  class FakeSup
    attr_reader :spawn_calls

    def initialize(results: [])
      @results = Array(results).dup
      @spawn_calls = []
      @instances = {}
    end

    def type_registry
      registry = Object.new
      registry.define_singleton_method(:get) { |name| name == "pruner" ? :defined : nil }
      registry
    end

    def spawn(role:, prompt:, type_name:, max_steps:, model:, parent_id: "agent-0")
      @spawn_calls << { role: role, prompt: prompt, type_name: type_name,
                        max_steps: max_steps, model: model, parent_id: parent_id }
      result = @results.shift
      inst = Struct.new(:id, :result).new("pruner-#{@spawn_calls.size}", result)
      @instances[inst.id] = inst
      inst
    end

    def get(id) = @instances[id]
  end

  class BusSpy
    def subscribe(_name, _context = nil, &) = nil
  end

  class MutableShell
    attr_accessor :conversation_history

    Registry = Struct.new(:limit) do
      def effective_input_limit_for(_provider, _name) = limit
    end

    def initialize(window, ceiling = 4_000)
      @conversation_history = window
      @registry = Registry.new(ceiling)
    end

    def current_model_spec = { "provider" => "fake", "name" => "model" }

    def llm_registry = @registry
  end

  def sample_window(rounds = 8)
    rows = [{ role: "user", content: "start task" }]
    rounds.times do |i|
      rows << { role: "assistant", content: "step #{i}",
                tool_calls: [{ "id" => "c#{i}", "tool" => "run_command", "args" => { "cmd" => "echo #{i}" } }] }
      rows << { role: "tool", tool_call_id: "c#{i}", tool_name: "run_command", status: "ok",
                content: "output #{i} " * 40 }
    end
    rows << { role: "user", content: "follow up" }
    rows << { role: "assistant", content: "done" }
    rows
  end

  def drop_plan_for(window, unit_index: 0)
    units = Rubik::REPL::Pruner::Rules.build_units(window)
    target = units.reject { |u| u[:protected?] }[unit_index]
    JSON.generate({ "ops" => [{ "op" => "drop", "id" => target[:id] }] })
  end

  def completion_event(inst_id)
    { id: inst_id, role: PRUNER_ROLE, state: "completed", storage_id: "#{inst_id}-x", max_steps: 16 }
  end

  def apply_one_prune!(harness, shell)
    envelope, skip = harness.gate.stage_job(shell.conversation_history, reason: "test", forced: true)
    assert envelope, "expected job to stage (skip=#{skip.inspect})"
    harness.send(:handle_event, :job, { envelope: envelope })
    inst_id = "pruner-#{harness.supervisor.spawn_calls.size}"
    assert_equal :staged, harness.gate.completion_event(completion_event(inst_id))
    candidate, receipt = harness.take_applicable_plan!(shell.conversation_history)
    assert candidate, "expected staged plan to apply"
    shell.conversation_history = candidate
    receipt
  end

  def command_handler_for(name)
    shell = Object.new
    captured = nil
    shell.define_singleton_method(:register_command) do |cmd, *_args, **_kwargs, &block|
      captured = block if cmd == name
    end
    Rubik::REPL::Commands::Pruner.register(shell)
    captured
  end

  def cmd_ctx(harness:, out: StringIO.new)
    context = Rubik::Runtime::Context.new
    context.provide(Rubik::Coeffects::PRUNER, harness) if harness
    rt = Object.new
    rt.define_singleton_method(:context) { context }
    Struct.new(:out, :runtime_manager, :config).new(out, rt, Rubik::Config.new)
  end

  # ---- UndoStack unit tests ------------------------------------------------

  def test_deep_clone_isolates_snapshot_from_live_mutations
    stack = Rubik::REPL::Pruner::UndoStack.new
    before = [
      { role: "user", content: +"hello", tool_calls: [{ "id" => "t1", "args" => { "k" => +"v" } }] }
    ]
    after = [{ role: "user", content: "after" }]
    stack.record(before_messages: before, after_messages: after, receipt: { dropped: 1 })

    # Mutate live objects in place after recording
    before[0][:content] << " MUTATED"
    before[0][:tool_calls][0]["args"]["k"] << " MUTATED"
    before << { role: "assistant", content: "extra" }

    restored, receipt = stack.pop_if_matching(after)
    assert_equal 1, restored.size
    assert_equal "hello", restored[0][:content]
    assert_equal "v", restored[0][:tool_calls][0]["args"]["k"]
    assert_equal({ dropped: 1 }, receipt)
  end

  def test_bounded_stack_evicts_oldest_beyond_max_depth
    stack = Rubik::REPL::Pruner::UndoStack.new(max_depth: 3)
    5.times do |i|
      stack.record(
        before_messages: [{ role: "user", content: "before-#{i}" }],
        after_messages: [{ role: "user", content: "after-#{i}" }],
        receipt: { step: i }
      )
    end
    assert_equal 3, stack.depth

    [4, 3, 2].each do |i|
      restored, receipt = stack.pop_if_matching([{ role: "user", content: "after-#{i}" }])
      assert_equal "before-#{i}", restored[0][:content]
      assert_equal({ step: i }, receipt)
    end
    assert_equal [nil, :empty], stack.pop_if_matching([{ role: "user", content: "after-1" }])
  end

  def test_stale_fingerprint_rejects_without_modifying_stack
    stack = Rubik::REPL::Pruner::UndoStack.new
    before = [{ role: "user", content: "before" }]
    after = [{ role: "user", content: "after" }]
    stack.record(before_messages: before, after_messages: after)

    assert_equal [nil, :stale], stack.pop_if_matching([{ role: "user", content: "diverged" }])
    assert_equal 1, stack.depth, "stale undo must not discard the snapshot"

    restored, = stack.pop_if_matching(after)
    assert_equal before, restored
    assert_equal 0, stack.depth
  end

  # ---- Harness integration tests -------------------------------------------

  def test_no_snapshot_stored_on_rejected_or_noop_apply
    window = sample_window
    shell = MutableShell.new(window)
    sup = FakeSup.new(results: ["not valid json"])
    harness = Rubik::REPL::Pruner::Harness.new(shell: shell, event_bus: BusSpy.new, supervisor: sup)

    assert_nil harness.take_applicable_plan!(window)
    assert_equal 0, harness.undo_stack.depth

    envelope, = harness.gate.stage_job(window, reason: "test", forced: true)
    harness.send(:handle_event, :job, { envelope: envelope })
    assert_equal :rejected, harness.gate.completion_event(completion_event("pruner-1"))
    assert_nil harness.take_applicable_plan!(window)
    assert_equal 0, harness.undo_stack.depth
  end

  def test_undo_restores_exact_window_state_and_receipt_marks_undoable
    original = sample_window
    original_copy = Marshal.load(Marshal.dump(original))
    original_tokens = Rubik::Text::TokenEstimator.estimate_history(original)
    shell = MutableShell.new(original)
    plan = drop_plan_for(original)
    sup = FakeSup.new(results: [plan])
    harness = Rubik::REPL::Pruner::Harness.new(shell: shell, event_bus: BusSpy.new, supervisor: sup)

    receipt = apply_one_prune!(harness, shell)
    assert receipt[:undoable], "apply receipt must report undoable: true"
    assert_operator shell.conversation_history.size, :<, original_copy.size
    assert_equal 1, harness.undo_stack.depth
    assert_includes harness.status_text, "undoable snapshots: 1"

    result = harness.undo!
    assert result[:ok]
    assert_equal original_copy.size, result[:restored_entries]
    assert_equal 0, result[:remaining_undos]
    assert_equal original_copy, shell.conversation_history
    assert_equal original_tokens, Rubik::Text::TokenEstimator.estimate_history(shell.conversation_history)
  end

  def test_chained_prunes_undo_in_deterministic_lifo_order
    w0 = sample_window(10)
    w0_copy = Marshal.load(Marshal.dump(w0))
    shell = MutableShell.new(w0)
    plan1 = drop_plan_for(w0, unit_index: 0)
    sup = FakeSup.new(results: [plan1])
    harness = Rubik::REPL::Pruner::Harness.new(shell: shell, event_bus: BusSpy.new, supervisor: sup)

    apply_one_prune!(harness, shell)
    w1_copy = Marshal.load(Marshal.dump(shell.conversation_history))
    assert_equal 1, harness.undo_stack.depth

    plan2 = drop_plan_for(shell.conversation_history, unit_index: 0)
    sup.instance_variable_get(:@results) << plan2
    apply_one_prune!(harness, shell)
    assert_equal 2, harness.undo_stack.depth
    assert_operator shell.conversation_history.size, :<, w1_copy.size

    # Undo #2 restores exact post-apply #1 state
    r2 = harness.undo!
    assert r2[:ok]
    assert_equal w1_copy, shell.conversation_history
    assert_equal 1, r2[:remaining_undos]

    # Undo #1 succeeds because fingerprint matches apply #1's post-apply state
    r1 = harness.undo!
    assert r1[:ok]
    assert_equal w0_copy, shell.conversation_history
    assert_equal 0, r1[:remaining_undos]

    # Undo on empty stack fails cleanly
    r0 = harness.undo!
    refute r0[:ok]
    assert_equal :empty, r0[:reason]
    assert_includes r0[:message], "Nothing to undo"
    assert_equal w0_copy, shell.conversation_history
  end

  def test_stale_window_rejects_undo_without_mutating_live_window
    original = sample_window
    shell = MutableShell.new(original)
    plan = drop_plan_for(original)
    sup = FakeSup.new(results: [plan])
    harness = Rubik::REPL::Pruner::Harness.new(shell: shell, event_bus: BusSpy.new, supervisor: sup)

    apply_one_prune!(harness, shell)
    shell.conversation_history << { role: "user", content: "new turn after prune" }
    snapshot_after_turn = Marshal.load(Marshal.dump(shell.conversation_history))

    res = harness.undo!
    refute res[:ok]
    assert_equal :stale, res[:reason]
    assert_includes res[:message], "Undo rejected"
    assert_equal snapshot_after_turn, shell.conversation_history
    assert_equal 1, harness.undo_stack.depth
  end

  def test_undo_on_read_only_shell_returns_unsupported
    window = sample_window
    readonly = Object.new
    readonly.define_singleton_method(:conversation_history) { window }
    harness = Rubik::REPL::Pruner::Harness.new(shell: readonly, event_bus: BusSpy.new, supervisor: FakeSup.new)

    res = harness.undo!
    refute res[:ok]
    assert_equal :unsupported, res[:reason]
  end

  # ---- !prune undo command integration -------------------------------------

  def test_prune_undo_command_success_stale_empty_and_usage
    original = sample_window
    original_copy = Marshal.load(Marshal.dump(original))
    shell = MutableShell.new(original)
    plan = drop_plan_for(original)
    sup = FakeSup.new(results: [plan])
    harness = Rubik::REPL::Pruner::Harness.new(shell: shell, event_bus: BusSpy.new, supervisor: sup)
    handler = command_handler_for("prune")

    # Empty stack
    out = StringIO.new
    handler.call(["undo"], cmd_ctx(harness: harness, out: out))
    assert_includes out.string, "Nothing to undo"

    # Apply one prune, then mutate window -> stale rejection
    apply_one_prune!(harness, shell)
    shell.conversation_history << { role: "user", content: "moved on" }
    out = StringIO.new
    handler.call(["undo"], cmd_ctx(harness: harness, out: out))
    assert_includes out.string, "Undo rejected"

    # Revert mutation -> undo succeeds
    shell.conversation_history.pop
    out = StringIO.new
    handler.call(["undo"], cmd_ctx(harness: harness, out: out))
    assert_includes out.string, "Prune undone: restored #{original_copy.size} entries"
    assert_equal original_copy, shell.conversation_history

    # Unknown subcommand mentions undo
    out = StringIO.new
    handler.call(["bogus"], cmd_ctx(harness: harness, out: out))
    assert_includes out.string, "undo"
  end

  def test_turn_recorder_apply_receipt_mentions_undo_when_undoable
    temp_dir = Dir.mktmpdir("rubik_pruner_undo_receipt")
    temp_home = Dir.mktmpdir("rubik_pruner_undo_home")
    output = StringIO.new
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)
    shell = Rubik::REPL::Shell.new(config: config, output: output, root_dir: temp_dir)
    window = sample_window
    shell.conversation_history = window
    plan = drop_plan_for(window)
    sup = FakeSup.new(results: [plan])
    harness = Rubik::REPL::Pruner::Harness.new(shell: shell, config: config, event_bus: BusSpy.new, supervisor: sup)
    shell.runtime_manager.provide(Rubik::Coeffects::PRUNER, harness)

    envelope, = harness.gate.stage_job(window, reason: "test", forced: true)
    harness.send(:handle_event, :job, { envelope: envelope })
    assert_equal :staged, harness.gate.completion_event(completion_event("pruner-1"))

    shell.apply_staged_prune_plan!
    assert_includes output.string, "[Pruner] Applied staged plan:"
    assert_includes output.string, "Snapshot saved for !prune undo (valid while window is unchanged)."
    assert_equal 1, harness.undo_stack.depth
  ensure
    shell&.stop
    remove_temp_dir(temp_dir) if temp_dir
    remove_temp_dir(temp_home) if temp_home
  end

  def test_fingerprint_detects_reasoning_blocks_and_structured_content_mutations
    stack = Rubik::REPL::Pruner::UndoStack.new
    before = [{ role: "assistant", content: "before" }]
    after = [
      {
        role: "assistant",
        content: [{ type: "text", text: "answer" }, { type: "image", media_type: "image/png", data: "aaa" }],
        reasoning_blocks: [{ type: "thinking", thinking: "step 1", signature: "sig1" }]
      }
    ]
    stack.record(before_messages: before, after_messages: after)

    mutated_reasoning = Marshal.load(Marshal.dump(after))
    mutated_reasoning[0][:reasoning_blocks][0][:thinking] = "step 2"
    assert_equal [nil, :stale], stack.pop_if_matching(mutated_reasoning)

    mutated_content_attr = Marshal.load(Marshal.dump(after))
    mutated_content_attr[0][:content][1][:data] = "bbb"
    assert_equal [nil, :stale], stack.pop_if_matching(mutated_content_attr)

    mutated_symbol = Marshal.load(Marshal.dump(after))
    mutated_symbol[0][:role] = :assistant
    assert_equal [nil, :stale], stack.pop_if_matching(mutated_symbol)

    restored, = stack.pop_if_matching(after)
    assert_equal before, restored
  end

  def test_undo_succeeds_after_orientation_mutation_on_apply_seam
    temp_dir = Dir.mktmpdir("rubik_pruner_undo_orient")
    temp_home = Dir.mktmpdir("rubik_pruner_undo_orient_home")
    output = StringIO.new
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)
    shell = Rubik::REPL::Shell.new(config: config, output: output, root_dir: temp_dir)
    orient = Rubik::Storage::Vakanuvis::Orientation
    orientation_msg = {
      role: "user",
      content: "#{orient::TAG_OPEN}\n#{orient::TOPIC_HEADER}1):\n- mem.arch — Architecture — note — rubik://storage/memory/1\n#{orient::DEPTH_HINT}\n#{orient::TAG_CLOSE}",
      orient::AUTH_FLAG => true
    }
    window = [orientation_msg, *sample_window]
    pre_apply_copy = Marshal.load(Marshal.dump(window))
    shell.conversation_history = window
    plan = drop_plan_for(window)
    sup = FakeSup.new(results: [plan])
    harness = Rubik::REPL::Pruner::Harness.new(shell: shell, config: config, event_bus: BusSpy.new, supervisor: sup)
    shell.runtime_manager.provide(Rubik::Coeffects::PRUNER, harness)

    envelope, = harness.gate.stage_job(window, reason: "test", forced: true)
    harness.send(:handle_event, :job, { envelope: envelope })
    assert_equal :staged, harness.gate.completion_event(completion_event("pruner-1"))

    shell.apply_staged_prune_plan!
    refute shell.conversation_history.any? { |m| orient.orientation_message?(m) },
           "Orientation.inject_after_compaction! should have stripped the old orientation message"

    res = harness.undo!
    assert res[:ok], "Expected undo to succeed after orientation mutation synced fingerprint, got: #{res.inspect}"
    assert_equal pre_apply_copy, shell.conversation_history
  ensure
    shell&.stop
    remove_temp_dir(temp_dir) if temp_dir
    remove_temp_dir(temp_home) if temp_home
  end
end
