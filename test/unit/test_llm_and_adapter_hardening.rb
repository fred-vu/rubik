# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/llm/connection_pool"
require "rubik/llm/client"
require "rubik/llm/chunk_assembler"
require "rubik/llm/sse_parser"
require "rubik/llm/openai_compatible"
require "rubik/llm/anthropic"
require "rubik/llm/ollama"
require "rubik/adapter/base"
require "rubik/runtime/manager"
require "rubik/repl/lifecycle"

class TestLLMAndAdapterHardening < Minitest::Test
  def setup
    # Other test classes in the same worker share the global pool.
    Rubik::LLM::ConnectionPool.close_all
  end

  def teardown
    Rubik::LLM::ConnectionPool.close_all
  end

  def test_connection_pool_close_all_finishes_sessions_and_clears_state
    finished = []
    fake_http_ok = Object.new
    fake_http_ok.define_singleton_method(:started?) { true }
    fake_http_ok.define_singleton_method(:finish) { finished << :ok }
    fake_http_ok.define_singleton_method(:keep_alive_timeout=) { |_| nil }
    fake_http_ok.define_singleton_method(:start) { self }

    fake_http_err = Object.new
    fake_http_err.define_singleton_method(:started?) { true }
    fake_http_err.define_singleton_method(:finish) do
      finished << :err
      raise IOError, "already closed"
    end
    fake_http_err.define_singleton_method(:keep_alive_timeout=) { |_| nil }
    fake_http_err.define_singleton_method(:start) { self }

    created = [fake_http_ok, fake_http_err]
    Rubik::LLM::ConnectionPool.stub(:default_http, ->(_uri, **_kw) { created.shift }) do
      Rubik::LLM::ConnectionPool.with_connection(URI("https://one.example.test/v1"), timeout: 5, open_timeout: 5) { |_| :ok }
      Rubik::LLM::ConnectionPool.with_connection(URI("https://two.example.test/v1"), timeout: 5, open_timeout: 5) { |_| :ok }
    end

    Rubik::LLM::ConnectionPool.close_all

    assert_equal [:ok, :err], finished
    assert_empty Rubik::LLM::ConnectionPool.instance_variable_get(:@pool)
    assert_empty Rubik::LLM::ConnectionPool.instance_variable_get(:@pool_locks)
    assert_empty Rubik::LLM::ConnectionPool.instance_variable_get(:@pool_owners)
  end

  def test_connection_pool_drop_prunes_idle_lock_entry
    fake_http = Object.new
    started = false
    fake_http.define_singleton_method(:started?) { started }
    fake_http.define_singleton_method(:start) { started = true }
    fake_http.define_singleton_method(:finish) { started = false }
    fake_http.define_singleton_method(:keep_alive_timeout=) { |_| nil }

    uri = URI("https://ephemeral.example.test/v1")
    Rubik::LLM::ConnectionPool.stub(:default_http, ->(_u, **_kw) { fake_http }) do
      assert_raises(Net::ReadTimeout) do
        Rubik::LLM::ConnectionPool.with_connection(uri, timeout: 5, open_timeout: 5) do |_|
          raise Net::ReadTimeout, "read timeout"
        end
      end
    end

    assert_empty Rubik::LLM::ConnectionPool.instance_variable_get(:@pool)
    assert_empty Rubik::LLM::ConnectionPool.instance_variable_get(:@pool_locks)
    assert_empty Rubik::LLM::ConnectionPool.instance_variable_get(:@pool_lock_refs)
  end

  def test_connection_pool_preserves_lock_while_other_reference_is_active
    uri = URI("https://contended.example.test/v1")
    key = [uri.host, uri.port, true]
    held_lock = Rubik::LLM::ConnectionPool.send(:acquire_lock, key)
    begin
      fake_http = Object.new
      started = false
      fake_http.define_singleton_method(:started?) { started }
      fake_http.define_singleton_method(:start) { started = true }
      fake_http.define_singleton_method(:finish) { started = false }
      fake_http.define_singleton_method(:keep_alive_timeout=) { |_| nil }

      Rubik::LLM::ConnectionPool.stub(:default_http, ->(_u, **_kw) { fake_http }) do
        assert_raises(Net::ReadTimeout) do
          Rubik::LLM::ConnectionPool.with_connection(uri, timeout: 5, open_timeout: 5) do |_|
            raise Net::ReadTimeout, "read timeout"
          end
        end
      end

      assert_same held_lock, Rubik::LLM::ConnectionPool.instance_variable_get(:@pool_locks)[key],
                  "lock must not be pruned while another caller still holds a reference"
    ensure
      Rubik::LLM::ConnectionPool.send(:release_lock, key, held_lock)
    end

    assert_empty Rubik::LLM::ConnectionPool.instance_variable_get(:@pool_locks)
    assert_empty Rubik::LLM::ConnectionPool.instance_variable_get(:@pool_lock_refs)
  end

  def test_lifecycle_wire_runtime_context_disposes_connection_pool
    manager = Rubik::Runtime::Manager.new
    host = Object.new
    host.extend(Rubik::REPL::Lifecycle)
    host.instance_variable_set(:@runtime_manager, manager)

    parts = Struct.new(:guard).new(nil)
    closed = false
    Rubik::REPL::ServiceCatalog.stub(:wire_rows, ->(_shell, _parts) { [] }) do
      host.wire_runtime_context(parts)
    end

    Rubik::LLM::ConnectionPool.stub(:close_all, -> { closed = true }) do
      manager.context.dispose
    end

    assert closed, "disposing runtime context must invoke ConnectionPool.close_all"
  end

  def test_parse_and_validate_uri_rejects_hostless_http_urls
    ["http:///v1/chat", "https://", "http://", "https:///messages"].each do |bad_url|
      err = assert_raises(Rubik::LLM::ClientError, "expected #{bad_url} to be rejected") do
        Rubik::LLM::HTTPClient.parse_and_validate_uri(bad_url)
      end
      assert_includes err.message, "Invalid endpoint URL"
    end

    uri = Rubik::LLM::HTTPClient.parse_and_validate_uri("http://localhost:11434/api/chat")
    assert_equal "localhost", uri.host
  end

  def test_rubik_debug_falsy_strings_still_redact_and_truncate_error_body
    secret = "sk-#{'b' * 30}"
    body = "error api_key=#{secret} #{'x' * 600}"
    snapshot = snapshot_env("RUBIK_DEBUG")

    ["0", "false", "FALSE", "", "   "].each do |val|
      ENV["RUBIK_DEBUG"] = val
      detail = Rubik::LLM::HTTPClient.error_body_detail(body)
      refute_includes detail, secret, "RUBIK_DEBUG=#{val.inspect} must not disable redaction"
      assert_includes detail, "truncated", "RUBIK_DEBUG=#{val.inspect} must still truncate"
    end

    ENV["RUBIK_DEBUG"] = "1"
    full = Rubik::LLM::HTTPClient.error_body_detail(body)
    assert_includes full, secret
    refute_includes full, "truncated"
  ensure
    restore_env(snapshot)
  end

  def test_transport_rescue_redacts_userinfo_in_exception_messages
    failing_http = Object.new
    failing_http.define_singleton_method(:request) do |_req, &_blk|
      raise Errno::ECONNREFUSED, "Failed to open TCP connection to https://alice:s3cr3t@proxy.example.test:443"
    end

    err = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.post_json(
        "https://api.example.test/v1/chat",
        payload: {},
        max_retries: 0,
        http_factory: ->(_uri) { failing_http }
      )
    end
    refute_includes err.message, "alice:s3cr3t@"
    assert_includes err.message, "[REDACTED]@"

    stream_err = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.post_stream_json(
        "https://api.example.test/v1/chat",
        payload: {},
        max_retries: 0,
        http_factory: ->(_uri) { failing_http }
      ) { |_e| nil }
    end
    refute_includes stream_err.message, "alice:s3cr3t@"
    assert_includes stream_err.message, "[REDACTED]@"
  end

  def test_chunk_assembler_appends_many_tool_call_argument_deltas_mutably
    assembler = Rubik::LLM::Chunk::Assembler.new
    assembler.push(Rubik::LLM::Chunk.new(tool_use_delta: { index: 0, id: "call_1", name: "write_file", arguments_delta: '{"content":"' }))
    500.times do
      assembler.push(Rubik::LLM::Chunk.new(tool_use_delta: { index: 0, arguments_delta: "ab" }))
    end
    assembler.push(Rubik::LLM::Chunk.new(tool_use_delta: { index: 0, arguments_delta: '"}' }))

    response = assembler.finish(streamed: true)
    assert_equal 1, response.tool_calls.size
    assert_equal "ab" * 500, response.tool_calls.first["args"]["content"]
  end

  def test_sse_parser_cursor_drains_multiple_events_and_keeps_partial_tail
    parser = Rubik::LLM::SSEParser.new
    events = parser.feed("data: one\n\ndata: two\n\ndata: thr")
    assert_equal [{ type: "message", data: "one" }, { type: "message", data: "two" }], events

    more = parser.feed("ee\n\n")
    assert_equal [{ type: "message", data: "three" }], more

    ndjson = Rubik::LLM::SSEParser.new(terminator: Rubik::LLM::SSEParser::NDJSON_TERMINATOR)
    lines = ndjson.feed("{\"a\":1}\n{\"a\":2}\n{\"a\":")
    assert_equal [{ type: "message", data: '{"a":1}' }, { type: "message", data: '{"a":2}' }], lines
    assert_equal [{ type: "message", data: '{"a":3}' }], ndjson.feed("3}\n")
  end

  def test_adapter_custom_commands_tolerate_literal_percent_signs
    adapter = Rubik::Adapter::BaseAdapter.new("ruby", "ruby")
    adapter.custom_format_cmd = "rubocop --format=%Y %s"

    assert_equal "pytest --cov-report=term:%d spec/foo.rb",
                 adapter.targeted_test_cmd("pytest --cov-report=term:%d %s", "spec/foo.rb")
    assert_equal "rubocop --format=%Y lib/foo.rb",
                 adapter.resolve_format_cmd("lib/foo.rb")
  end

  def test_provider_headers_normalize_symbol_keys_from_opts_headers
    openai = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "openai",
      endpoint: "https://api.example.test/v1/chat/completions",
      api_key: "default-key",
      headers: { "X-Title" => "Rubik" }
    )
    openai_headers = openai.send(:build_headers, headers: { "X-Title": "Override", Authorization: "Bearer custom" })
    assert_equal "Override", openai_headers["X-Title"]
    assert_equal "Bearer custom", openai_headers["Authorization"]
    assert openai_headers.keys.all?(String)

    anthropic = Rubik::LLM::AnthropicProvider.new(api_key: "ant-key", headers: { "x-custom" => "base" })
    ant_headers = anthropic.send(:request_prep).send(:build_headers, "ant-key", { headers: { "x-custom": "override", "x-extra": 42 } })
    assert_equal "override", ant_headers["x-custom"]
    assert_equal "42", ant_headers["x-extra"]
    assert ant_headers.keys.all?(String)

    ollama = Rubik::LLM::OllamaProvider.new(headers: { "X-Tag" => "base" })
    ollama_headers = ollama.send(:build_request_headers, { headers: { "X-Tag": "override", "X-Num": 7 } })
    assert_equal "override", ollama_headers["X-Tag"]
    assert_equal "7", ollama_headers["X-Num"]
    assert ollama_headers.keys.all?(String)
  end
end
