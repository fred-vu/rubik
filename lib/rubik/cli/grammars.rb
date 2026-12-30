# frozen_string_literal: true

require_relative "../ast/grammar_pack"
require_relative "lockfile_check"

module Rubik
  module CLI
    # `rubik grammars <prefetch|status>` — pre-warm or inspect local
    # tree_sitter_language_pack grammars outside the agent loop (#1329).
    module Grammars
      module_function

      USAGE = "Usage: rubik grammars <prefetch|status> [--timeout SECONDS] [grammar ...]"

      def run(argv:, output: $stdout, grammar_pack: Rubik::AST::GrammarPack, root_dir: Dir.pwd, home_dir: nil, config: nil)
        args = argv.dup
        if args.intersect?(["--help", "-h"])
          output.puts USAGE
          return 0
        end

        subcommand = args.shift
        case subcommand
        when "prefetch"
          run_prefetch(args, output: output, grammar_pack: grammar_pack, root_dir: root_dir, home_dir: home_dir, config: config)
        when "status"
          run_status(args, output: output, grammar_pack: grammar_pack)
        else
          output.puts USAGE
          1
        end
      end

      def run_prefetch(args, output:, grammar_pack:, root_dir: Dir.pwd, home_dir: nil, config: nil)
        timeout, grammars, error = parse_prefetch_args(args, nil)
        if error
          output.puts error
          output.puts USAGE
          return 1
        end

        timeout ||= resolve_default_timeout(grammar_pack: grammar_pack, root_dir: root_dir, home_dir: home_dir, config: config)

        unless grammar_pack.available?
          output.puts "tree_sitter_language_pack is not available. Run `bundle install` first."
          return 1
        end

        targets = grammars.empty? ? Rubik::AST::GrammarPack::SECURITY_GATE_GRAMMARS : grammars
        version = grammar_pack.version
        cache_dir = LockfileCheck.safe_cache_dir(grammar_pack)
        output.puts "tree_sitter_language_pack: #{version || 'unknown'} (cache: #{cache_dir || 'unavailable'}, timeout: #{timeout}s)"

        failures = 0
        targets.each do |lang|
          result = grammar_pack.prefetch(lang, timeout_seconds: timeout)
          output.puts "  - #{lang}: [ok] #{result[:status]}"
        rescue StandardError => e
          failures += 1
          output.puts "  - #{lang}: [FAILED] #{e.class}: #{e.message}"
        end

        if failures.positive?
          output.puts "Failed to prefetch #{failures}/#{targets.size} grammar(s). Run `rubik doctor` to inspect cache state."
          return 1
        end

        0
      end

      def run_status(args, output:, grammar_pack:)
        targets = args.empty? ? Rubik::AST::GrammarPack::SECURITY_GATE_GRAMMARS : args
        unless grammar_pack.available?
          output.puts "tree_sitter_language_pack is not available."
          return 1
        end

        cache_dir = LockfileCheck.safe_cache_dir(grammar_pack)
        output.puts "tree_sitter_language_pack: #{grammar_pack.version || 'unknown'} (cache: #{cache_dir || 'unavailable'})"
        entries = LockfileCheck.check_grammars(grammars: targets, grammar_pack: grammar_pack)
        entries.each do |entry|
          status = case entry[:cached]
                   when true then "[ok] cached"
                   when false then "[MISSING] not cached"
                   else "[?] unknown"
                   end
          output.puts "  - #{entry[:language]}: #{status}"
        end
        entries.any? { |entry| entry[:cached] == false } ? 1 : 0
      end

      def parse_prefetch_args(args, default_timeout)
        timeout = default_timeout
        grammars = []
        idx = 0
        while idx < args.size
          token = args[idx]
          if token == "--timeout"
            raw = args[idx + 1]
            parsed = parse_positive_number(raw)
            return [nil, nil, "Invalid --timeout value: #{raw.inspect}"] unless parsed

            timeout = parsed
            idx += 2
          elsif token.start_with?("--timeout=")
            raw = token.delete_prefix("--timeout=")
            parsed = parse_positive_number(raw)
            return [nil, nil, "Invalid --timeout value: #{raw.inspect}"] unless parsed

            timeout = parsed
            idx += 1
          elsif token.start_with?("-")
            return [nil, nil, "Unknown option: #{token}"]
          else
            grammars << token
            idx += 1
          end
        end
        [timeout, grammars, nil]
      end

      def parse_positive_number(raw)
        return nil if raw.nil?

        trimmed = raw.to_s.strip
        return nil if trimmed.empty?

        if /\A\d+\z/.match?(trimmed)
          val = trimmed.to_i
          val.positive? ? val : nil
        else
          val = Float(trimmed, exception: false)
          val&.finite? && val.positive? ? val : nil
        end
      end

      def resolve_default_timeout(grammar_pack:, root_dir:, home_dir:, config:)
        require_relative "../config"
        cfg = config || Rubik::Config.new(root_dir: root_dir, home_dir: home_dir)
        raw = Rubik::Config.get(cfg, "ast.grammar_download_timeout_seconds", nil)
        parse_positive_number(raw) || grammar_pack.download_timeout_seconds
      rescue StandardError
        grammar_pack.download_timeout_seconds
      end
    end
  end
end
