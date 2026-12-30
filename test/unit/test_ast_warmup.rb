# frozen_string_literal: true

require_relative "../test_helper"

class TestAstWarmup < Minitest::Test
  class WarmupHost
    include Rubik::REPL::AstWarmup

    attr_reader :runtime_manager, :context, :indexer_thread, :ast_graph, :context_index, :buffer_manager

    def initialize(context = nil)
      @context = context || Rubik::Runtime::Context.new
      @runtime_manager = Rubik::Runtime::Manager.new(@context)
      @indexer_stop_requested = false
      @indexer_thread = nil
      @ast_graph = Rubik::AST::Graph.new
      @context_index = Rubik::Context::Scanner.new(root_dir: Dir.pwd)
      @buffer_manager = nil
      @logger = nil
      @cache_store = nil
    end

    def debug_warn(msg)
      # no-op
    end
  end

  def setup
    @host = WarmupHost.new
  end

  def teardown
    @host&.stop_background_indexer
    @host&.context&.dispose unless @host&.context&.disposed?
  end

  def test_warm_ast_graph_async_starts_and_stops_cleanly
    @host.warm_ast_graph(async: true)
    thr = @host.indexer_thread

    refute_nil thr
    @host.stop_background_indexer

    refute thr.alive?, "Background indexer thread must be terminated after stop"
    assert_nil @host.indexer_thread, "@indexer_thread must be cleared after clean stop"
  end

  def test_repeated_warm_ast_graph_replaces_old_thread_without_leak
    @host.warm_ast_graph(async: true)
    first_thr = @host.indexer_thread

    @host.warm_ast_graph(async: true)
    second_thr = @host.indexer_thread

    refute_equal first_thr, second_thr
    refute first_thr.alive?, "Previous indexer thread must be stopped before starting a new one"

    @host.stop_background_indexer
    refute second_thr.alive?
  end

  def test_context_dispose_triggers_indexer_stop
    ctx = Rubik::Runtime::Context.new
    host = WarmupHost.new(ctx)

    host.warm_ast_graph(async: true)
    thr = host.indexer_thread
    refute_nil thr

    ctx.dispose

    refute thr.alive?, "Disposing context must cleanly stop and join the indexer thread"
  end

  def test_perform_warm_ast_graph_error_is_safely_rescued
    def @host.perform_warm_ast_graph(**)
      raise "simulated indexing error"
    end

    @host.warm_ast_graph(async: true)
    thr = @host.indexer_thread

    thr.join(1)
    refute thr.alive?, "Thread must exit cleanly even if perform_warm_ast_graph raises"
  end

  def test_timed_out_warmup_preserves_per_run_cancellation_and_blocks_concurrent_spawn
    started = Queue.new
    release = Queue.new
    observed_tokens = []
    run_count = 0

    @host.define_singleton_method(:perform_warm_ast_graph) do |stop_token: nil|
      run_count += 1
      started << true
      release.pop
      observed_tokens << stop_token[:requested]
    end
    @host.define_singleton_method(:join_indexer_safely) do |_timeout = nil|
      @indexer_thread&.alive? ? :timeout : :ok
    end
    @host.define_singleton_method(:join_indexer_thread) do |thread, _timeout = nil|
      thread&.alive? ? :timeout : :joined
    end

    first_thr = @host.warm_ast_graph(async: true)
    started.pop
    # Simulate a thread stuck in an uninterruptible native call that survives kill.
    first_thr.define_singleton_method(:kill) { self }

    second_thr = @host.warm_ast_graph(async: true)
    assert_same first_thr, second_thr, "must not spawn a concurrent warmup thread while previous is alive"
    assert_equal 1, run_count

    release << true
    first_thr.join(1)
    assert_equal [true], observed_tokens, "previous run's cancellation token must remain requested"
  end

  def test_stop_background_indexer_kills_stuck_thread_and_allows_subsequent_warmup
    started = Queue.new
    stuck_queue = Queue.new
    second_done = Queue.new
    run_count = 0

    @host.define_singleton_method(:perform_warm_ast_graph) do |stop_token: nil|
      run_count += 1
      if run_count == 1
        started << true
        stuck_queue.pop # ignores stop_token indefinitely
      else
        second_done << stop_token[:requested]
      end
    end
    @host.define_singleton_method(:join_indexer_safely) do |_timeout = nil|
      @indexer_thread&.alive? ? :timeout : :joined
    end

    first_thr = @host.warm_ast_graph(async: true)
    started.pop

    @host.stop_background_indexer

    refute first_thr.alive?, "stuck indexer thread must be terminated on cooperative join timeout"
    assert_nil @host.indexer_thread, "@indexer_thread must be cleared after escalation"
    assert_empty @host.instance_variable_get(:@indexer_runs), "@indexer_runs must be emptied after escalation"

    second_thr = @host.warm_ast_graph(async: true)
    refute_same first_thr, second_thr, "subsequent warmup must spawn a fresh indexer thread"
    assert_equal false, second_done.pop
    second_thr.join(1)
    refute second_thr.alive?
    assert_equal 2, run_count
  end

  def test_perform_warm_ast_graph_skips_cached_added_files_but_retries_failed_and_modified
    dir = Dir.mktmpdir("rubik_ast_warmup_test")
    home_dir = Dir.mktmpdir("rubik_ast_warmup_home")
    cached = File.join(dir, "cached.rb")
    fresh = File.join(dir, "fresh.rb")
    modified = File.join(dir, "modified.rb")
    failed = File.join(dir, "failed.rb")
    notes = File.join(dir, "README.md")
    File.binwrite(cached, "class Cached; end\n")
    File.binwrite(fresh, "class Fresh; end\n")
    File.binwrite(modified, "class Modified; end\n")
    File.binwrite(failed, "class Failed; end\n")
    File.binwrite(notes, "# notes\n")

    store = Rubik::AST::CacheStore.new(root_dir: dir, home_dir: home_dir)
    seed_graph = Rubik::AST::Graph.new
    seed_graph.index_file(cached)
    seed_graph.index_file(modified)
    seed_graph.save_to_cache(store)

    graph = Rubik::AST::Graph.new
    graph.load_from_cache(store)
    graph.index_file(failed)
    graph.instance_variable_get(:@extraction_status)[File.expand_path(failed)] = :failed

    indexed_calls = []
    original_index_file = graph.method(:index_file)
    graph.define_singleton_method(:index_file) do |path, *args|
      indexed_calls << File.basename(path)
      original_index_file.call(path, *args)
    end

    save_calls = 0
    original_save = graph.method(:save_to_cache)
    graph.define_singleton_method(:save_to_cache) do |s|
      save_calls += 1
      original_save.call(s)
    end

    host = WarmupHost.new
    buffer_mgr = Struct.new(:root_dir).new(dir)
    index = Rubik::Context::Index.new(root_dir: dir)
    host.instance_variable_set(:@ast_graph, graph)
    host.instance_variable_set(:@buffer_manager, buffer_mgr)
    host.instance_variable_set(:@context_index, index)
    host.instance_variable_set(:@cache_store, store)

    # First scan: cached & modified come from CacheStore (skipped); fresh is new; failed retries.
    host.perform_warm_ast_graph
    assert_equal ["failed.rb", "fresh.rb"], indexed_calls.sort
    assert_equal 1, save_calls

    # No-op warm-up with only unsupported README.md already present must not rewrite cache.
    indexed_calls.clear
    save_calls = 0
    host.perform_warm_ast_graph
    assert_empty indexed_calls
    assert_equal 0, save_calls

    # Subsequent scan: modifying a file places it in delta[:modified], which must always re-index.
    File.binwrite(modified, "class Modified; def added; end; end\n")
    host.perform_warm_ast_graph
    assert_equal ["modified.rb"], indexed_calls
    assert_equal 1, save_calls
  ensure
    host&.context&.dispose unless host&.context&.disposed?
    remove_temp_dir(dir) if dir
    remove_temp_dir(home_dir) if home_dir
  end
end
