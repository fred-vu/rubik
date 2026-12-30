# frozen_string_literal: true

module Rubik
  module AST
    # Single resolution point for the tree_sitter_language_pack API surface
    # (issue #871): the 2.x line removed the process-global `get_parser` in
    # favor of an opaque `Pack` handle built via `pack_with_config`. Every
    # grammar-pack call site (the AST extractor plus the security classifier
    # parsers, which route through TreeSitterExtractor.parser_for) resolves
    # here so the API decision lives in exactly one place.
    #
    # The gem (and transitive sorbet-runtime) is required lazily on first
    # availability check or parser request so CLI/REPL boot does not pay its
    # require cost (#1301).
    #
    # `parser` hands out a fresh parser instance per call on 2.x, so
    # instance memoization stays the callers' job (thread-locals); only the
    # opaque handle itself is cached here, mutex-guarded and resettable.
    module GrammarPack
      DEFAULT_DOWNLOAD_TIMEOUT_SECONDS = 300
      DOWNLOAD_TIMEOUT_ENV_KEY = "RUBIK_AST_GRAMMAR_DOWNLOAD_TIMEOUT_SECONDS"
      SECURITY_GATE_GRAMMARS = ["bash", "powershell"].freeze

      @mutex = Mutex.new
      @pack_handle = nil
      @download_timeout_seconds = nil
      @load_mutex = Mutex.new
      @load_attempted = false
      @load_available = false

      class << self
        # Accept either API generation; the injectable `pack` lets tests pin
        # the contract with doubles exposing only one of the two methods.
        def available?(pack = default_pack)
          !pack.nil? && (pack.respond_to?(:pack_with_config) || pack.respond_to?(:get_parser))
        end

        def parser(lang_name)
          handle = pack_handle
          ensure_language_available(handle, lang_name)
          handle.parser(lang_name)
        end

        # Zero-network local cache probe (#1329). Returns true when cached,
        # false on cache miss or when the pack lacks `language_cache_only`.
        def grammar_cached?(lang_name)
          grammar_cache_state(lang_name) == :cached
        end

        # Tri-state zero-network cache probe (#1329): :cached, :missing, or
        # :unknown (when the underlying pack lacks `language_cache_only`).
        def grammar_cache_state(lang_name)
          handle = pack_handle
          return :unknown unless handle.respond_to?(:language_cache_only)

          cached_language?(handle, lang_name) ? :cached : :missing
        end

        # Resolved grammar cache directory reported by tree_sitter_language_pack 2.x,
        # or nil when unavailable.
        def cache_dir
          return nil if default_pack.nil?

          handle = pack_handle
          handle.respond_to?(:cache_dir) ? handle.cache_dir : nil
        end

        def version
          load_gem
          defined?(TreeSitterLanguagePack::VERSION) ? TreeSitterLanguagePack::VERSION : nil
        end

        # Pre-warms a single grammar using `language_with_deadline` when missing
        # from the local cache (#1329). Returns `{ language:, status: }`.
        def prefetch(lang_name, timeout_seconds: download_timeout_seconds)
          handle = pack_handle
          return { language: lang_name, status: :cached } if handle.respond_to?(:language_cache_only) && cached_language?(handle, lang_name)

          if handle.respond_to?(:language_with_deadline)
            handle.language_with_deadline(lang_name, timeout_seconds.to_f)
          else
            handle.parser(lang_name)
          end
          { language: lang_name, status: :downloaded }
        end

        def download_timeout_seconds
          configured = @mutex.synchronize { @download_timeout_seconds }
          return configured if configured

          parse_positive_timeout(ENV.fetch(DOWNLOAD_TIMEOUT_ENV_KEY, nil)) || DEFAULT_DOWNLOAD_TIMEOUT_SECONDS
        end

        def download_timeout_seconds=(value)
          normalized = value.nil? ? nil : parse_positive_timeout(value)
          @mutex.synchronize { @download_timeout_seconds = normalized }
        end

        def configured_download_timeout_seconds
          @mutex.synchronize { @download_timeout_seconds }
        end

        # Drops the memoized handle so stubbed factories take effect in tests
        # and a failed build can be retried.
        def reset!
          @mutex.synchronize { @pack_handle = nil }
        end

        # Lazily requires tree_sitter_language_pack once under a mutex.
        # Caches LoadError so absent environments do not rescan $LOAD_PATH.
        def load_gem
          return @load_available if @load_attempted

          @load_mutex.synchronize do
            next if @load_attempted

            @load_available = require_tree_sitter
            @load_attempted = true
          end
          @load_available
        end

        private

        # Cache-first acquisition for tree_sitter_language_pack 2.x (#1328):
        # probe the local cache with zero network traffic first, and on a cache
        # miss fetch using the configured deadline instead of the gem's 60s
        # default. Older 2.x builds and 1.x LegacyPack fall straight through to
        # `handle.parser(lang_name)`.
        def ensure_language_available(handle, lang_name)
          if handle.respond_to?(:language_cache_only)
            return if cached_language?(handle, lang_name)

            handle.language_with_deadline(lang_name, download_timeout_seconds.to_f) if handle.respond_to?(:language_with_deadline)
          elsif handle.respond_to?(:language_with_deadline)
            handle.language_with_deadline(lang_name, download_timeout_seconds.to_f)
          end
        end

        def cached_language?(handle, lang_name)
          !handle.language_cache_only(lang_name).nil?
        rescue StandardError => e
          raise unless cache_miss_error?(e)

          false
        end

        def cache_miss_error?(error)
          return true if defined?(TreeSitterLanguagePack::CacheMissError) && error.is_a?(TreeSitterLanguagePack::CacheMissError)
          return true if error.class.name.to_s.split("::").last == "CacheMissError"

          error.message.to_s.match?(/\bcache[\s_-]+miss\b/i)
        end

        def parse_positive_timeout(value)
          case value
          when Integer
            value.positive? ? value : nil
          when Float
            value.finite? && value.positive? ? value : nil
          when String
            trimmed = value.strip
            return nil if trimmed.empty?

            if /\A\d+\z/.match?(trimmed)
              num = trimmed.to_i
              num.positive? ? num : nil
            else
              num = Float(trimmed, exception: false)
              num&.finite? && num.positive? ? num : nil
            end
          end
        end

        def require_tree_sitter
          require "tree_sitter_language_pack"
          true
        rescue LoadError
          false
        end

        def pack_handle
          @mutex.synchronize { @pack_handle ||= build_pack }
        end

        def build_pack
          pack_module = default_pack
          raise "tree_sitter_language_pack is not loaded" if pack_module.nil?

          if pack_module.respond_to?(:pack_with_config)
            pack_module.pack_with_config({})
          else
            LegacyPack.new
          end
        end

        def default_pack
          # Always serialize through load_gem so concurrent callers wait for an
          # in-progress require to finish instead of observing a partially
          # defined TreeSitterLanguagePack constant.
          load_gem
          defined?(TreeSitterLanguagePack) ? TreeSitterLanguagePack : nil
        end
      end

      # Adapts the 1.x process-global `get_parser` to the 2.x `pack.parser`
      # interface so callers keep a single call shape.
      class LegacyPack
        def parser(lang_name)
          TreeSitterLanguagePack.get_parser(lang_name)
        end
      end
    end
  end
end
