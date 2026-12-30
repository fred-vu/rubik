# frozen_string_literal: true

require_relative "../../buffer/scoped_view"
require_relative "../../coeffects"
require_relative "../../log"
require_relative "model_tiers"
require_relative "scoped_registry"

module Rubik
  module Orchestrator
    module Subagent
      # Provider/model resolution and scoped tool-registry construction for
      # the root Supervisor (issue #1363). Extracted from supervisor.rb to keep
      # it within its module-hygiene cap; the Supervisor includes this leaf and
      # still owns @router, @provider, @root_context, @tool_registry, and
      # @buffer_manager.
      module ProviderResolution
        private

        def effective_tool_registry
          @tool_registry || (Rubik::Coeffects.get(@root_context, :tool_registry) if @root_context.respond_to?(:get))
        end

        def resolve_provider_and_model(requested_model)
          req = requested_model.to_s.strip
          if @router
            role = ModelTiers::ROLE_ALIASES.fetch(req.downcase, :default)
            begin
              routed = @router.route(task_type: role)
              if routed && routed[:provider]
                is_custom = req.downcase != "inherit" && !req.empty? && !ModelTiers::ROLE_ALIASES.key?(req.downcase)
                eff_model = is_custom ? req : routed[:model]
                return [routed[:provider], eff_model]
              end
            rescue StandardError => e
              Rubik::Log.warn(:orchestrator, "subagent router failed (#{e.class}: #{e.message}); falling back to default provider")
              nil
            end
          end

          prov = @provider || (Rubik::Coeffects.get(@root_context, Rubik::Coeffects::LLM_CLIENT) if @root_context.respond_to?(:get))
          [prov, req == "inherit" ? nil : req]
        end

        def build_scoped_registry(type_def, child_ctx, buffer, buffer_scope: nil)
          tool_buffer = if buffer_scope && buffer.respond_to?(:write_for_scope)
                          Rubik::Buffer::ScopedView.new(buffer, scope: buffer_scope)
                        else
                          buffer
                        end
          ScopedRegistry.build(source_registry: effective_tool_registry, type_def: type_def,
                               child_ctx: child_ctx, buffer: tool_buffer, parent_buffer: @buffer_manager)
        end
      end
    end
  end
end
