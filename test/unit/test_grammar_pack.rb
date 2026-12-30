# frozen_string_literal: true

require_relative "../test_helper"

class TestGrammarPack < Minitest::Test
  def setup
    @previous_timeout = Rubik::AST::GrammarPack.configured_download_timeout_seconds
    @env_snapshot = snapshot_env("RUBIK_AST_GRAMMAR_DOWNLOAD_TIMEOUT_SECONDS")
    ENV.delete("RUBIK_AST_GRAMMAR_DOWNLOAD_TIMEOUT_SECONDS")
    Rubik::AST::GrammarPack.download_timeout_seconds = nil
    Rubik::AST::GrammarPack.reset!
  end

  def teardown
    Rubik::AST::GrammarPack.download_timeout_seconds = @previous_timeout
    Rubik::AST::GrammarPack.reset!
    restore_env(@env_snapshot)
  end

  def test_cache_hit_fast_path_skips_language_with_deadline
    calls = []
    fake_parser = Object.new
    fake_pack = Object.new
    fake_pack.define_singleton_method(:language_cache_only) do |lang|
      calls << [:language_cache_only, lang]
      :cached_language
    end
    fake_pack.define_singleton_method(:language_with_deadline) do |lang, deadline|
      calls << [:language_with_deadline, lang, deadline]
      raise "language_with_deadline must not be called on cache hit"
    end
    fake_pack.define_singleton_method(:parser) do |lang|
      calls << [:parser, lang]
      fake_parser
    end

    with_pack_handle(fake_pack) do
      assert_same fake_parser, Rubik::AST::GrammarPack.parser("bash")
    end

    assert_equal [[:language_cache_only, "bash"], [:parser, "bash"]], calls
  end

  def test_cache_miss_returning_nil_acquires_with_default_deadline_then_builds_parser
    calls = []
    fake_parser = Object.new
    fake_pack = Object.new
    fake_pack.define_singleton_method(:language_cache_only) do |lang|
      calls << [:language_cache_only, lang]
      nil
    end
    fake_pack.define_singleton_method(:language_with_deadline) do |lang, deadline|
      calls << [:language_with_deadline, lang, deadline]
      :downloaded_language
    end
    fake_pack.define_singleton_method(:parser) do |lang|
      calls << [:parser, lang]
      fake_parser
    end

    with_pack_handle(fake_pack) do
      assert_same fake_parser, Rubik::AST::GrammarPack.parser("bash")
    end

    assert_equal [
      [:language_cache_only, "bash"],
      [:language_with_deadline, "bash", 300.0],
      [:parser, "bash"]
    ], calls
  end

  def test_cache_miss_raising_error_acquires_with_configured_deadline
    calls = []
    fake_parser = Object.new
    fake_pack = Object.new
    cache_miss_class = Class.new(StandardError)
    stub_const_name = cache_miss_class
    fake_pack.define_singleton_method(:language_cache_only) do |lang|
      calls << [:language_cache_only, lang]
      raise stub_const_name, "Cache miss: language '#{lang}' is not present in the parser cache"
    end
    fake_pack.define_singleton_method(:language_with_deadline) do |lang, deadline|
      calls << [:language_with_deadline, lang, deadline]
      :downloaded_language
    end
    fake_pack.define_singleton_method(:parser) do |lang|
      calls << [:parser, lang]
      fake_parser
    end

    Rubik::AST::GrammarPack.download_timeout_seconds = 480
    with_pack_handle(fake_pack) do
      assert_same fake_parser, Rubik::AST::GrammarPack.parser("powershell")
    end

    assert_equal [
      [:language_cache_only, "powershell"],
      [:language_with_deadline, "powershell", 480.0],
      [:parser, "powershell"]
    ], calls
  end

  def test_non_cache_miss_error_propagates_without_download_attempt
    calls = []
    not_found_error = Class.new(StandardError)
    fake_pack = Object.new
    fake_pack.define_singleton_method(:language_cache_only) do |lang|
      calls << [:language_cache_only, lang]
      raise not_found_error, "Language '#{lang}' not found"
    end
    fake_pack.define_singleton_method(:language_with_deadline) do |lang, deadline|
      calls << [:language_with_deadline, lang, deadline]
      raise "must not attempt download for unknown language"
    end
    fake_pack.define_singleton_method(:parser) do |lang|
      calls << [:parser, lang]
      raise "must not build parser after non-cache-miss failure"
    end

    with_pack_handle(fake_pack) do
      assert_raises(not_found_error) { Rubik::AST::GrammarPack.parser("unknown_lang") }
    end

    assert_equal [[:language_cache_only, "unknown_lang"]], calls
  end

  def test_legacy_pack_without_cache_or_deadline_methods_calls_parser_directly
    calls = []
    fake_parser = Object.new
    legacy_pack = Object.new
    legacy_pack.define_singleton_method(:parser) do |lang|
      calls << [:parser, lang]
      fake_parser
    end

    with_pack_handle(legacy_pack) do
      assert_same fake_parser, Rubik::AST::GrammarPack.parser("ruby")
    end

    assert_equal [[:parser, "ruby"]], calls
  end

  def test_pack_with_cache_only_and_no_deadline_falls_through_to_parser_on_miss
    calls = []
    fake_parser = Object.new
    partial_pack = Object.new
    partial_pack.define_singleton_method(:language_cache_only) do |lang|
      calls << [:language_cache_only, lang]
      nil
    end
    partial_pack.define_singleton_method(:parser) do |lang|
      calls << [:parser, lang]
      fake_parser
    end

    with_pack_handle(partial_pack) do
      assert_same fake_parser, Rubik::AST::GrammarPack.parser("go")
    end

    assert_equal [[:language_cache_only, "go"], [:parser, "go"]], calls
  end

  def test_pack_with_deadline_only_calls_deadline_then_parser
    calls = []
    fake_parser = Object.new
    deadline_only_pack = Object.new
    deadline_only_pack.define_singleton_method(:language_with_deadline) do |lang, deadline|
      calls << [:language_with_deadline, lang, deadline]
      :acquired
    end
    deadline_only_pack.define_singleton_method(:parser) do |lang|
      calls << [:parser, lang]
      fake_parser
    end

    ENV["RUBIK_AST_GRAMMAR_DOWNLOAD_TIMEOUT_SECONDS"] = "420"
    with_pack_handle(deadline_only_pack) do
      assert_same fake_parser, Rubik::AST::GrammarPack.parser("rust")
    end

    assert_equal [
      [:language_with_deadline, "rust", 420.0],
      [:parser, "rust"]
    ], calls
  end

  def test_download_timeout_seconds_respects_env_and_ignores_invalid_values
    assert_equal 300, Rubik::AST::GrammarPack.download_timeout_seconds

    ENV["RUBIK_AST_GRAMMAR_DOWNLOAD_TIMEOUT_SECONDS"] = "180"
    assert_equal 180, Rubik::AST::GrammarPack.download_timeout_seconds

    ENV["RUBIK_AST_GRAMMAR_DOWNLOAD_TIMEOUT_SECONDS"] = "0"
    assert_equal 300, Rubik::AST::GrammarPack.download_timeout_seconds

    ENV["RUBIK_AST_GRAMMAR_DOWNLOAD_TIMEOUT_SECONDS"] = "not-a-number"
    assert_equal 300, Rubik::AST::GrammarPack.download_timeout_seconds

    Rubik::AST::GrammarPack.download_timeout_seconds = 600
    assert_equal 600, Rubik::AST::GrammarPack.download_timeout_seconds

    Rubik::AST::GrammarPack.download_timeout_seconds = -5
    assert_equal 300, Rubik::AST::GrammarPack.download_timeout_seconds
  end

  def test_config_wiring_updates_grammar_download_timeout_live
    dir = Dir.mktmpdir("rubik_grammar_timeout_wiring")
    home = Dir.mktmpdir("rubik_grammar_timeout_home")
    config = Rubik::Config.new(root_dir: dir, home_dir: home)
    assert_equal 300, config.fetch("ast.grammar_download_timeout_seconds")

    shell = Struct.new(:config).new(config)
    cleanups = Rubik::REPL::ConfigWiring.wire(shell)
    begin
      config.set("ast.grammar_download_timeout_seconds", 660, persist: false)
      assert_equal 660, Rubik::AST::GrammarPack.download_timeout_seconds
    ensure
      cleanups.each(&:call)
    end
  ensure
    remove_temp_dir(dir) if dir
    remove_temp_dir(home) if home
  end

  def test_cache_miss_error_constant_from_real_gem_triggers_deadline_path
    skip "tree-sitter unavailable" unless Rubik::AST::GrammarPack.available?
    skip "CacheMissError unavailable in this gem version" unless defined?(TreeSitterLanguagePack::CacheMissError)

    calls = []
    fake_parser = Object.new
    fake_pack = Object.new
    fake_pack.define_singleton_method(:language_cache_only) do |lang|
      calls << [:language_cache_only, lang]
      raise TreeSitterLanguagePack::CacheMissError, "cache miss for #{lang}"
    end
    fake_pack.define_singleton_method(:language_with_deadline) do |lang, deadline|
      calls << [:language_with_deadline, lang, deadline]
      :acquired
    end
    fake_pack.define_singleton_method(:parser) do |lang|
      calls << [:parser, lang]
      fake_parser
    end

    Rubik::AST::GrammarPack.download_timeout_seconds = 240
    with_pack_handle(fake_pack) do
      assert_same fake_parser, Rubik::AST::GrammarPack.parser("bash")
    end

    assert_equal [
      [:language_cache_only, "bash"],
      [:language_with_deadline, "bash", 240.0],
      [:parser, "bash"]
    ], calls
  end

  private

  def with_pack_handle(handle, &)
    Rubik::AST::GrammarPack.stub(:pack_handle, handle, &)
  end
end
