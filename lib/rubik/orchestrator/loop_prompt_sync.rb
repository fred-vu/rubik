# frozen_string_literal: true

module Rubik
  module Orchestrator
    # Prompt rendering, environment fingerprinting, and mid-run system-prompt
    # refresh for Loop. Extracted as a cohesive same-component collaborator so
    # loop.rb stays well below its coordinator line cap.
    module LoopPromptSync
      private

      # run() ile resume_from'un paylaşımlı prompt-view üretimi (candidate 2
      # Phase 2 sözleşmesi): orchestrator coeffect'leri çözer, prompt
      # katmanı yalnız render eder.
      def render_system_prompt(mode:, plan_only:, extra_context:)
        services = Rubik::Prompt::Services.from_shell(
          @shell,
          skills_index: Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::SKILL_MANAGER)&.prompt_index,
          type_registry: resolve_type_registry,
          ast_graph: Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::AST_GRAPH),
          context_limit: @context_limit,
          max_output_tokens: @max_output_tokens,
          root_dir: @root_dir,
          extra_context: extra_context
        )
        Rubik::Prompt::ContextBuilder.build_system_prompt(
          mode: mode, tool_schemas: plan_only ? [] : @tool_registry.schemas,
          native_tools: !plan_only, services: services
        )
      end

      # Fingerprint of the environment factors affecting the rendered system
      # prompt — avoids regeneration (keeps prompt caching) while unchanged.
      def prompt_state_fingerprint(plan_only: false)
        tools = plan_only ? [] : (@tool_registry&.schemas&.map { |s| s[:name] || s["name"] } || [])
        skills = Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::SKILL_MANAGER)&.prompt_index
        type_reg = resolve_type_registry
        subagents = type_reg.list.map { |t| t.respond_to?(:name) ? t.name : t.to_s } if type_reg.respond_to?(:list)
        dirty = @buffer_manager.dirty_files if @buffer_manager.respond_to?(:dirty_files)
        dirty = dirty.is_a?(Hash) ? dirty.keys : Array(dirty)
        lsp_diags = @lsp_manager.respond_to?(:all_diagnostics) ? @lsp_manager.all_diagnostics.size : 0
        ast_fp = ast_status_fingerprint
        [tools, skills, subagents, dirty, lsp_diags, ast_fp].hash
      end

      def ast_status_fingerprint
        graph = Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::AST_GRAPH)
        return nil unless graph

        status = graph.respond_to?(:warmup_status) ? graph.warmup_status : nil
        state = status.is_a?(Hash) ? (status[:state] || status["state"]) : nil
        state ? state.to_s : "present"
      rescue StandardError => e
        Rubik::Log.warn(:orchestrator, "AST status fingerprint failed (#{e.class}: #{e.message}); treating AST state as unchanged")
        nil
      end

      # Updates @history[0] in-place when tools, skills, subagents, dirty files
      # or LSP change mid-execution; keeps the prompt cache intact on no-change.
      def refresh_system_prompt_if_needed!(mode:, plan_only:, extra_context: nil)
        return unless @history&.first && Rubik::Text::ConversationRows.role_of(@history.first) == "system"
        return if (current_fp = prompt_state_fingerprint(plan_only: plan_only)) == @last_prompt_fingerprint

        extra = extra_context || @initial_context
        @history.first[Rubik::Text::ConversationRows.content_key_of(@history.first)] =
          render_system_prompt(mode: mode, plan_only: plan_only, extra_context: extra)
        @last_prompt_fingerprint = current_fp
      rescue StandardError => e
        Rubik::Log.warn(:orchestrator, "system prompt refresh failed (#{e.class}: #{e.message}); keeping previous system prompt")
      end

      def resolve_type_registry
        if @runtime_manager&.context.respond_to?(:get)
          sup = Rubik::Coeffects.get(@runtime_manager.context, Rubik::Coeffects::SUBAGENT_SUPERVISOR)
          return sup.type_registry if sup&.type_registry
        end

        Rubik::Orchestrator::Subagent::TypeRegistry.new if @tool_registry&.get("invoke_subagent") && defined?(Rubik::Orchestrator::Subagent::TypeRegistry)
      rescue StandardError => e
        Rubik::Platform.debug_warn("type registry resolution failed (#{e.class}: #{e.message}); subagent typing degraded")
        nil
      end
    end
  end
end
