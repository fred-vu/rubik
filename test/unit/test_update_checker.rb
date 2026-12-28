# frozen_string_literal: true

require_relative "../test_helper"

class TestUpdateChecker < Minitest::Test
  def setup
    @tmp_dir = Dir.mktmpdir("rubik_update_checker")
    @cache_path = File.join(@tmp_dir, "update_check.json")
  end

  def teardown
    remove_temp_dir(@tmp_dir)
  end

  def test_reports_update_when_remote_version_is_newer
    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: ->(_uri) { '{"version":"0.23.0"}' }
    )

    result = checker.check
    assert result.update_available
    assert_equal "0.23.0", result.latest
    assert_equal "0.22.0", result.current
    refute result.cached
    assert_includes checker.notice_line(result), "0.23.0"
    assert_includes checker.notice_line(result), "gem update rubik"
  end

  def test_reports_no_update_when_already_latest
    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: ->(_uri) { '{"version":"0.22.0"}' }
    )

    result = checker.check
    refute result.update_available
    assert_nil checker.notice_line(result)
  end

  def test_uses_fresh_cache_without_http_call
    now = Time.at(1_700_000_000)
    calls = 0
    factory = lambda do |_uri|
      calls += 1
      '{"version":"0.24.0"}'
    end

    first = Rubik::UpdateChecker.new(current_version: "0.22.0", cache_path: @cache_path, http_factory: factory, now: -> { now }).check
    second = Rubik::UpdateChecker.new(current_version: "0.22.0", cache_path: @cache_path, http_factory: factory, now: -> { now + 60 }).check

    assert_equal 1, calls
    refute first.cached
    assert second.cached
    assert second.update_available
    assert_equal "0.24.0", second.latest
  end

  def test_refetches_when_cache_is_expired
    now = Time.at(1_700_000_000)
    calls = 0
    factory = lambda do |_uri|
      calls += 1
      '{"version":"0.25.0"}'
    end

    Rubik::UpdateChecker.new(current_version: "0.22.0", cache_path: @cache_path, ttl: 60, http_factory: factory, now: -> { now }).check
    second = Rubik::UpdateChecker.new(current_version: "0.22.0", cache_path: @cache_path, ttl: 60, http_factory: factory, now: -> { now + 120 }).check

    assert_equal 2, calls
    refute second.cached
  end

  def test_fails_silently_on_network_error
    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: ->(_uri) { raise SocketError, "offline" }
    )

    assert_nil checker.check
    assert_nil checker.notice_line
  end

  def test_config_default_is_enabled_and_boolean_typed
    config = Rubik::Config.new(root_dir: @tmp_dir)
    assert_equal true, Rubik::Config.get(config, "update_check.enabled")
    assert_equal({ type: :boolean }, Rubik::Config::Schema.spec_for("update_check.enabled"))
  end

  def test_lifecycle_maybe_check_for_updates_respects_config_knob
    output = StringIO.new
    config = Rubik::Config.new(root_dir: @tmp_dir)
    config.set("update_check.enabled", false)

    host = Object.new
    host.extend(Rubik::REPL::Lifecycle)
    host.instance_variable_set(:@config, config)
    host.instance_variable_set(:@output, output)

    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: ->(_uri) { '{"version":"0.99.0"}' }
    )

    assert_nil host.maybe_check_for_updates!(checker: checker)
    assert_empty output.string
  end

  def test_lifecycle_maybe_check_for_updates_prints_notice_when_enabled
    output = StringIO.new
    config = Rubik::Config.new(root_dir: @tmp_dir)

    host = Object.new
    host.extend(Rubik::REPL::Lifecycle)
    host.instance_variable_set(:@config, config)
    host.instance_variable_set(:@output, output)

    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: ->(_uri) { '{"version":"0.99.0"}' }
    )

    thread = host.maybe_check_for_updates!(checker: checker)
    thread&.join(2)
    assert_includes output.string, "Update available: rubik 0.99.0 (current: 0.22.0)"
  end

  def test_ignores_corrupt_and_non_hash_cache_files
    now = Time.at(1_700_000_000)

    ["[]", "{not valid json"].each do |bad_cache|
      File.write(@cache_path, bad_cache)
      calls = 0
      checker = Rubik::UpdateChecker.new(
        current_version: "0.22.0",
        cache_path: @cache_path,
        http_factory: lambda do |_uri|
          calls += 1
          '{"version":"0.26.0"}'
        end,
        now: -> { now }
      )

      result = checker.check
      assert_equal 1, calls
      refute result.cached
      assert_equal "0.26.0", result.latest
    end
  end

  def test_rejects_malformed_or_invalid_remote_versions_without_caching
    ["[]", '{"version":"not-a-version"}', "{\"version\":\"0.23.0\\n\"}"].each do |body|
      FileUtils.rm_f(@cache_path)
      checker = Rubik::UpdateChecker.new(
        current_version: "0.22.0",
        cache_path: @cache_path,
        http_factory: ->(_uri) { body }
      )

      assert_nil checker.check
      refute File.exist?(@cache_path)
    end
  end

  def test_strips_whitespace_from_valid_remote_version
    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: ->(_uri) { '{"version":"  0.27.0  "}' }
    )

    result = checker.check
    assert result.update_available
    assert_equal "0.27.0", result.latest
    assert_equal "0.27.0", JSON.parse(File.read(@cache_path))["latest_version"]
  end

  def test_invalidates_cache_with_future_timestamp
    now = Time.at(1_700_000_000)
    File.write(@cache_path, JSON.generate({ "checked_at" => (now + 3600).to_i, "latest_version" => "0.99.0" }))

    calls = 0
    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: lambda do |_uri|
        calls += 1
        '{"version":"0.28.0"}'
      end,
      now: -> { now }
    )

    result = checker.check
    assert_equal 1, calls
    refute result.cached
    assert_equal "0.28.0", result.latest
  end

  def test_lifecycle_maybe_check_for_updates_registers_dispose_and_suppresses_callback
    output = StringIO.new
    config = Rubik::Config.new(root_dir: @tmp_dir)
    ctx = Rubik::Runtime::Context.new
    runtime_manager = Struct.new(:context).new(ctx)

    gate = Queue.new
    started = Queue.new
    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: lambda do |_uri|
        started << true
        gate.pop
        '{"version":"0.99.0"}'
      end
    )

    host = Object.new
    host.extend(Rubik::REPL::Lifecycle)
    host.instance_variable_set(:@config, config)
    host.instance_variable_set(:@output, output)
    host.instance_variable_set(:@runtime_manager, runtime_manager)

    thread = host.maybe_check_for_updates!(checker: checker)
    started.pop
    ctx.dispose
    gate << true
    thread.join(1)

    assert_empty output.string
    refute thread.alive?
  end

  def test_check_async_isolates_callback_errors
    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: ->(_uri) { '{"version":"0.99.0"}' }
    )

    thread = checker.check_async { |_result| raise "boom" }
    assert_silent { thread.join(2) }
    refute thread.alive?
  end

  def test_lifecycle_maybe_check_for_updates_handles_nil_thread_without_crashing_on_dispose
    output = StringIO.new
    config = Rubik::Config.new(root_dir: @tmp_dir)
    ctx = Rubik::Runtime::Context.new
    runtime_manager = Struct.new(:context).new(ctx)

    nil_checker = Object.new
    nil_checker.define_singleton_method(:check_async) { nil }

    host = Object.new
    host.extend(Rubik::REPL::Lifecycle)
    host.instance_variable_set(:@config, config)
    host.instance_variable_set(:@output, output)
    host.instance_variable_set(:@runtime_manager, runtime_manager)

    assert_nil host.maybe_check_for_updates!(checker: nil_checker)
    assert_equal 0, ctx.disposable_count
    ctx.dispose
  end

  def test_check_async_with_ctx_cancels_thread_and_suppresses_callback_on_dispose
    started = Queue.new
    gate = Queue.new
    callback_called = false
    ctx = Rubik::Runtime::Context.new

    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: lambda do |_uri|
        started << true
        gate.pop
        '{"version":"0.99.0"}'
      end
    )

    thread = checker.check_async(ctx: ctx) { |_result| callback_called = true }
    assert_equal 1, ctx.disposable_count
    started.pop
    ctx.dispose
    gate << true
    thread.join(1)

    refute callback_called
    refute thread.alive?
  end

  def test_check_async_skips_spawn_when_ctx_already_disposed
    fetched = false
    callback_called = false
    ctx = Rubik::Runtime::Context.new
    ctx.dispose

    checker = Rubik::UpdateChecker.new(
      current_version: "0.22.0",
      cache_path: @cache_path,
      http_factory: lambda do |_uri|
        fetched = true
        '{"version":"0.99.0"}'
      end
    )

    thread = checker.check_async(ctx: ctx) { |_result| callback_called = true }

    assert_nil thread
    refute fetched
    refute callback_called
  end
end
