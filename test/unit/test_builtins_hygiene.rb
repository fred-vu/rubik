# frozen_string_literal: true

require_relative "../test_helper"

# Builtin tool caps (extracted from test_module_hygiene so the core hygiene
# file stays under its own line cap). The domain-file glob is an open inventory:
# a new file under tools/builtins/ must be added here explicitly.
class TestBuiltinsHygiene < Minitest::Test
  BUILTIN_CLASSES = [
    "ReadFileTool", "WriteFileTool", "ListFilesTool", "ReplaceFileContentTool", "GrepSearchTool", "SearchSymbolsTool",
    "GetOutlineTool", "FindReferencesTool", "GetSymbolTool", "LSPDiagnosticsTool", "LSPHoverTool",
    "LSPDefinitionTool", "LSPReferencesTool", "RunTestsTool", "RunCommandTool", "ManageTaskTool", "ExecReplCommandTool", "SynthesizeCommandTool",
    "SynthesizeToolTool", "UnsynthesizeTool", "InspectRuntimeTool", "ProvideServiceTool", "ApplyBufferTool",
    "RepairRuntimeTool", "AskQuestionTool", "InvokeSubagentTool", "ManageSubagentsTool", "SendMessageTool",
    "DefineSubagentTool", "DmesgTool", "StorageTool", "VakanuvisTool", "PruneContextTool", "UpdateGoalLedgerTool",
    "ShowFileTool", "FinishTool", "GitStatusTool"
  ].freeze

  def test_builtins_hygiene_file_stays_small
    lines = File.readlines(__FILE__).size
    assert lines < 200, "test_builtins_hygiene.rb must stay under 200 lines, got #{lines}"
  end

  def test_builtins_loader_is_a_shim
    lines = line_count("tools/builtins.rb")
    assert lines < 60, "builtins.rb must stay a require-shim under 60 lines, got #{lines}"
  end

  def test_builtin_domain_files_stay_small
    files = Dir.glob(File.join(lib_root, "tools", "builtins", "*.rb"))
    refute_empty files, "tools/builtins/*.rb glob must not be empty"
    expected = [
      "define_subagent.rb", "dmesg.rb", "exec.rb", "files.rb", "git.rb", "goal_ledger.rb", "grep.rb", "interactive.rb", "lifecycle.rb", "lsp.rb",
      "pruner.rb",
      "runtime.rb", "send_message.rb", "show_file.rb", "skill.rb", "storage.rb", "subagent.rb",
      "subagent_lifecycle.rb", "symbols.rb", "synthesis.rb", "task.rb", "unsynthesize.rb", "vakanuvis.rb"
    ]
    assert_equal expected, files.map { |f| File.basename(f) }.sort,
                 "expected exactly the Plan 54 D-3 domain files + the later additions (vakanuvis included)"
    files.each do |f|
      lines = File.readlines(f).size
      assert lines < 400, "#{File.basename(f)} must stay under 400 lines, got #{lines}"
    end
  end

  def test_all_builtin_classes_loaded
    BUILTIN_CLASSES.each do |klass|
      assert Rubik::Tools.const_defined?(klass), "Rubik::Tools::#{klass} missing after the split"
    end
  end

  def test_build_default_registers_all_builtin_tools
    dir = Dir.mktmpdir("rubik_hygiene")
    begin
      buffer_manager = Rubik::Buffer::Manager.new(root_dir: dir)
      registry = Rubik::Tools::Registry.build_default(buffer_manager: buffer_manager, root_dir: dir)
      assert_equal 37, registry.list.size, "build_default must register exactly the 37 builtin tools"
    ensure
      remove_temp_dir(dir)
    end
  end

  def test_tool_declaration_module_hygiene
    # 110: the buffer_sync_writer flag joined the frozen policy VO — the
    # field, its initializer default, and the predicate are the whole delta.
    assert line_count("tools/declaration.rb") < 110, "declaration.rb must stay a frozen VO under 110 lines"
    assert line_count("tools/catalog.rb") < 140, "catalog.rb must stay a projection under 140 lines"
    assert line_count("prompt/tool_teachings.rb") < 90, "tool_teachings.rb must stay a keyed prose table under 90 lines"
  end

  private

  def lib_root
    File.expand_path("../../lib/rubik", __dir__)
  end

  def line_count(rel_path)
    File.readlines(File.join(lib_root, rel_path)).size
  end
end
