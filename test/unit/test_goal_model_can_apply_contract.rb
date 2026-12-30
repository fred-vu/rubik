# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1337: Reconcile autonomous goal mode, <buffer_status>, and prompt
# doctrine when buffer.model_can_apply is false.
class TestGoalModelCanApplyContract < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_goal_apply_contract")
    @temp_home = Dir.mktmpdir("rubik_goal_apply_contract_home")
    @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @snapshot_store = Rubik::Buffer::SnapshotStore.new
  end

  def teardown
    remove_temp_dir(@temp_dir)
    remove_temp_dir(@temp_home)
  end

  def test_buffer_status_xml_surfaces_model_can_apply_true_and_false
    @buffer_manager.write("staged.rb", "puts 1\n")

    xml_true = Rubik::Prompt::ContextBuilder::WorkspaceSections.build_buffer_xml(
      @buffer_manager, @snapshot_store, auto_apply: "manual", model_can_apply: true
    )
    assert_includes xml_true, 'model_can_apply="true"'
    assert_includes xml_true, "Use 'apply_buffer' to sync."

    xml_false = Rubik::Prompt::ContextBuilder::WorkspaceSections.build_buffer_xml(
      @buffer_manager, @snapshot_store, auto_apply: "manual", model_can_apply: false
    )
    assert_includes xml_false, 'model_can_apply="false"'
    refute_includes xml_false, "Use 'apply_buffer' to sync."
    assert_includes xml_false, "buffer.model_can_apply: false"
    assert_includes xml_false, "operator"
  end

  def test_doctrine_operational_rules_reconcile_when_model_can_apply_false
    rules_true = Rubik::Prompt::Doctrine.operational_rules_xml(model_can_apply: true)
    assert_includes rules_true, "Call `apply_buffer` to persist buffer edits to disk."

    rules_false = Rubik::Prompt::Doctrine.operational_rules_xml(model_can_apply: false)
    refute_includes rules_false, "Call `apply_buffer` to persist buffer edits to disk."
    assert_includes rules_false, "buffer.model_can_apply: false"
    assert_includes rules_false, "do NOT call `apply_buffer`"
    assert_includes rules_false, "cannot observe staged"
  end

  def test_doctrine_goal_header_reconciles_when_model_can_apply_false
    goal_true = Rubik::Prompt::Doctrine.role_header(:goal, model_can_apply: true)
    refute_includes goal_true, "buffer.model_can_apply: false"

    goal_false = Rubik::Prompt::Doctrine.role_header(:goal, model_can_apply: false)
    assert_includes goal_false, "buffer.model_can_apply: false"
    assert_includes goal_false, "apply_buffer"
    assert_includes goal_false, "virtual buffer"
    assert_includes goal_false, "operator"
  end

  def test_context_builder_propagates_model_can_apply_false_to_goal_prompt
    @buffer_manager.write("staged.rb", "puts 2\n")
    svc = Rubik::Prompt::Services.new(
      config: { "buffer.model_can_apply" => false, "buffer.auto_apply" => "manual" },
      buffer_manager: @buffer_manager,
      snapshot_store: @snapshot_store,
      root_dir: @temp_dir
    )

    prompt = Rubik::Prompt::ContextBuilder.build_system_prompt(services: svc, mode: :goal)
    assert_includes prompt, 'model_can_apply="false"'
    refute_includes prompt, "Use 'apply_buffer' to sync."
    refute_includes prompt, "Call `apply_buffer` to persist buffer edits to disk."
    assert_includes prompt, "buffer.model_can_apply: false"
  end

  def test_apply_contract_goal_preflight_helper
    config_false = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config_false.set("buffer.model_can_apply", false)

    clean_contract = Rubik::Buffer::ApplyContract.goal_apply_contract(
      shell_config: config_false, buffer_manager: @buffer_manager
    )
    assert_equal false, clean_contract[:model_can_apply]
    assert_equal false, clean_contract[:unapplied_edits_blocked]
    assert_empty clean_contract[:dirty_files]

    @buffer_manager.write("app.rb", "puts :hi\n")
    dirty_contract = Rubik::Buffer::ApplyContract.goal_apply_contract(
      shell_config: config_false, buffer_manager: @buffer_manager
    )
    assert_equal false, dirty_contract[:model_can_apply]
    assert_equal true, dirty_contract[:unapplied_edits_blocked]
    assert_equal ["app.rb"], dirty_contract[:dirty_files]

    config_true = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    allowed_contract = Rubik::Buffer::ApplyContract.goal_apply_contract(
      shell_config: config_true, buffer_manager: @buffer_manager
    )
    assert_equal true, allowed_contract[:model_can_apply]
    assert_equal false, allowed_contract[:unapplied_edits_blocked]
    assert_equal ["app.rb"], allowed_contract[:dirty_files]
  end

  def test_goal_completion_surfaces_honest_warning_when_model_can_apply_false_and_dirty
    @buffer_manager.write("lib/feature.rb", "# staged\n")
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config.set("buffer.model_can_apply", false)

    out = StringIO.new
    ctx = Struct.new(:config, :buffer_manager, :out, :runtime_manager).new(config, @buffer_manager, out, nil)
    goal_state = Rubik::Orchestrator::GoalState.new
    goal_state.start!("implement feature", 10)
    recorded = []

    Rubik::Orchestrator::GoalSession::Turn.handle_goal_completion(
      ctx,
      res: { ok: true, output: "Staged edits ready for review.", steps: 2, tokens: { input: 10, output: 5 } },
      goal_state: goal_state,
      goal_ledger: nil,
      goal_id: "goal-1",
      record_pair: ->(content, **_opts) { recorded << content }
    )

    assert_includes out.string, "buffer.model_can_apply: false"
    assert_includes out.string, "unapplied"
    assert_includes out.string, "!apply"
    assert_equal 1, recorded.size
  end

  def test_goal_completion_keeps_standard_tip_when_model_can_apply_true_and_dirty
    @buffer_manager.write("lib/feature.rb", "# staged\n")
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config.set("buffer.model_can_apply", true)

    out = StringIO.new
    ctx = Struct.new(:config, :buffer_manager, :out, :runtime_manager).new(config, @buffer_manager, out, nil)
    goal_state = Rubik::Orchestrator::GoalState.new
    goal_state.start!("implement feature", 10)

    Rubik::Orchestrator::GoalSession::Turn.handle_goal_completion(
      ctx,
      res: { ok: true, output: "Done.", steps: 2, tokens: { input: 10, output: 5 } },
      goal_state: goal_state,
      goal_ledger: nil,
      goal_id: "goal-2",
      record_pair: ->(_content, **_opts) {}
    )

    assert_includes out.string, "Tip: Use `!diff` to review changes and `!apply` to commit to disk."
    refute_includes out.string, "buffer.model_can_apply: false"
  end
end
