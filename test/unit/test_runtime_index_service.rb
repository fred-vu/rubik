# frozen_string_literal: true

require_relative "../test_helper"

class TestRuntimeIndexService < Minitest::Test
  def setup
    @ctx = Rubik::Runtime::Context.new
    @manager = Rubik::Runtime::Manager.new(@ctx)
    @temp_dir = Dir.mktmpdir("index_service_test")
    @index = Rubik::Context::Index.new(root_dir: @temp_dir)
  end

  def teardown
    FileUtils.remove_entry(@temp_dir) if File.directory?(@temp_dir)
    @ctx.dispose unless @ctx.disposed?
  end

  def make_marker_file(name = "Gemfile")
    FileUtils.touch(File.join(@temp_dir, name))
  end

  def make_ruby_file(rel, content = "# frozen_string_literal: true\ndef x; end\n")
    full = File.join(@temp_dir, rel)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  # ── register ───────────────────────────────────────────────────────

  def test_registers_index_into_context
    result = Rubik::Runtime::IndexService.register(@ctx, @index)

    assert_same @index, result
    assert_same @index, @ctx.get("context_index")
    # Canonical key only: the legacy "index" alias is not stored literally by
    # the service, but reads through the alias resolve to the canonical index
    # (Runtime::Context alias bridge, Rubik::Coeffects SSOT).
    refute @ctx.services.key?("index")
    assert_same @index, @ctx.get("index")
  end

  def test_registers_via_manager_and_reconciles
    Rubik::Runtime::IndexService.register(@manager, @index)

    assert_same @index, @manager.context.get("context_index")
  end

  def test_returns_index_when_context_unavailable
    result = Rubik::Runtime::IndexService.register(nil, @index)
    assert_same @index, result
  end

  # ── sync_roots ─────────────────────────────────────────────────────

  def test_sync_roots_updates_additional_roots_and_scans
    make_marker_file("Gemfile")
    sub_dir = File.join(@temp_dir, "lib")
    FileUtils.mkdir_p(sub_dir)
    FileUtils.touch(File.join(sub_dir, "core.rb"))

    Rubik::Runtime::IndexService.sync_roots(@ctx, @index, additional_roots: ["lib"])

    # additional_roots stores absolute paths
    expanded = @index.additional_roots.map { |r| File.expand_path(r) }
    assert_includes expanded, File.expand_path("lib", @temp_dir)
    assert @index.files.key?("Gemfile"), "should have scanned root files"
    assert @index.files.key?("lib/core.rb"), "should have scanned additional root files"
  end

  def test_sync_roots_does_nothing_with_nil_index
    result = Rubik::Runtime::IndexService.sync_roots(@ctx, nil, additional_roots: [])
    assert_nil result
  end

  def test_sync_roots_with_ast_graph_indexes_new_files
    make_ruby_file("test.rb", "module TestMod; end")

    graph = Rubik::AST::Graph.new

    Rubik::Runtime::IndexService.sync_roots(@ctx, @index,
                                            additional_roots: [],
                                            ast_graph: graph)

    assert graph.file_symbols.keys.any? { |k| k.to_s.end_with?("test.rb") },
           "test.rb should be indexed into the ast graph"
  end

  def test_sync_roots_skips_already_indexed_files_in_ast_graph
    make_ruby_file("dup.rb")
    make_ruby_file("retry.rb")
    graph = Rubik::AST::Graph.new
    graph.index_file(File.join(@temp_dir, "dup.rb"))
    graph.index_file(File.join(@temp_dir, "retry.rb"))
    retry_failed = true
    original_status = graph.method(:extraction_status)
    graph.define_singleton_method(:extraction_status) do |path|
      retry_failed && File.basename(path) == "retry.rb" ? :failed : original_status.call(path)
    end

    indexed_calls = []
    original_index_file = graph.method(:index_file)
    graph.define_singleton_method(:index_file) do |path, *args|
      indexed_calls << File.basename(path)
      original_index_file.call(path, *args)
    end

    save_calls = 0
    cache_stub = Object.new
    cache_stub.define_singleton_method(:save) { |*, **| save_calls += 1 }

    Rubik::Runtime::IndexService.sync_roots(@ctx, @index,
                                            additional_roots: [],
                                            ast_graph: graph,
                                            cache_store: cache_stub)

    assert_equal ["retry.rb"], indexed_calls
    assert_equal 1, save_calls

    # Second sync with everything clean must neither re-index nor rewrite cache.
    retry_failed = false
    indexed_calls.clear
    save_calls = 0
    Rubik::Runtime::IndexService.sync_roots(@ctx, @index,
                                            additional_roots: [],
                                            ast_graph: graph,
                                            cache_store: cache_stub)

    assert_empty indexed_calls
    assert_equal 0, save_calls
  end

  def test_sync_roots_saves_cache_when_cache_store_given
    make_ruby_file("cached.rb", "module Cache; end")
    cache_store = Rubik::AST::CacheStore.new(root_dir: @temp_dir)
    graph = Rubik::AST::Graph.new

    Rubik::Runtime::IndexService.sync_roots(@ctx, @index,
                                            additional_roots: [],
                                            ast_graph: graph,
                                            cache_store: cache_store)

    cache_file = cache_store.cache_path
    assert File.exist?(cache_file), "cache file should have been created"
  end

  def test_sync_roots_via_manager_reconciles
    make_marker_file("Gemfile")
    Rubik::Runtime::IndexService.register(@manager, @index)

    Rubik::Runtime::IndexService.sync_roots(@manager, @index,
                                            additional_roots: [])

    assert @index.files.key?("Gemfile")
  end

  def test_sync_roots_save_cache_error_suppressed
    make_ruby_file("err.rb", "def err; end")
    graph = Rubik::AST::Graph.new

    save_called = false
    failing_cache = Object.new
    failing_cache.define_singleton_method(:save) do |*, **|
      save_called = true
      raise "cache write failure"
    end

    # Should not raise
    Rubik::Runtime::IndexService.sync_roots(@ctx, @index,
                                            additional_roots: [],
                                            ast_graph: graph,
                                            cache_store: failing_cache)

    assert save_called, "failing_cache.save must be attempted so the rescue branch is exercised"
  end
end
