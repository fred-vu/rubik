# frozen_string_literal: true

module Rubik
  module AST
    # Tracks permanent batch negative-memoization (cache_failure: true) and
    # bounded monotonic retry cooldowns (cache_failure: false) for tree-sitter
    # parser acquisition (#1314, #1330). Caller holds the guard mutex.
    class ParserFailureCache
      TRANSIENT_RETRY_BASE_SECONDS = 15.0
      TRANSIENT_RETRY_MAX_SECONDS = 60.0

      def initialize(failed_parsers:, transient_failures:)
        @failed_parsers = failed_parsers
        @transient_failures = transient_failures
      end

      def blocked?(lang_name, cache_failure:, now: monotonic_now)
        return @failed_parsers.key?(lang_name) if cache_failure

        entry = @transient_failures[lang_name]
        !entry.nil? && now < entry[:retry_after]
      end

      def record_failure(lang_name, error, cache_failure:, now: monotonic_now)
        detail = format_failure_detail(error)
        if cache_failure
          @failed_parsers[lang_name] = true
          return "tree-sitter parser unavailable for #{lang_name}: #{detail}"
        end

        prev = @transient_failures[lang_name]
        attempts = (prev ? prev[:attempts] : 0) + 1
        delay = [TRANSIENT_RETRY_BASE_SECONDS * (2**(attempts - 1)), TRANSIENT_RETRY_MAX_SECONDS].min
        @transient_failures[lang_name] = {
          attempts: attempts,
          retry_after: now + delay,
          error: "#{error.class}: #{error.message}"
        }
        "tree-sitter parser unavailable for #{lang_name}: #{detail} (retrying in #{delay.round}s)"
      end

      def record_success(lang_name)
        @transient_failures.delete(lang_name)
      end

      def clear!
        had_failures = !@failed_parsers.empty? || !@transient_failures.empty?
        @failed_parsers.clear
        @transient_failures.clear
        had_failures
      end

      private

      def format_failure_detail(error)
        base = "#{error.class}: #{error.message}"
        return base unless download_error?(error)

        label = error.class.name || error.class.to_s
        version = defined?(TreeSitterLanguagePack::VERSION) ? TreeSitterLanguagePack::VERSION : nil
        version_note = version ? " [tree_sitter_language_pack #{version}]" : ""
        "#{label}: #{error.message}#{version_note} — run `rubik doctor` to inspect cache drift or `rubik grammars prefetch` to pre-warm grammars"
      end

      def download_error?(error)
        return true if defined?(TreeSitterLanguagePack::DownloadError) && error.is_a?(TreeSitterLanguagePack::DownloadError)

        error.class.name.to_s.split("::").last == "DownloadError"
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
