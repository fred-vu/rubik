# frozen_string_literal: true

require_relative "../test_helper"

# Orchestrator / Subagent caps (extracted from test_module_hygiene so the core
# hygiene file stays under its own line cap). The subagent domain-file glob is
# an open inventory: adding a file under orchestrator/subagent/ requires an
# explicit entry here, and no cap-less file can escape the < 400 check.
class TestOrchestratorSubagentHygiene < Minitest::Test
  def test_orchestrator_subagent_hygiene_file_stays_small
    lines = File.readlines(__FILE__).size
    assert lines < 200, "test_orchestrator_subagent_hygiene.rb must stay under 200 lines, got #{lines}"
  end

  def test_loop_stays_a_coordinator
    lines = line_count("orchestrator/loop.rb")
    assert lines < 500, "orchestrator/loop.rb must stay a coordinator under 500 lines, got #{lines}"
  end

  def test_orchestrator_collaborators_stay_small
    files = Dir.glob(File.join(lib_root, "orchestrator", "*.rb"))
    refute_empty files, "orchestrator/*.rb glob must not be empty"
    files.each do |f|
      # loop.rb has its own coordinator cap; goal_session.rb (issue #404)
      # carries its own driver cap below — both exempt from the glob.
      next if ["loop.rb", "goal_session.rb"].include?(File.basename(f))

      lines = File.readlines(f).size
      assert lines < 400, "#{File.basename(f)} must stay under 400 lines, got #{lines}"
    end
  end

  def test_orchestrator_subagent_domain_files_stay_small
    files = Dir.glob(File.join(lib_root, "orchestrator", "subagent", "*.rb"))
    refute_empty files, "orchestrator/subagent/*.rb glob must not be empty"
    expected = [
      "activation.rb", "admission_policy.rb", "auto_resume.rb", "branch_buffer.rb", "branch_merge.rb",
      "budget.rb", "builtin_types.rb", "completion.rb", "concurrency_gate.rb", "conflict_sidecars.rb",
      "context_compaction.rb", "conversation_id.rb", "deferred_spec.rb", "dependency.rb", "dynamic_store.rb",
      "error_pause.rb", "execution_reads.rb", "instance.rb", "journal.rb", "lifecycle.rb",
      "lifecycle_events.rb", "lineage.rb", "messaging.rb", "model_tiers.rb", "narration.rb",
      "notices.rb", "operation_tracker.rb", "paging.rb", "profile_contract.rb", "profile_snapshot.rb",
      "provider_resolution.rb", "questioner.rb", "reaper.rb", "redeploy_transaction.rb", "resilience.rb",
      "result_archive.rb", "reuse.rb", "run_cycle.rb", "scoped_registry.rb", "spawn_transaction.rb",
      "spec_normalizer.rb", "start_gate.rb", "step_runner.rb", "storage_id.rb", "supervisor.rb",
      "task_ownership.rb", "teardown.rb", "tool_dispatch.rb", "transcript_formatter.rb", "transcript_reader.rb",
      "type_definition.rb", "type_registry.rb", "waiting.rb"
    ]
    assert_equal expected, files.map { |f| File.basename(f) }.sort,
                 "expected exactly the pinned orchestrator/subagent domain files"
    files.each do |f|
      lines = File.readlines(f).size
      assert lines < 400, "#{File.basename(f)} must stay under 400 lines, got #{lines}"
    end
  end

  def test_goal_session_stays_the_goal_driver
    # Issue #1244: Start, Turn, and Resume collaborators extracted from
    # orchestrator/goal_session.rb; keep GoalSession a thin public facade
    # under 150 lines and each collaborator bounded.
    assert line_count("orchestrator/goal_session.rb") < 150,
           "orchestrator/goal_session.rb must stay a thin facade under 150 lines"
    assert line_count("orchestrator/goal_session/start.rb") < 160,
           "orchestrator/goal_session/start.rb must stay under 160 lines"
    assert line_count("orchestrator/goal_session/turn.rb") < 220,
           "orchestrator/goal_session/turn.rb must stay under 220 lines"
    assert line_count("orchestrator/goal_session/resume.rb") < 220,
           "orchestrator/goal_session/resume.rb must stay under 220 lines"
  end

  def test_subagent_module_hygiene
    assert line_count("subagent_contract/budget.rb") < 150, "budget.rb must stay under 150 lines"
    assert line_count("orchestrator/subagent/supervisor.rb") < 350, "supervisor.rb must stay under 350 lines"
    # branch_buffer.rb is the issue #828 branch-manager crash-durability
    # wiring (per-instance snapshot store) — a leaf collaborator beside
    # spawn_transaction.rb, extracted to keep supervisor.rb under its cap.
    assert line_count("orchestrator/subagent/branch_buffer.rb") < 70,
           "branch_buffer.rb must stay the branch store wiring under 70 lines"
    # 365 (was 350): the guarded-transition discipline (fail_run failure
    # drain, per-wake terminal guards) costs real lines after the state
    # vocabulary itself already moved to lifecycle.rb.
    # 385 (was 365): session-review 2026-10-07 (fffcr B3/B4/B11) — grant
    # telemetry + live-result clearing + grant-aware halt wording.
    # 395 (was 385): issue #681 moves answer pairing to the in_reply_to id
    # and stops budget grants from closing a live question window.
    assert line_count("orchestrator/subagent/instance.rb") < 395, "instance.rb must stay under 395 lines"
    # 130: the lifecycle vocabulary (TRANSITIONS table + predicates + the
    # guarded transition! seam) extracted from instance.rb — a pure state
    # machine deserves its own page, not headroom to grow back.
    assert line_count("orchestrator/subagent/lifecycle.rb") < 130, "lifecycle.rb must stay the vocabulary table under 130 lines"
    assert line_count("orchestrator/subagent/step_runner.rb") < 250, "step_runner.rb must stay under 250 lines"
    # 200 (was 150): the dmesg emission door (SUBSYSTEM / SEVERITIES / emit)
    # — bug-llm-timeout-observability — routes every subagent-plane event to
    # subsystem :subagent with an operationally-matched severity in the one
    # vocabulary home (user-approved stretch, 2026-10-03).
    # 210 (was 200): session-review 2026-10-07 (fffcr B11) — grant/step cycle
    # markers on repeated budget pauses.
    # 220 (was 210): review follow-up (#595-4) — in_reply_to question-answer
    # pairing vocabulary (question_id notice attr + pairing guidance).
    assert line_count("subagent_contract/notices.rb") < 220, "notices.rb must stay under 220 lines"
    assert line_count("orchestrator/subagent/resilience.rb") < 150, "resilience.rb must stay under 150 lines"
    assert line_count("orchestrator/subagent/concurrency_gate.rb") < 100, "concurrency_gate.rb must stay under 100 lines"
    assert line_count("orchestrator/subagent/type_registry.rb") < 200, "type_registry.rb must stay under 200 lines"
    # admission_policy.rb is THE subagent tool-admission vocabulary (origin
    # sets, risk ladder, plane rules, capability labels) — a pure policy leaf.
    assert line_count("subagent_contract/admission_policy.rb") < 170,
           "admission_policy.rb must stay the admission vocabulary under 170 lines"
    assert line_count("orchestrator/subagent/builtin_types.rb") < 150, "builtin_types.rb must stay under 150 lines"
    assert line_count("orchestrator/subagent/type_definition.rb") < 120, "type_definition.rb must stay under 120 lines"
    assert line_count("orchestrator/subagent/dynamic_store.rb") < 120, "dynamic_store.rb must stay under 120 lines"
    assert line_count("orchestrator/subagent/storage_id.rb") < 60, "storage_id.rb must stay under 60 lines"
    # 160 (was 150): issue #681 resets grant telemetry on redeploy.
    assert line_count("orchestrator/subagent/reuse.rb") < 160, "reuse.rb must stay under 160 lines"
    assert line_count("orchestrator/subagent/redeploy_transaction.rb") < 100, "redeploy_transaction.rb must stay under 100 lines"
    assert line_count("orchestrator/subagent/reaper.rb") < 150, "reaper.rb must stay under 150 lines"
    assert line_count("orchestrator/subagent/completion.rb") < 100, "completion.rb must stay under 100 lines"
    assert line_count("orchestrator/subagent/dependency.rb") < 400, "dependency.rb must stay under 400 lines"
    # 365 (was 350): the DECLARATION hoist carries archetype/spawn/write-grant/
    # maestro policy per tool, and invoke_subagent holds its dynamic
    # max_steps schema in one params_schema_for method (single-source).
    # 375 (was 365): session-review 2026-10-07 (fffcr B5/B10) — three-dialect
    # conversation_ids normalization, roster hint, truncation URI in wait.
    # (The normalization grammar itself moved to conversation_id.rb,
    # arch-deepening 2026-10-08 #8.)
    assert line_count("tools/builtins/subagent.rb") < 375, "subagent.rb must stay under 375 lines"
    assert line_count("tools/builtins/subagent_lifecycle.rb") < 150, "subagent_lifecycle.rb must stay under 150 lines"
    # 170 (was 210): issue #991 extracted the read-only renderers
    # (list/status/types) into subagents_render.rb, leaving the handler
    # + mutating actions here; the tighter cap keeps it that way.
    assert line_count("repl/commands/subagents.rb") < 170, "subagents.rb must stay under 170 lines"
    # conversation_id.rb is THE subagent conversation-id vocabulary (B5
    # dialect grammar + ROOT_ID + root recipient aliases) — a parse-side
    # leaf with no second home; the naming-doctrine comment is half the file.
    assert line_count("subagent_contract/conversation_id.rb") < 100,
           "conversation_id.rb must stay the id vocabulary under 100 lines"
    # arch-strong 2026-10-08: narration.rb is the pure render seam
    # (lifecycle state -> prose; state_note/guidance + the manage_subagents
    # action vocabulary) — state prose has no second home to grow in.
    assert line_count("subagent_contract/narration.rb") < 170, "narration.rb must stay the pure render seam under 170 lines"
    # activation.rb is the birth choreography (provides + unit registration
    # order derived from instance state + start) — spawn/redeploy stay thin
    # adapters over it.
    assert line_count("orchestrator/subagent/activation.rb") < 110, "activation.rb must stay the birth choreography under 110 lines"
  end

  private

  def lib_root
    File.expand_path("../../lib/rubik", __dir__)
  end

  def line_count(rel_path)
    File.readlines(File.join(lib_root, rel_path)).size
  end
end
