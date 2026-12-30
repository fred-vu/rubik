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

  def test_grammar_cached_zero_network_probe
    cached_pack = Object.new
    cached_pack.define_singleton_method(:language_cache_only) { |lang| lang == "bash" ? :lang : nil }
    cached_pack.define_singleton_method(:language_with_deadline) { |*| raise "must not download during probe" }

    with_pack_handle(cached_pack) do
      assert_equal true, Rubik::AST::GrammarPack.grammar_cached?("bash")
      assert_equal false, Rubik::AST::GrammarPack.grammar_cached?("powershell")
    end

    cache_miss_error = Class.new(StandardError)
    raising_pack = Object.new
    raising_pack.define_singleton_method(:language_cache_only) { |lang| raise cache_miss_error, "Cache miss: '#{lang}'" }

    with_pack_handle(raising_pack) do
      assert_equal false, Rubik::AST::GrammarPack.grammar_cached?("bash")
    end

    legacy_pack = Object.new
    with_pack_handle(legacy_pack) do
      assert_equal false, Rubik::AST::GrammarPack.grammar_cached?("bash")
      assert_equal :unknown, Rubik::AST::GrammarPack.grammar_cache_state("bash")
    end
  end

  def test_cache_dir_reports_pack_cache_dir_or_nil
    pack_with_dir = Object.new
    pack_with_dir.define_singleton_method(:cache_dir) { "/tmp/ts-cache/v2.2.0/libs" }
    with_pack_handle(pack_with_dir) do
      assert_equal "/tmp/ts-cache/v2.2.0/libs", Rubik::AST::GrammarPack.cache_dir
    end

    pack_without_dir = Object.new
    with_pack_handle(pack_without_dir) do
      assert_nil Rubik::AST::GrammarPack.cache_dir
    end

    Rubik::AST::GrammarPack.stub(:default_pack, nil) do
      assert_nil Rubik::AST::GrammarPack.cache_dir
    end
  end

  def test_prefetch_skips_download_on_hit_and_uses_deadline_on_miss
    calls = []
    fake_pack = Object.new
    fake_pack.define_singleton_method(:language_cache_only) do |lang|
      calls << [:cache_only, lang]
      lang == "bash" ? :cached : nil
    end
    fake_pack.define_singleton_method(:language_with_deadline) do |lang, deadline|
      calls << [:deadline, lang, deadline]
      :downloaded
    end

    with_pack_handle(fake_pack) do
      assert_equal({ language: "bash", status: :cached }, Rubik::AST::GrammarPack.prefetch("bash", timeout_seconds: 120))
      assert_equal({ language: "powershell", status: :downloaded }, Rubik::AST::GrammarPack.prefetch("powershell", timeout_seconds: 120))
    end

    assert_equal [
      [:cache_only, "bash"],
      [:cache_only, "powershell"],
      [:deadline, "powershell", 120.0]
    ], calls
  end

  def test_parser_for_download_error_logs_version_and_remediation
    download_error_class = Class.new(StandardError) do
      def self.name
        "TreeSitterLanguagePack::DownloadError"
      end
    end

    warnings = []
    Rubik::AST::TreeSitterExtractor.clear_parsers!
    Rubik::AST::GrammarPack.stub(:parser, ->(_lang) { raise download_error_class, "network timeout" }) do
      Rubik::Log.stub(:warn, ->(_subsys, msg) { warnings << msg }) do
        assert_nil Rubik::AST::TreeSitterExtractor.parser_for("bash", cache_failure: false)
      end
    end

    assert_equal 1, warnings.size
    msg = warnings.first
    assert_includes msg, "DownloadError: network timeout"
    assert_includes msg, "rubik doctor"
    assert_includes msg, "rubik grammars prefetch"
    assert_includes msg, "tree_sitter_language_pack #{TreeSitterLanguagePack::VERSION}" if defined?(TreeSitterLanguagePack::VERSION)
  ensure
    Rubik::AST::TreeSitterExtractor.clear_parsers!
  end

  private

  def with_pack_handle(handle, &)
    Rubik::AST::GrammarPack.stub(:pack_handle, handle, &)
  end
end
