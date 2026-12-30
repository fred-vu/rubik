# frozen_string_literal: true

require_relative "../version"
require_relative "../ast/grammar_pack"
require_relative "lockfile_check"

module Rubik
  module CLI
    # `rubik doctor` — zero-network diagnostics for Rubik load source,
    # tree_sitter_language_pack version drift against Gemfile.lock, cache
    # directory, and required security-gate grammar cache presence (#1329).
    module Doctor
      module_function

      USAGE = "Usage: rubik doctor [--help]"

      # -> exit code: 0 healthy (no drift, all required grammars cached), 1 issues found.
      def run(argv:, output: $stdout, root_dir: Dir.pwd, grammar_pack: Rubik::AST::GrammarPack,
              load_source: nil, active_version: nil, lockfile_path: nil)
        if argv.intersect?(["--help", "-h"])
          output.puts USAGE
          return 0
        end

        source = load_source || LockfileCheck.detect_load_source
        available = grammar_pack.available?
        version = active_version
        version = grammar_pack.version if version.nil? && available
        resolved_lockfile = lockfile_path || LockfileCheck.find_lockfile(root_dir)
        drift = LockfileCheck.check_drift(lockfile_path: resolved_lockfile, active_version: version)
        cache_dir = available ? LockfileCheck.safe_cache_dir(grammar_pack) : nil
        grammars = LockfileCheck.check_grammars(grammar_pack: grammar_pack)

        print_report(output, source: source, version: version, drift: drift, cache_dir: cache_dir, grammars: grammars)

        issues = detect_issues(available: available, drift: drift, grammars: grammars)
        return 0 if issues.empty?

        print_remediation(output, issues)
        1
      end

      def print_report(output, source:, version:, drift:, cache_dir:, grammars:)
        output.puts "Rubik #{Rubik::VERSION}"
        output.puts "Load source: #{format_source(source)}"
        output.puts "tree_sitter_language_pack: #{version || 'unavailable'}"
        print_drift_status(output, drift)
        output.puts "Grammar cache dir: #{cache_dir || 'unavailable'}"
        output.puts "Security-gate grammars:"
        grammars.each do |entry|
          status = case entry[:cached]
                   when true then "[ok] cached"
                   when false then "[MISSING] not cached"
                   else "[?] unknown (pack lacks language_cache_only)"
                   end
          output.puts "  - #{entry[:language]}: #{status}"
        end
      end

      def print_drift_status(output, drift)
        case drift[:status]
        when :ok
          output.puts "Gemfile.lock match: [ok] #{drift[:locked_version]} (#{drift[:lockfile_path]})"
        when :drift
          output.puts "Gemfile.lock match: [DRIFT] locked=#{drift[:locked_version]} active=#{drift[:active_version]} (#{drift[:lockfile_path]})"
        when :gem_unavailable
          output.puts "Gemfile.lock match: [MISSING] tree_sitter_language_pack is not available"
        when :no_lockfile
          output.puts "Gemfile.lock match: [skipped] no Gemfile.lock found"
        end
      end

      def detect_issues(available:, drift:, grammars:)
        issues = []
        issues << :gem_unavailable unless available
        issues << :drift if drift[:status] == :drift
        issues << :missing_grammars if grammars.any? { |entry| entry[:cached] == false }
        issues
      end

      def print_remediation(output, issues)
        output.puts
        output.puts "Remediation:"
        output.puts "  - Install dependencies with `bundle install` or reinstall the gem." if issues.include?(:gem_unavailable)
        output.puts "  - Version drift detected: run via `bundle exec rubik`, or rebuild with `bundle exec rake gem:install_local`." if issues.include?(:drift)
        output.puts "  - Pre-warm missing security-gate grammars with `rubik grammars prefetch`." if issues.include?(:missing_grammars)
      end

      def format_source(source)
        label = case source[:source]
                when :checkout then "checkout"
                when :gem then "installed gem"
                else "unknown"
                end
        source[:path] ? "#{label} (#{source[:path]})" : label
      end
    end
  end
end
