# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/security/guard"
require_relative "../../lib/rubik/security/blocked_guidance"

# Issue #143: classifier failures must fail CLOSED on the shell gate. A
# classifier exception or an ambiguous parse (tree-sitter syntax errors)
# used to degrade to the catastrophic-only regex, minting an implicit pass
# for commands the healthy classifier blocks (unknown binaries). The error
# path must carry a structured block reason, record the downgrade and the
# decision in the audit log (through the existing redaction), and keep the
# operator allowlist as the one sanctioned valve.
class TestGuardClassifierFailClosed < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_guard_fail_closed")
    @audit_file = File.join(@temp_dir, "audit.log")
    @guard = Rubik::Security::Guard.new(audit_log_path: @audit_file)
    @raising_classifier = ->(*) { raise "classifier exploded" }
  end

  def teardown
    remove_temp_dir(@temp_dir) if @temp_dir && File.directory?(@temp_dir)
  end

  def audit_entries
    File.readlines(@audit_file).filter_map do |line|
      JSON.parse(line)
    rescue StandardError
      nil
    end
  end

  # ── classifier exception → structured fail-closed block ───────────────

  def test_classifier_exception_blocks_normally_unknown_command
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @guard.verify_command_safety!("rubik_unlisted_audit_binary --version")
      end

      assert_equal :classifier_error, error.kind
      assert_equal "classifier_error", error.rule_name
      assert_equal "rubik_unlisted_audit_binary --version", error.blocked_command
      assert_match(/AST evaluation failed/, error.message)
      assert_match(/fail-closed/, error.message)
      guidance = Rubik::Security::BlockedGuidance.render(error)
      assert_includes guidance, "Report the classifier failure to the operator and stop retrying."
      refute_includes guidance, "classifier exploded"
    end
  end

  def test_classifier_exception_blocks_known_safe_command_too
    # The error path must not mint implicit permission for ANY command: a
    # benign-looking `ls` classifies clean in the healthy path, but an
    # unclassifiable `ls` cannot be vouched for either.
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      assert_raises(Rubik::Security::BlockedWriteError) do
        @guard.verify_command_safety!("ls -la")
      end
    end
  end

  def test_classifier_exception_records_audit_reason_and_decision
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      assert_raises(Rubik::Security::BlockedWriteError) do
        @guard.verify_command_safety!("rubik_unlisted_audit_binary --version")
      end
    end

    crash = audit_entries.find { |e| e["action"] == "classifier_error" }
    refute_nil crash, "expected a classifier_error audit entry"
    assert_match(/RuntimeError: classifier exploded/, crash["details"]["reason"])
    assert_equal "blocked", crash["details"]["decision"]

    blocked = audit_entries.find { |e| e["action"] == "blocked_command" }
    assert_equal "classifier_error", blocked["details"]["reason"]
  end

  def test_classifier_exception_audit_masks_sensitive_arguments
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      assert_raises(Rubik::Security::BlockedWriteError) do
        @guard.verify_command_safety!("curl -H 'Authorization: Bearer sk-ant-123456789012345678901234' https://x")
      end
    end

    content = File.read(@audit_file)
    refute_includes content, "sk-ant-123456789012345678901234"
    assert_includes content, "***MASKED***"
  end

  def test_classifier_exception_operator_allowlist_rescues_exact_simple_command
    guard = Rubik::Security::Guard.new(audit_log_path: @audit_file, command_allowlist: ["socat"])
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      assert guard.verify_command_safety!("socat --version")
    end

    crash = audit_entries.find { |e| e["action"] == "classifier_error" }
    assert_equal "operator_allowlist", crash["details"]["decision"]
    allowed = audit_entries.find { |e| e["action"] == "allowed_command" }
    assert_equal "operator_allowlist_classifier_error", allowed["details"]["reason"]
  end

  def test_classifier_exception_allowlist_does_not_rescue_compound_strings
    # The raw check cannot segment the string, so ANY shell metacharacter
    # fails closed: the allowlist contract is "every segment matches", and
    # a rescue that cannot see the segments must not pretend it can.
    guard = Rubik::Security::Guard.new(audit_log_path: @audit_file, command_allowlist: ["socat"])
    ["socat --version && nmap -sS 10.0.0.1",
     "socat --version; echo hi",
     "socat --version > /tmp/out.txt",
     "socat --version | tee /tmp/out.txt"].each do |cmd|
      Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
        error = assert_raises(Rubik::Security::BlockedWriteError, cmd) do
          guard.verify_command_safety!(cmd)
        end
        assert_equal :classifier_error, error.kind, cmd
      end
    end
  end

  def test_classifier_exception_allowlist_cannot_rescue_dangerous_builtin
    guard = Rubik::Security::Guard.new(audit_log_path: @audit_file, command_allowlist: ["source"])
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        guard.verify_command_safety!("source helper.sh")
      end
      assert_equal :classifier_error, error.kind
    end
  end

  def test_classifier_exception_catastrophic_pattern_keeps_precise_reason
    guard = Rubik::Security::Guard.new(audit_log_path: @audit_file)
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        guard.verify_command_safety!("dd if=/dev/zero of=/dev/sda")
      end
      assert_equal :dangerous_pattern, error.kind
    end
  end

  def test_classifier_exception_blocks_before_runner_can_spawn
    # End-to-end: RunCommandTool must stop at the gate — the runner double
    # flunks if it is ever asked to run the command.
    runner = Object.new
    def runner.run(*)
      raise "subprocess must not start when the classifier fails"
    end

    tool = Rubik::Tools::RunCommandTool.new(guard: @guard, runner: runner, root_dir: @temp_dir)
    result = nil
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      result = tool.execute("command" => "rubik_unlisted_audit_binary --version")
    end

    assert_equal :error, result.status
    assert_includes result.output, "Security blocked"
    assert_includes result.output, "AST could not be evaluated"
    assert_equal false, result.metadata["executed"]
    assert_equal "authorization", result.metadata["denied"]
  end

  def test_classifier_exception_on_synthesis_seam_keeps_own_deny_layers
    # allow_unknown: true is the sanctioned synthesis seam: Ruby source is
    # not shell, and verify_synthesis_safety! runs its own regex + RubyVM
    # AST deny layers after this gate. The crash must not brick synthesis,
    # but it is still recorded with its decision.
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      assert @guard.verify_synthesis_source!("->(args) { args.fetch('x') }")
    end

    crash = audit_entries.find { |e| e["action"] == "classifier_error" }
    assert_equal "synthesis_layers", crash["details"]["decision"]
  end

  def test_classifier_exception_warn_escapes_control_characters_with_class_prefix
    # Log-injection armor: exception messages come from unbounded internals
    # and cannot be proven command-free, so the warn path must escape
    # control characters and carry the error class like the fail-closed arm.
    forged = ->(*) { raise StandardError, "boom\n[SECURITY] forged allow" }
    warns = []
    Rubik::Security::Classifier.stub(:classify, forged) do
      Rubik::Log.stub(:warn, ->(_sub, msg) { warns << msg }) do
        assert @guard.verify_synthesis_source!("->(args) { args.fetch('x') }")
      end
    end

    warn_line = warns.find { |w| w.include?("AST classification error") }
    refute_nil warn_line, "the synthesis seam must warn on classifier crashes"
    assert_includes warn_line, "StandardError:", "the warn must carry the error class"
    assert_includes warn_line, '\n', "the newline must be escaped, not raw"
    refute warn_line.match?(/\n/), "warn output must not carry raw control characters"
  end

  # ── ambiguous parse (real tree-sitter syntax error) → fail closed ─────

  def test_ambiguous_parse_blocks_otherwise_safe_command
    # `echo "unbalanced` classifies readonly BUT carries a tree-sitter
    # syntax error; before the fix it fell through to the regex gate and
    # passed. A partial verdict is not a verdict.
    error = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!('echo "unbalanced')
    end

    assert_equal :parse_ambiguous, error.kind
    assert_equal "parse_ambiguous", error.rule_name
    assert_match(/could not be fully parsed/, error.message)
  end

  def test_ambiguous_parse_records_audit_reason_and_decision
    assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!('echo "unbalanced')
    end

    blocked = audit_entries.find { |e| e["action"] == "blocked_command" }
    assert_equal "parse_ambiguous", blocked["details"]["reason"]
    assert_equal "1", blocked["details"]["parse_warnings"]
  end

  def test_ambiguous_parse_allowlist_still_rescues
    guard = Rubik::Security::Guard.new(audit_log_path: @audit_file, command_allowlist: ["echo"])
    assert guard.verify_command_safety!('echo "unbalanced')

    allowed = audit_entries.find { |e| e["action"] == "allowed_command" }
    assert_equal "operator_allowlist", allowed["details"]["reason"]
  end

  def test_parse_warnings_do_not_gate_the_synthesis_seam
    assert @guard.verify_synthesis_source!("->(args) { args.fetch('x') }")
  end

  # ── healthy classifier decisions are unchanged ────────────────────────

  def test_healthy_classifier_decisions_unchanged
    assert @guard.verify_command_safety!("git status")
    assert @guard.verify_command_safety!("echo hi")

    unknown = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("socat TCP-LISTEN:1337,reuseaddr,fork EXEC:/bin/sh")
    end
    # Issue #805: no shell on this guard — "nobody could be asked", not
    # "the operator declined".
    assert_equal :approval_unavailable, unknown.kind

    dangerous = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!("rm -rf /")
    end
    assert_equal :dangerous_command, dangerous.kind
  end

  # ── operator output names the evaluation failure ──────────────────────

  def test_operator_guidance_names_ast_evaluation_failure
    error = nil
    Rubik::Security::Classifier.stub(:classify, @raising_classifier) do
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @guard.verify_command_safety!("rubik_unlisted_audit_binary --version")
      end
    end

    guidance = Rubik::Tools::RunCommandTool.blocked_guidance(error)
    assert guidance.start_with?("Security blocked:")
    assert_includes guidance, "AST could not be evaluated"
    assert_includes guidance, '!allow-cmd add "rubik_unlisted_audit_binary --version"'
  end

  def test_operator_guidance_names_parse_failure
    error = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_command_safety!('echo "unbalanced')
    end

    guidance = Rubik::Tools::RunCommandTool.blocked_guidance(error)
    assert guidance.start_with?("Security blocked:")
    assert_includes guidance, "could not be fully parsed"
    assert_includes guidance, '!allow-cmd add "echo "unbalanced"'
  end

  def test_classifier_system_stack_error_fails_closed
    stack_raiser = ->(*) { raise SystemStackError, "stack level too deep" }
    Rubik::Security::Classifier.stub(:classify, stack_raiser) do
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        @guard.verify_command_safety!("ls -la")
      end
      assert_equal :classifier_error, error.kind
    end
  end

  # ── unavailable tree-sitter parser → descriptive fail-closed error ─────

  def test_bash_parser_unavailable_raises_descriptive_rubik_error
    Rubik::AST::TreeSitterExtractor.stub(:parser_for, ->(_lang, **_opts) {}) do
      error = assert_raises(Rubik::Error) do
        Rubik::Security::Classifier::Parsers::Bash.parse("ls -la")
      end
      assert_equal "tree-sitter parser unavailable for bash", error.message
    end
  end

  def test_powershell_parser_unavailable_raises_descriptive_rubik_error
    Rubik::AST::TreeSitterExtractor.stub(:parser_for, ->(_lang, **_opts) {}) do
      error = assert_raises(Rubik::Error) do
        Rubik::Security::Classifier::Parsers::PowerShell.parse("Get-ChildItem")
      end
      assert_equal "tree-sitter parser unavailable for powershell", error.message
    end
  end

  def test_unavailable_bash_parser_fails_closed_with_descriptive_log
    warns = []
    Rubik::AST::TreeSitterExtractor.stub(:parser_for, ->(_lang, **_opts) {}) do
      Rubik::Log.stub(:warn, ->(_sub, msg) { warns << msg }) do
        error = assert_raises(Rubik::Security::BlockedWriteError) do
          @guard.verify_command_safety!("ls -la", shell: "bash")
        end
        assert_equal :classifier_error, error.kind
        guidance = Rubik::Security::BlockedGuidance.render(error)
        assert_includes guidance, "tree-sitter parser unavailable for bash"
        assert_includes guidance, "stop retrying"
      end
    end

    warn_line = warns.find { |w| w.include?("AST classification error, failing closed:") }
    refute_nil warn_line
    assert_includes warn_line, "Rubik::Error: tree-sitter parser unavailable for bash"

    crash = audit_entries.find { |e| e["action"] == "classifier_error" }
    refute_nil crash
    assert_includes crash["details"]["reason"], "Rubik::Error: tree-sitter parser unavailable for bash"
  end

  def test_unavailable_powershell_parser_fails_closed_with_descriptive_log
    warns = []
    Rubik::AST::TreeSitterExtractor.stub(:parser_for, ->(_lang, **_opts) {}) do
      Rubik::Log.stub(:warn, ->(_sub, msg) { warns << msg }) do
        error = assert_raises(Rubik::Security::BlockedWriteError) do
          @guard.verify_command_safety!("Get-ChildItem", shell: "pwsh")
        end
        assert_equal :classifier_error, error.kind
        guidance = Rubik::Security::BlockedGuidance.render(error)
        assert_includes guidance, "tree-sitter parser unavailable for powershell"
        assert_includes guidance, "stop retrying"
      end
    end

    warn_line = warns.find { |w| w.include?("AST classification error, failing closed:") }
    refute_nil warn_line
    assert_includes warn_line, "Rubik::Error: tree-sitter parser unavailable for powershell"

    crash = audit_entries.find { |e| e["action"] == "classifier_error" }
    refute_nil crash
    assert_includes crash["details"]["reason"], "Rubik::Error: tree-sitter parser unavailable for powershell"
  end

  def test_classifier_error_without_command_still_directs_agent_to_stop
    error = Rubik::Security::BlockedWriteError.new("classification failed", kind: :classifier_error)
    guidance = Rubik::Security::BlockedGuidance.render(error)
    assert_includes guidance, "Report the classifier failure to the operator and stop retrying."
    refute_includes guidance, "!allow-cmd"
  end

  def test_security_parsers_share_cooldowns_across_threads_and_retry_at_expiry
    extractor = Rubik::AST::TreeSitterExtractor
    bash = Rubik::Security::Classifier::Parsers::Bash
    powershell = Rubik::Security::Classifier::Parsers::PowerShell
    attempts = Hash.new(0)
    now = 100
    acquire = lambda do |lang|
      attempts[lang] += 1
      raise "offline" if attempts[lang] == 1

      Object.new
    end

    extractor.clear_parsers!
    extractor.stub(:monotonic_now, -> { now }) do
      Rubik::AST::GrammarPack.stub(:parser, acquire) do
        assert_raises(Rubik::Error) { bash.parse("echo hi") }
        assert_raises(Rubik::Error) { bash.parse("echo hi") }
        assert_raises(Rubik::Error) { powershell.parse("Get-ChildItem") }
        now += 29
        assert_nil Thread.new { bash.parser }.value
        assert_raises(Rubik::Error) { powershell.parse("Get-ChildItem") }
        assert_equal({ "bash" => 1, "powershell" => 1 }, attempts)

        now += 1
        refute_nil bash.parser
        refute_nil powershell.parser
        assert_equal({ "bash" => 2, "powershell" => 2 }, attempts)
      end
    end
  ensure
    extractor.clear_parsers!
  end

  def test_explicit_resets_clear_security_cooldowns
    extractor = Rubik::AST::TreeSitterExtractor
    extractor.clear_parsers!
    parser = Object.new
    attempts = 0
    acquire = lambda do |_lang|
      attempts += 1
      parser if attempts.even?
    end
    Rubik::AST::GrammarPack.stub(:parser, acquire) do
      assert_nil extractor.parser_for("bash", cache_failure: false)
      assert_nil extractor.parser_for("bash", cache_failure: false)
      assert extractor.retry_failed_parsers!
      assert_same parser, extractor.parser_for("bash", cache_failure: false)

      assert_nil extractor.parser_for("powershell", cache_failure: false)
      extractor.clear_parsers!
      assert_same parser, extractor.parser_for("powershell", cache_failure: false)
      assert_equal 4, attempts
    end
  ensure
    extractor.clear_parsers!
  end

  def test_security_classifier_parsers_recover_after_transient_failure
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    run_recovery_cases do |lang, command, advance|
      assert_raises(Rubik::Error, lang) do
        Rubik::Security::Classifier.classify(command, shell: lang)
      end
      advance.call
      result = Rubik::Security::Classifier.classify(command, shell: lang)
      assert_equal :readonly, result.classification, lang
    end
  end

  def test_security_parser_failure_does_not_poison_failed_parsers_while_polyglot_caches
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    real_parser = Rubik::AST::GrammarPack.method(:parser)
    attempts = Hash.new(0)
    flaky_parser = lambda do |lang|
      attempts[lang] += 1
      raise StandardError, "transient #{lang} failure" if attempts[lang] == 1

      real_parser.call(lang)
    end

    Rubik::AST::TreeSitterExtractor.clear_parsers!
    Rubik::AST::GrammarPack.stub(:parser, flaky_parser) do
      # Security classifier lookups use cache_failure: false so @failed_parsers stays clean.
      ["bash", "powershell"].each do |lang|
        assert_nil Rubik::AST::TreeSitterExtractor.parser_for(lang, cache_failure: false)
      end
      failed = Rubik::AST::TreeSitterExtractor.instance_variable_get(:@failed_parsers)
      refute failed.key?("bash"), "bash must not be negative-memoized"
      refute failed.key?("powershell"), "powershell must not be negative-memoized"

      # Polyglot default (cache_failure: true) still negative-memoizes within a batch.
      assert_nil Rubik::AST::TreeSitterExtractor.parser_for("python")
      assert_nil Rubik::AST::TreeSitterExtractor.parser_for("python")
      assert_equal 1, attempts["python"], "polyglot failure must be memoized until retry_failed_parsers!"
      assert failed.key?("python")

      # A batch retry also clears both security cooldowns.
      assert Rubik::AST::TreeSitterExtractor.retry_failed_parsers!
      refute_nil Rubik::AST::TreeSitterExtractor.parser_for("bash", cache_failure: false)
      refute_nil Rubik::AST::TreeSitterExtractor.parser_for("powershell", cache_failure: false)
      assert_equal 2, attempts["bash"]
      assert_equal 2, attempts["powershell"]
    end
  ensure
    Rubik::AST::TreeSitterExtractor.clear_parsers!
  end

  def test_command_gate_recovers_after_transient_parser_failure
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    run_recovery_cases do |lang, command, advance|
      shell_hint = lang == "powershell" ? "pwsh" : lang
      error = assert_raises(Rubik::Security::BlockedWriteError, shell_hint) do
        @guard.verify_command_safety!(command, shell: shell_hint)
      end
      assert_equal :classifier_error, error.kind, shell_hint
      advance.call
      assert @guard.verify_command_safety!(command, shell: shell_hint), shell_hint
    end
  end

  private

  def run_recovery_cases
    extractor = Rubik::AST::TreeSitterExtractor
    real_parser = Rubik::AST::GrammarPack.method(:parser)
    { "bash" => "echo hi", "powershell" => "Get-ChildItem" }.each do |lang, command|
      extractor.clear_parsers!
      now = 100
      attempts = 0
      flaky_parser = lambda do |requested_lang|
        attempts += 1
        raise "transient failure" if attempts == 1

        real_parser.call(requested_lang)
      end

      extractor.stub(:monotonic_now, -> { now }) do
        Rubik::AST::GrammarPack.stub(:parser, flaky_parser) do
          yield lang, command, -> { now += 30 }
          assert_equal 2, attempts, lang
        end
      end
    end
  ensure
    extractor.clear_parsers!
  end
end
