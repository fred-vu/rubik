# frozen_string_literal: true

module Rubik
  class Config
    # Boot-time and save-time schema validation against DEFAULT_CONFIG,
    # including retired-key deprecation warnings (issue #399).
    module SchemaValidator
      # Retired config keys (dotted key => guidance): validate_schema emits the tailored deprecation at boot;
      # runtime set() keeps its own warn (config_wiring.rb).
      RETIRED_KEYS = {
        "network.allow" => "[DEPRECATION] Config key 'network.allow' is deprecated and has no effect. Use 'sandbox.allow_network' instead."
      }.freeze

      private

      def validate_schema(config, schema = DEFAULT_CONFIG, prefix = "", strict: false)
        raise ArgumentError, "Configuration must be a Hash, got #{config.class}" unless config.is_a?(Hash)

        config.each do |key, val|
          current_key = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
          # strict:false returns false for a bad typed value; re-validate strictly so callers still receive the actionable message.
          validate_typed_value!(current_key, val, strict: strict) ||
            validate_typed_value!(current_key, val, strict: true)
          if schema.is_a?(Hash) && !schema.key?(key.to_s)
            candidate_keys = schema.keys
            candidates = defined?(Rubik::Text::FuzzyMatcher) ? Rubik::Text::FuzzyMatcher.best_matches(key.to_s, candidate_keys) : []

            suggestion_msg = if candidates && !candidates.empty?
                               suggested_full = prefix.empty? ? candidates.first : "#{prefix}.#{candidates.first}"
                               "Unknown config key '#{current_key}'. Did you mean '#{suggested_full}'?"
                             else
                               "Unknown config key '#{current_key}'."
                             end
            # A retired key wins over the generic/fuzzy unknown-key line.
            suggestion_msg = retired_key_warning(current_key, val) || suggestion_msg

            raise ArgumentError, suggestion_msg if strict

            @warnings << suggestion_msg
          elsif schema.is_a?(Hash) && schema[key.to_s].is_a?(Hash) && !schema[key.to_s].empty?
            raise ArgumentError, "#{current_key} must be a Hash, got #{val.inspect}" unless val.is_a?(Hash)

            validate_schema(val, schema[key.to_s], current_key, strict: strict)
          end
        end
      end

      # Tailored deprecation for a retired key (RETIRED_KEYS): an exact dotted hit, or a config-file section whose
      # subtree carries a retired leaf ("network: {allow: true}" lands on unknown top-level 'network').
      # nil falls through to the generic unknown-key line.
      def retired_key_warning(current_key, val)
        return RETIRED_KEYS[current_key] if RETIRED_KEYS.key?(current_key)

        return nil unless val.is_a?(Hash)

        retired_leaves = val.keys.filter_map { |child| RETIRED_KEYS["#{current_key}.#{child}"] }
        return nil if retired_leaves.empty?

        retired_leaves.join(" ")
      end
    end
  end
end
