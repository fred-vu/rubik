# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require_relative "version"
require_relative "platform"

module Rubik
  # Lightweight, non-blocking update checker against RubyGems.
  # Caches the latest version for 24 hours under ~/.rubik/update_check.json
  # and fails silently on network, timeout, or filesystem errors.
  class UpdateChecker
    RUBYGEMS_URL = "https://rubygems.org/api/v1/versions/rubik/latest.json"
    CACHE_TTL = 86_400 # 24 hours
    OPEN_TIMEOUT = 2
    READ_TIMEOUT = 2

    Result = Data.define(:current, :latest, :update_available, :cached)

    def self.default_cache_path
      File.join(Rubik::Platform.home_dir, ".rubik", "update_check.json")
    end

    def initialize(current_version: Rubik::VERSION, cache_path: nil, ttl: CACHE_TTL,
                   http_factory: nil, now: -> { Time.now })
      @current_version = current_version.to_s
      @cache_path = cache_path || self.class.default_cache_path
      @ttl = ttl
      @http_factory = http_factory || method(:default_http_get)
      @now = now
    end

    def check
      cached = read_fresh_cache
      return build_result(cached, cached: true) if cached

      latest = fetch_latest_version
      return nil unless latest

      write_cache(latest)
      build_result(latest, cached: false)
    rescue StandardError => e
      Rubik::Platform.debug_warn("UpdateChecker failed: #{e.class}: #{e.message}")
      nil
    end

    def notice_line(result = check)
      return nil unless result&.update_available

      "Update available: rubik #{result.latest} (current: #{result.current}) — run 'gem update rubik'"
    end

    def check_async(ctx: nil, &on_update)
      return nil if ctx.respond_to?(:disposed?) && ctx.disposed?

      disposed = false
      thread = Thread.new do
        result = check
        on_update.call(result) if !disposed && result&.update_available && on_update
      rescue StandardError => e
        Rubik::Platform.debug_warn("UpdateChecker async failed: #{e.class}: #{e.message}")
      end
      if ctx.respond_to?(:on_dispose)
        ctx.on_dispose do
          disposed = true
          thread.kill if thread.alive?
          thread.join(0.5)
        end
      end
      thread
    end

    private

    def build_result(latest, cached:)
      return nil unless Gem::Version.correct?(latest) && Gem::Version.correct?(@current_version)

      available = Gem::Version.new(latest) > Gem::Version.new(@current_version)
      Result.new(current: @current_version, latest: latest, update_available: available, cached: cached)
    end

    def read_fresh_cache
      return nil unless File.file?(@cache_path)

      data = JSON.parse(File.read(@cache_path))
      return nil unless data.is_a?(Hash)

      checked_at = data["checked_at"]
      latest = valid_version(data["latest_version"])
      return nil unless checked_at.is_a?(Numeric) && latest

      elapsed = @now.call.to_f - checked_at
      return nil if elapsed.negative? || elapsed > @ttl

      latest
    rescue StandardError
      nil
    end

    def write_cache(latest)
      payload = JSON.generate({ "checked_at" => @now.call.to_i, "latest_version" => latest })
      Rubik::Platform.atomic_write(@cache_path, payload)
    rescue StandardError => e
      Rubik::Platform.debug_warn("UpdateChecker cache write failed: #{e.class}: #{e.message}")
    end

    def fetch_latest_version
      body = @http_factory.call(URI.parse(RUBYGEMS_URL))
      return nil unless body.is_a?(String) && !body.empty?

      data = JSON.parse(body)
      return nil unless data.is_a?(Hash)

      valid_version(data["version"])
    end

    def valid_version(raw)
      return nil unless raw.is_a?(String)
      return nil if raw.match?(/[\x00-\x1f\x7f]/)

      version = raw.strip
      return nil if version.empty? || !Gem::Version.correct?(version)

      version
    end

    def default_http_get(uri)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == "https")
      http.open_timeout = OPEN_TIMEOUT
      http.read_timeout = READ_TIMEOUT
      response = http.get(uri.request_uri, { "User-Agent" => "rubik/#{@current_version}" })
      response.is_a?(Net::HTTPSuccess) ? response.body : nil
    end
  end
end
