# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/cli/doctor"
require "rubik/cli/grammars"

class TestDoctorCli < Minitest::Test
  FakeGrammarPack = Struct.new(:available_flag, :version_str, :cache_path, :cached_map, :timeout_default, :prefetch_results, keyword_init: true) do
    def available?
      available_flag
    end

    def version
      version_str
    end

    def cache_dir
      cache_path
    end

    def grammar_cached?(lang)
      cached_map.fetch(lang)
    end

    def download_timeout_seconds
      timeout_default || 300
    end

    def prefetch(lang, timeout_seconds:)
      @prefetch_calls ||= []
      @prefetch_calls << [lang, timeout_seconds]
      outcome = prefetch_results&.[](lang)
      raise outcome if outcome.is_a?(Exception)

      { language: lang, status: outcome || :downloaded }
    end

    def prefetch_calls
      @prefetch_calls || []
    end
  end

  def setup
    @dir = Dir.mktmpdir("rubik_doctor_test")
    @out = StringIO.new
  end

  def teardown
    remove_temp_dir(@dir)
  end

  def write_lockfile(version_line)
    path = File.join(@dir, "Gemfile.lock")
    File.binwrite(path, <<~LOCK)
      GEM
        remote: https://rubygems.org/
        specs:
          #{version_line}
          tree_sitter_language_pack (2.2.0-x86_64-linux)

      PLATFORMS
        ruby
    LOCK
    path
  end

  def test_lockfile_parse_gem_version_and_drift_states
    lock_path = write_lockfile("tree_sitter_language_pack (2.2.0)")
    assert_equal "2.2.0", Rubik::CLI::LockfileCheck.parse_gem_version(lock_path)
    assert_nil Rubik::CLI::LockfileCheck.parse_gem_version(File.join(@dir, "missing.lock"))

    ok = Rubik::CLI::LockfileCheck.check_drift(lockfile_path: lock_path, active_version: "2.2.0")
    assert_equal :ok, ok[:status]

    drift = Rubik::CLI::LockfileCheck.check_drift(lockfile_path: lock_path, active_version: "2.3.0")
    assert_equal :drift, drift[:status]
    assert_equal "2.2.0", drift[:locked_version]
    assert_equal "2.3.0", drift[:active_version]

    missing_lock = Rubik::CLI::LockfileCheck.check_drift(lockfile_path: nil, active_version: "2.2.0")
    assert_equal :no_lockfile, missing_lock[:status]

    unavail = Rubik::CLI::LockfileCheck.check_drift(lockfile_path: lock_path, active_version: nil)
    assert_equal :gem_unavailable, unavail[:status]
  end

  def test_detect_load_source_classifies_gem_and_checkout
    gem_src = Rubik::CLI::LockfileCheck.detect_load_source(rubik_file: "/usr/local/lib/ruby/gems/3.4.0/gems/rubik-1.0.0/lib/rubik.rb")
    assert_equal :gem, gem_src[:source]

    repo_root = File.expand_path("../..", __dir__)
    checkout_src = Rubik::CLI::LockfileCheck.detect_load_source(rubik_file: File.join(repo_root, "lib", "rubik.rb"))
    assert_equal :checkout, checkout_src[:source]
  end

  def test_doctor_help_exits_zero
    code = Rubik::CLI::Doctor.run(argv: ["--help"], output: @out, root_dir: @dir)
    assert_equal 0, code
    assert_includes @out.string, "Usage: rubik doctor"
  end

  def test_doctor_healthy_cached_state_exits_zero
    write_lockfile("tree_sitter_language_pack (2.2.0)")
    pack = FakeGrammarPack.new(
      available_flag: true,
      version_str: "2.2.0",
      cache_path: "/cache/v2.2.0/libs",
      cached_map: { "bash" => true, "powershell" => true }
    )

    code = Rubik::CLI::Doctor.run(
      argv: [],
      output: @out,
      root_dir: @dir,
      grammar_pack: pack,
      load_source: { source: :checkout, path: @dir }
    )

    assert_equal 0, code
    assert_includes @out.string, "Rubik #{Rubik::VERSION}"
    assert_includes @out.string, "Load source: checkout (#{@dir})"
    assert_includes @out.string, "Gemfile.lock match: [ok] 2.2.0"
    assert_includes @out.string, "/cache/v2.2.0/libs"
    assert_includes @out.string, "- bash: [ok] cached"
    assert_includes @out.string, "- powershell: [ok] cached"
  end

  def test_doctor_reports_drift_and_missing_grammars_with_exit_one
    write_lockfile("tree_sitter_language_pack (2.2.0)")
    pack = FakeGrammarPack.new(
      available_flag: true,
      version_str: "2.3.0",
      cache_path: "/cache/v2.3.0/libs",
      cached_map: { "bash" => false, "powershell" => true }
    )

    code = Rubik::CLI::Doctor.run(
      argv: [],
      output: @out,
      root_dir: @dir,
      grammar_pack: pack,
      load_source: { source: :gem, path: "/gems/rubik-1.0.0/lib/rubik.rb" }
    )

    assert_equal 1, code
    assert_includes @out.string, "[DRIFT] locked=2.2.0 active=2.3.0"
    assert_includes @out.string, "- bash: [MISSING] not cached"
    assert_includes @out.string, "- powershell: [ok] cached"
    assert_includes @out.string, "rubik grammars prefetch"
    assert_includes @out.string, "rake gem:install_local"
  end

  def test_doctor_unavailable_gem_exits_one
    pack = FakeGrammarPack.new(available_flag: false, version_str: nil, cache_path: nil, cached_map: {})

    code = Rubik::CLI::Doctor.run(argv: [], output: @out, root_dir: @dir, grammar_pack: pack)
    assert_equal 1, code
    assert_includes @out.string, "tree_sitter_language_pack: unavailable"
  end

  def test_grammars_prefetch_defaults_to_security_gate_grammars
    pack = FakeGrammarPack.new(
      available_flag: true,
      version_str: "2.2.0",
      cache_path: "/cache/v2.2.0/libs",
      cached_map: {},
      timeout_default: 300,
      prefetch_results: { "bash" => :cached, "powershell" => :downloaded }
    )

    code = Rubik::CLI::Grammars.run(argv: ["prefetch"], output: @out, grammar_pack: pack)
    assert_equal 0, code
    assert_equal [["bash", 300], ["powershell", 300]], pack.prefetch_calls
    assert_includes @out.string, "- bash: [ok] cached"
    assert_includes @out.string, "- powershell: [ok] downloaded"
  end

  def test_grammars_prefetch_honors_yaml_configured_timeout
    home_dir = File.join(@dir, "home")
    config_dir = File.join(home_dir, ".rubik")
    FileUtils.mkdir_p(config_dir)
    File.binwrite(File.join(config_dir, "config.yml"), "ast:\n  grammar_download_timeout_seconds: 540\n")

    pack = FakeGrammarPack.new(
      available_flag: true,
      version_str: "2.2.0",
      cache_path: "/cache/v2.2.0/libs",
      cached_map: {},
      timeout_default: 300,
      prefetch_results: { "bash" => :cached, "powershell" => :cached }
    )

    code = Rubik::CLI::Grammars.run(
      argv: ["prefetch"],
      output: @out,
      grammar_pack: pack,
      root_dir: @dir,
      home_dir: home_dir
    )
    assert_equal 0, code
    assert_equal [["bash", 540], ["powershell", 540]], pack.prefetch_calls
    assert_includes @out.string, "timeout: 540s"
  end

  def test_grammars_prefetch_custom_timeout_and_failure_exit_code
    pack = FakeGrammarPack.new(
      available_flag: true,
      version_str: "2.2.0",
      cache_path: "/cache/v2.2.0/libs",
      cached_map: {},
      timeout_default: 300,
      prefetch_results: { "python" => StandardError.new("network down") }
    )

    code = Rubik::CLI::Grammars.run(argv: ["prefetch", "--timeout", "120", "python"], output: @out, grammar_pack: pack)
    assert_equal 1, code
    assert_equal [["python", 120]], pack.prefetch_calls
    assert_includes @out.string, "[FAILED] StandardError: network down"
    assert_includes @out.string, "rubik doctor"
  end

  def test_grammars_prefetch_invalid_timeout_and_help
    assert_equal 0, Rubik::CLI::Grammars.run(argv: ["--help"], output: @out)
    assert_includes @out.string, "Usage: rubik grammars"

    out2 = StringIO.new
    assert_equal 1, Rubik::CLI::Grammars.run(argv: ["prefetch", "--timeout=0"], output: out2)
    assert_includes out2.string, "Invalid --timeout"
  end

  def test_grammars_status_reports_cached_and_missing
    pack_ok = FakeGrammarPack.new(
      available_flag: true,
      version_str: "2.2.0",
      cache_path: "/cache/v2.2.0/libs",
      cached_map: { "bash" => true, "powershell" => true }
    )
    assert_equal 0, Rubik::CLI::Grammars.run(argv: ["status"], output: @out, grammar_pack: pack_ok)

    out2 = StringIO.new
    pack_miss = FakeGrammarPack.new(
      available_flag: true,
      version_str: "2.2.0",
      cache_path: "/cache/v2.2.0/libs",
      cached_map: { "bash" => false, "powershell" => true }
    )
    assert_equal 1, Rubik::CLI::Grammars.run(argv: ["status"], output: out2, grammar_pack: pack_miss)
    assert_includes out2.string, "- bash: [MISSING] not cached"
  end
end
