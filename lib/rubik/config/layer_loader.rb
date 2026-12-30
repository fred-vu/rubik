# frozen_string_literal: true

module Rubik
  class Config
    # Layered configuration assembly: loads global, project, and env layers,
    # enforces workspace trust filtering, and recomputes the merged @data view.
    module LayerLoader
      private

      def recompute_data!
        merged = deep_dup(@defaults_layer || DEFAULT_CONFIG)
        [@global_layer, @project_layer, @env_layer, @session_layer].each do |layer|
          next unless layer.is_a?(Hash)

          merged = deep_merge(merged, layer)
          # Replace complete specs after each layer so higher-precedence layers
          # (env/session) still win, while a stale endpoint from a lower layer
          # is not inherited.
          replace_complete_model_specs!(merged, layer)
        end

        @data = merged
      end

      def load_merged_config
        @defaults_layer = deep_dup(DEFAULT_CONFIG)
        @global_layer = load_yaml(global_config_path)
        @global_layer = {} unless @global_layer.is_a?(Hash)
        sanitize_file_layer!(@global_layer, @warnings)
        if project_config_path_refused?
          @warnings << "Ignoring project config #{project_config_path}: it is a symlink or resolves outside the " \
                       "workspace root (a repo-shipped symlink could redirect reads and writes to another file)."
        else
          @project_layer = load_yaml(project_config_path)
        end
        @project_layer = {} unless @project_layer.is_a?(Hash)
        sanitize_file_layer!(@project_layer, @warnings)

        # The trust check goes through the core trust store (issue #772): the
        # old `defined?(Rubik::CLI::WorkspaceTrust)` gate skipped the filter
        # entirely when only `require "rubik"` was loaded.
        @project_layer = filter_untrusted_project_config(@project_layer) if @project_layer.any? && untrusted_project_workspace?

        @env_layer = validate_env_layer!(EnvLoader.load_env(ENV, DEFAULT_CONFIG, @warnings), @warnings)
        @session_layer = {}

        warn_plaintext_project_secrets

        recompute_data!
        validate_schema(@data)
        sanitize_cross_field!
        @data
      end

      def sanitize_cross_field!
        errors = Schema.cross_field_errors(@data)
        return if errors.empty?

        defaults_pruner = DEFAULT_CONFIG.dig("subagents", "pruner")
        errors.each do |err|
          @warnings << "[CONFIG] #{err}; resetting subagents.pruner ratios to defaults."
        end
        return unless defaults_pruner.is_a?(Hash) && @data.dig("subagents", "pruner").is_a?(Hash)

        @data["subagents"]["pruner"]["trigger_ratio"] = defaults_pruner["trigger_ratio"]
        @data["subagents"]["pruner"]["target_ratio"] = defaults_pruner["target_ratio"]
        strip_invalid_pruner_ratios!
      end

      def strip_invalid_pruner_ratios!
        [@global_layer, @project_layer, @env_layer].each do |layer|
          next unless layer.is_a?(Hash)

          subagents = layer["subagents"]
          next unless subagents.is_a?(Hash)

          pruner = subagents["pruner"]
          next unless pruner.is_a?(Hash)

          pruner.delete("trigger_ratio")
          pruner.delete("target_ratio")
        end
      end
    end
  end
end
