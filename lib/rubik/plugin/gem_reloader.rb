# frozen_string_literal: true

module Rubik
  module Plugin
    # Targeted `$LOADED_FEATURES` eviction for gem plugin reloads (issue #1351).
    # Evicts only the target gem's entry file(s) and sub-features under the same
    # namespace directory (`<entry_without_rb>/...`) so reloading a modified gem
    # source on disk re-evaluates updated code without disturbing unrelated gems.
    module GemReloader
      module_function

      def require_gem(gem_name, reload: false)
        evict_features(gem_name) if reload
        require gem_name
      end

      def evict_features(gem_name)
        targets = resolve_feature_paths(gem_name.to_s)
        targets.each { |path| $LOADED_FEATURES.delete(path) }
        targets
      end

      def resolve_feature_paths(gem_name)
        return [] if gem_name.empty?

        rel = gem_name.end_with?(".rb") ? gem_name : "#{gem_name}.rb"
        entries = match_entry_paths(rel)
        return [] if entries.empty?

        sub_prefixes = entries.map { |entry| "#{entry.delete_suffix('.rb')}/" }
        $LOADED_FEATURES.select do |feat|
          entries.include?(feat) || sub_prefixes.any? { |prefix| feat.start_with?(prefix) }
        end
      end

      def match_entry_paths(rel)
        matched = []
        $LOAD_PATH.each do |dir|
          expanded = File.expand_path(rel, dir)
          matched << expanded if $LOADED_FEATURES.include?(expanded)
          next unless File.exist?(expanded)

          real = File.realpath(expanded)
          matched << real if real != expanded && $LOADED_FEATURES.include?(real)
        rescue SystemCallError
          next
        end
        matched.uniq!
        return matched unless matched.empty?

        suffix = "/#{rel}"
        $LOADED_FEATURES.select { |f| f == rel || f.end_with?(suffix) }
      end
    end
  end
end
