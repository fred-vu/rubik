# frozen_string_literal: true

require_relative "../ast/grammar_pack"

module Rubik
  module CLI
    # Pure, zero-network helpers for detecting Bundler vs local-gem
    # tree_sitter_language_pack version drift and probing grammar cache state
    # (#1329). Shared by `rubik doctor`, `rubik grammars`, and Rake tasks.
    module LockfileCheck
      GEM_NAME = "tree_sitter_language_pack"
      GEM_SPEC_PATTERN = /\A\s{4}(#{Regexp.escape(GEM_NAME)})\s+\(([^)\s-]+)(?:-[^)]+)?\)\s*\z/

      module_function

      def find_lockfile(root_dir = Dir.pwd)
        return nil if root_dir.nil? || root_dir.empty?

        candidate = File.join(root_dir, "Gemfile.lock")
        File.file?(candidate) ? candidate : nil
      end

      def parse_gem_version(lockfile_path, gem_name = GEM_NAME)
        return nil if lockfile_path.nil? || !File.file?(lockfile_path)

        pattern = gem_name == GEM_NAME ? GEM_SPEC_PATTERN : /\A\s{4}(#{Regexp.escape(gem_name)})\s+\(([^)\s-]+)(?:-[^)]+)?\)\s*\z/
        in_gem_specs = false
        File.foreach(lockfile_path) do |line|
          stripped = line.rstrip
          if stripped == "GEM"
            in_gem_specs = false
            next
          end
          if stripped == "  specs:"
            in_gem_specs = true
            next
          end
          next unless in_gem_specs

          if !stripped.empty? && !stripped.start_with?("  ")
            in_gem_specs = false
            next
          end

          match = pattern.match(stripped)
          return match[2] if match
        end
        nil
      end

      def check_drift(lockfile_path:, active_version:, gem_name: GEM_NAME)
        locked = parse_gem_version(lockfile_path, gem_name)
        status = if active_version.nil? || active_version.empty?
                   :gem_unavailable
                 elsif locked.nil? || locked.empty?
                   :no_lockfile
                 elsif locked == active_version
                   :ok
                 else
                   :drift
                 end
        {
          gem_name: gem_name,
          lockfile_path: lockfile_path,
          locked_version: locked,
          active_version: active_version,
          status: status
        }
      end

      def detect_load_source(rubik_file: default_rubik_file)
        return { source: :unknown, path: nil } if rubik_file.nil?

        expanded = File.expand_path(rubik_file)
        return { source: :gem, path: expanded } if expanded.include?("/gems/rubik-") || expanded.include?("\\gems\\rubik-")

        root = checkout_root_for(expanded)
        return { source: :checkout, path: root } if root

        { source: :unknown, path: expanded }
      end

      def check_grammars(grammars: Rubik::AST::GrammarPack::SECURITY_GATE_GRAMMARS, grammar_pack: Rubik::AST::GrammarPack)
        return grammars.map { |lang| { language: lang, cached: nil } } unless grammar_pack.available?

        grammars.map do |lang|
          cached = if grammar_pack.respond_to?(:grammar_cache_state)
                     state = grammar_pack.grammar_cache_state(lang)
                     state == :unknown ? nil : state == :cached
                   else
                     grammar_pack.grammar_cached?(lang)
                   end
          { language: lang, cached: cached }
        end
      end

      def safe_cache_dir(grammar_pack)
        grammar_pack.respond_to?(:cache_dir) ? grammar_pack.cache_dir : nil
      rescue StandardError
        nil
      end

      def default_rubik_file
        $LOADED_FEATURES.find { |p| p.end_with?("/lib/rubik.rb") || p.end_with?("/lib/rubik/version.rb") }
      end

      def checkout_root_for(expanded_path)
        dir = File.dirname(expanded_path)
        3.times do
          return dir if File.file?(File.join(dir, "rubik.gemspec"))

          parent = File.dirname(dir)
          break if parent == dir

          dir = parent
        end
        nil
      end
    end
  end
end
