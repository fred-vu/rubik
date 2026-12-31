# frozen_string_literal: true

module Rubik
  module Orchestrator
    # Prompt rendering, environment fingerprinting, and mid-run system-prompt
    # refresh for Loop. Extracted as a cohesive same-component collaborator so
    # loop.rb stays well below its coordinator line cap.
    module LoopPromptSync
      # Per-cycle memoized snapshot of AST warmup status and LSP diagnostics
      # shared across render_system_prompt and prompt_state_fingerprint so a
      # single Loop#run (or resume_from / refresh) queries each at most once.
      class PromptEnvSnapshot
        attr_reader :ast_graph

        def initialize(ast_graph:, lsp_manager:)
          @ast_graph = ast_graph
          @lsp_manager = lsp_manager
          @warmup_status_loaded = false
          @warmup_status = nil
          @warmup_error = nil
          @all_diagnostics_loaded = false
          @all_diagnostics = nil
        end

        def ast_graph_view
          return nil unless @ast_graph

          @ast_graph_view ||= AstGraphSnapshot.new(@ast_graph, self)
        end

        def lsp_manager_view
          return nil unless @lsp_manager

          @lsp_manager_view ||= LspManagerSnapshot.new(@lsp_manager, self)
        end

        def warmup_status
          raise @warmup_error if @warmup_error
          return @warmup_status if @warmup_status_loaded

          @warmup_status_loaded = true
          @warmup_status = @ast_graph.respond_to?(:warmup_status) ? @ast_graph.warmup_status : nil
        rescue StandardError => e
          @warmup_error = e
          raise
        end

        def all_diagnostics
          return @all_diagnostics if @all_diagnostics_loaded

          @all_diagnostics_loaded = true
          @all_diagnostics = @lsp_manager.respond_to?(:all_diagnostics) ? @lsp_manager.all_diagnostics : nil
        end
      end

      class AstGraphSnapshot
        def initialize(graph, snapshot)
          @graph = graph
          @snapshot = snapshot
        end

        def respond_to?(method_name, include_private = false) # rubocop:disable Style/OptionalBooleanParameter
          return @graph.respond_to?(method_name, include_private) if [:symbol_count, :symbols, :warmup_status].include?(method_name)

          super
        end

        def symbol_count = @graph.symbol_count
        def symbols = @graph.symbols
        def warmup_status = @snapshot.warmup_status
      end

      class LspManagerSnapshot
        def initialize(lsp_manager, snapshot)
          @lsp_manager = lsp_manager
          @snapshot = snapshot
        end

        def respond_to?(method_name, include_private = false) # rubocop:disable Style/OptionalBooleanParameter
          return @lsp_manager.respond_to?(method_name, include_private) if [:enabled?, :running_languages, :status_summary, :root_dir, :all_diagnostics].include?(method_name)

          super
        end

        def enabled? = @lsp_manager.enabled?
        def running_languages = @lsp_manager.running_languages
        def status_summary = @lsp_manager.status_summary
        def root_dir = @lsp_manager.root_dir
        def all_diagnostics = @snapshot.all_diagnostics
      end

      private

      def capture_prompt_env_snapshot
        PromptEnvSnapshot.new(
          ast_graph: Rubik::Coeffects.get(@shell_deps.runtime_manager&.context, Rubik::Coeffects::AST_GRAPH),
          lsp_manager: @lsp_manager
        )
      end

      # run() ile resume_from'un paylaşımlı prompt-view üretimi (candidate 2
      # Phase 2 sözleşmesi): orchestrator coeffect'leri çözer, prompt
      # katmanı yalnız render eder.
      def render_system_prompt(mode:, plan_only:, extra_context:, env_snapshot: nil)
        ast_graph = env_snapshot ? env_snapshot.ast_graph_view : Rubik::Coeffects.get(@shell_deps.runtime_manager&.context, Rubik::Coeffects::AST_GRAPH)
        lsp_manager = env_snapshot ? env_snapshot.lsp_manager_view : @lsp_manager
        services = Rubik::Prompt::Services.from_shell(
          @shell,
          skills_index: Rubik::Coeffects.get(@shell_deps.runtime_manager&.context, Rubik::Coeffects::SKILL_MANAGER)&.prompt_index,
          type_registry: resolve_type_registry,
          ast_graph: ast_graph,
          lsp_manager: lsp_manager,
          context_limit: @context_limit,
          max_output_tokens: @max_output_tokens,
          root_dir: @root_dir,
          extra_context: extra_context
        )
        Rubik::Prompt::ContextBuilder.build_system_prompt(
          mode: mode, tool_schemas: plan_only ? [] : @shell_deps.tool_registry.schemas,
          native_tools: !plan_only, services: services
        )
      end

      # Fingerprint of the environment factors affecting the rendered system
      # prompt — avoids regeneration (keeps prompt caching) while unchanged.
      def prompt_state_fingerprint(plan_only: false, env_snapshot: nil)
        tools = plan_only ? [] : (@shell_deps.tool_registry&.schemas&.map { |s| s[:name] || s["name"] } || [])
        skills = Rubik::Coeffects.get(@shell_deps.runtime_manager&.context, Rubik::Coeffects::SKILL_MANAGER)&.prompt_index
        type_reg = resolve_type_registry
        subagents = type_reg.list.map { |t| t.respond_to?(:name) ? t.name : t.to_s } if type_reg.respond_to?(:list)
        dirty = @buffer_manager.dirty_files if @buffer_manager.respond_to?(:dirty_files)
        dirty = dirty.is_a?(Hash) ? dirty.keys : Array(dirty)
        lsp_diags = if env_snapshot
                      env_snapshot.all_diagnostics&.size || 0
                    elsif @lsp_manager.respond_to?(:all_diagnostics)
                      @lsp_manager.all_diagnostics.size
                    else
                      0
                    end
        ast_fp = ast_status_fingerprint(env_snapshot: env_snapshot)
        model_can_apply = Rubik::Config.get(@shell_deps.config, "buffer.model_can_apply", true) != false
        [tools, skills, subagents, dirty, lsp_diags, ast_fp, model_can_apply].hash
      end

      def ast_status_fingerprint(env_snapshot: nil)
        graph = env_snapshot ? env_snapshot.ast_graph : Rubik::Coeffects.get(@shell_deps.runtime_manager&.context, Rubik::Coeffects::AST_GRAPH)
        return nil unless graph

        status = if env_snapshot
                   env_snapshot.warmup_status
                 elsif graph.respond_to?(:warmup_status)
                   graph.warmup_status
                 end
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

        env_snapshot = capture_prompt_env_snapshot
        return if (current_fp = prompt_state_fingerprint(plan_only: plan_only, env_snapshot: env_snapshot)) == @last_prompt_fingerprint

        extra = extra_context || @initial_context
        @history.first[Rubik::Text::ConversationRows.content_key_of(@history.first)] =
          render_system_prompt(mode: mode, plan_only: plan_only, extra_context: extra, env_snapshot: env_snapshot)
        @last_prompt_fingerprint = current_fp
      rescue StandardError => e
        Rubik::Log.warn(:orchestrator, "system prompt refresh failed (#{e.class}: #{e.message}); keeping previous system prompt")
      end

      def resolve_type_registry
        manager = @shell_deps.runtime_manager
        if manager&.context.respond_to?(:get)
          sup = Rubik::Coeffects.get(manager.context, Rubik::Coeffects::SUBAGENT_SUPERVISOR)
          return sup.type_registry if sup&.type_registry
        end

        Rubik::Orchestrator::Subagent::TypeRegistry.new if @shell_deps.tool_registry&.get("invoke_subagent") && defined?(Rubik::Orchestrator::Subagent::TypeRegistry)
      rescue StandardError => e
        Rubik::Platform.debug_warn("type registry resolution failed (#{e.class}: #{e.message}); subagent typing degraded")
        nil
      end
    end
  end
end
