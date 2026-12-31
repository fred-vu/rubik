# frozen_string_literal: true

require "json"
require_relative "../prompt"
require_relative "../text/conversation_rows"
require_relative "activity_log"
require_relative "shell_deps"
require_relative "step_executor"
require_relative "budget_manager"
require_relative "stream_manager"
require_relative "../llm/provider_resolver"
require_relative "provider_recovery"
require_relative "../llm/session_header"
require_relative "continuation_manager"
require_relative "goal_wait"
require_relative "resume_window"
require_relative "../config_reader"
require_relative "subagent_notice_inbox"
require_relative "turn_executor"
require_relative "turn_executor/user_channel"
require_relative "tool_call_id"
require_relative "subagent/notices"
require_relative "cancelled_error"
require_relative "loop_prompt_sync"

module Rubik
  module Orchestrator
    class Loop
      include LoopPromptSync

      attr_accessor :history, :invalid_tool_count, :last_turn_streamed, :context_warning_emitted, :loop_context
      attr_reader :max_steps, :step_count, :model, :total_tokens, :warn_at_ratio, :context_limit, :max_output_tokens
      # Collaborator-facing state (Plan 54 D-5): loop state stays on Loop; collaborators reach it via these accessors.
      attr_reader :provider, :on_step, :shell, :buffer_manager, :lsp_manager, :step_executor,
                  :budget_manager, :stream_manager, :activity,
                  :subagent_notice_inbox, :goal_wait, :continuation_manager, :resume_window,
                  :turn_executor, :provider_resolver

      # Shell-owned services (issue #1364): read live through ShellDeps so a
      # runtime manager / config / tool registry swap on the Shell is visible
      # to both Loop and its collaborators. The ivars below are shell-less
      # fallbacks only and are never populated from the shell.
      def config = @shell_deps.shell_service(:config) || @config
      def runtime_manager = @shell_deps.shell_service(:runtime_manager) || @runtime_manager
      def tool_registry = @shell_deps.shell_service(:tool_registry) || @tool_registry

      # Channel-owned counter (TurnExecutor::NudgePolicy); public reader name is load-bearing.
      def empty_response_count = turn_executor.nudge_policy.count

      def initialize(provider:, tool_registry:, max_steps: 40, warn_at_ratio: 0.75, model: nil, on_step: nil, shell: nil, context_limit: nil,
                     max_output_tokens: nil)
        @provider = provider
        @tool_registry = tool_registry
        @max_steps = (max_steps || 40).to_i
        @warn_at_ratio = (warn_at_ratio || 0.75).to_f
        @model = model
        @on_step = on_step
        @shell = shell
        @shell_deps = ShellDeps.new(self)
        @buffer_manager = shell&.buffer_manager
        @lsp_manager = shell&.lsp_manager
        @root_dir = File.expand_path(shell&.buffer_manager&.root_dir || Dir.pwd)
        @context_limit = context_limit || 32_768
        @max_output_tokens = (max_output_tokens || Rubik::Config.get(config, "llm.default_max_output_tokens", 4_096)).to_i
        @loop_context = nil
        @step_count = 0
        @history = []
        @total_tokens = { input: 0, output: 0 }
        @invalid_tool_count = 0
        @last_turn_streamed = false
        @context_warning_emitted = false
        # Plan 61 D-15: per-run activity ledger feeding the turn summary.
        @activity = ActivityLog.new
        # Collaborators reach loop state only through the ShellDeps façade;
        # provider-config resolution follows the same extraction pattern.
        @step_executor = StepExecutor.new(@shell_deps)
        @budget_manager = BudgetManager.new(@shell_deps)
        @stream_manager = StreamManager.new(@shell_deps)
        @continuation_manager = ContinuationManager.new(config: config)
        @subagent_notice_inbox = SubagentNoticeInbox.new
        @goal_mode = false
        @goal_wait = GoalWait.new(@shell_deps)
        @resume_window = ResumeWindow.new(@shell_deps)
        @turn_executor = TurnExecutor.new(channel: TurnExecutor::UserChannel.new(self))
        @provider_resolver = Rubik::LLM::ProviderResolver.new(provider: @provider, config: config)
        @last_prompt_fingerprint = nil
        @plan_only = false
      end

      # Notice queue lives in SubagentNoticeInbox; the public name stays as a
      # delegation shim for callers and lifecycle.rb.
      def enqueue_subagent_notice(notice) = subagent_notice_inbox.enqueue(notice)

      def drain_subagent_notices_into_history!
        notices = subagent_notice_inbox.drain_all
        return notices if notices.empty?

        merge_notice_block_into_history!(Rubik::Orchestrator::Subagent::Notices.history_block(notices))
        notices
      end

      # The merge policy lives in Rubik::Text::ConversationRows (the row-dialect
      # single home, shared with the REPL injector and the compaction layer).
      def merge_notice_block_into_history!(xml_payload) = Rubik::Text::ConversationRows.append_notice!(@history, xml_payload)

      def goal_mode? = @goal_mode == true

      def cancelled? = CancelledError.cancelled?(token: @cancellation_token, check: @cancel_check)

      def check_cancelled! = CancelledError.check!(token: @cancellation_token, check: @cancel_check, on_step: @on_step, step: @step_count, max_steps: @max_steps)

      def extend_budget(extra_steps) = (@max_steps += extra_steps.to_i)

      def run(task_prompt, model: nil, plan_only: false, goal_mode: false, initial_context: nil, conversation_history: [],
              cancellation_token: nil, cancel_check: nil, context: nil, on_run_ready: nil)
        @step_count = 0
        @history = []
        @cancellation_token = cancellation_token
        @cancel_check = cancel_check
        # Goal-mode marker for the premature-completion guard (GoalWait):
        # set per run so a reused Loop instance cannot inherit the flag;
        # continue_loop deliberately keeps it (same run resumed).
        @goal_mode = goal_mode
        @plan_only = plan_only
        @initial_context = initial_context # the mid-run refresh reuses it (issue #679)
        # Fresh inbox per run, aligned with the history reset; continue_loop
        # deliberately keeps the queue (SubagentNoticeInbox contract docs).
        subagent_notice_inbox.reset_for_new_run!
        @total_tokens = { input: 0, output: 0 }
        @invalid_tool_count = 0
        turn_executor.reset!
        @context_warning_emitted = false
        @activity&.reset!
        continuation_manager&.reset!
        @loop_context = (context || @shell_deps.runtime_manager&.context)&.extend

        begin
          target_model = model || @model
          @active_model = target_model
          opts = target_model ? { model: target_model } : {}
          opts[:tools] = @shell_deps.tool_registry.schemas unless plan_only

          mode = loop_mode(plan_only, goal_mode)

          # Prompt view built once at the composition boundary: the
          # orchestrator resolves coeffects (skills index, type registry)
          # and the prompt layer only renders (candidate 2, Phase 2).
          env_snapshot = capture_prompt_env_snapshot
          system_prompt = render_system_prompt(mode: mode, plan_only: plan_only,
                                               extra_context: initial_context,
                                               env_snapshot: env_snapshot)

          formatted_task = Rubik::Prompt::ContextBuilder.format_user_task(task_prompt)

          @history << { role: "system", content: system_prompt }
          @last_prompt_fingerprint = prompt_state_fingerprint(plan_only: plan_only,
                                                              env_snapshot: env_snapshot)

          # Inject prior dialogue turns if provided (sanitized against unauthorized system injection and unescaped pin tags)
          Array(conversation_history).each do |turn|
            sanitized = Rubik::Text::ConversationRows.sanitize_dialogue_turn(turn)
            @history << sanitized if sanitized
          end

          Rubik::Storage::Vakanuvis::Orientation.inject_session_start!(@history, @shell_deps.runtime_manager, config: @shell_deps.config)
          @history << { role: "user", content: formatted_task }

          on_run_ready&.call(self)
          execute_steps(opts: opts, plan_only: plan_only, prompt_fresh: true)
        ensure
          @loop_context&.dispose
          @cancellation_token = nil
          @cancel_check = nil
        end
      end

      # auto: unattended auto-extension (!goal auto-continue) — an honest notice, not a fake "User approved".
      def continue_loop(extra_steps = 20, plan_only: nil, auto: false)
        # run()'ın ensure'i eski alt bağlamı imha etti; taze ctx.extend kur —
        # ResumeWindow tek home (#475), koşu sonunda imha et.
        plan_only = @plan_only if plan_only.nil?
        resume_window.reopen_context!
        begin
          subagent_notice_inbox.keep_for_continuation # retention seam: SubagentNoticeInbox#keep_for_continuation
          extend_budget(extra_steps)
          opts = resume_request_opts(plan_only: plan_only) # keeps run(model:)'s override (issue #679)

          # Plan 61 D-14: notifications travel as their own user message — appending to
          # @history.last may target a tool/tool-less row that formatters mangle.
          approval = auto ? "Step budget auto-extended (unattended continuation, agent.goal_auto_continue_limit)." : "User approved extending step budget by #{extra_steps} steps."
          continuation_msg = "<step_budget_extended extra=\"#{extra_steps}\" new_max=\"#{@max_steps}\" " \
                             "current=\"#{@step_count}\" auto=\"#{auto}\" " \
                             "message=\"#{approval} " \
                             "Continue working toward completion.\" />"
          @history << { role: "user", content: continuation_msg }
          execute_steps(opts: opts, plan_only: plan_only)
        ensure
          resume_window.close_context!
        end
      end

      # ── !goal resume (issue #106) ─────────────────────────────────────
      # İki giriş, tek sözleşme: run() ASLA çağrılmaz (history/sayaçları
      # sıfırlar, @goal_mode'u ezer); ikisi de execute_steps'in devam
      # sözleşmesi üzerinden yürür (continue_loop'un aynı yolu).

      # Süreç-içi resume (Faz 1): hayatta kalan Loop örneğinde history
      # prefix'i nesne-özdeş kalır, yalnızca goal_resumed imzası eklenir.
      # Sub-context ve imza düzeni ResumeWindow işbirlikçisindedir (issue
      # #475): resume_window.reopen_context! askılı koşunun ESKİ alt
      # bağlamını LIFO disipliniyle imha eder, sonra taze bir ctx.extend
      # kurar — yoksa her suspend/resume döngüsü ölü bir çocuk sızdırır (§6).
      def resume!(reason:, suspended_at: nil, attempt: 1)
        resume_window.reopen_context!
        begin
          resume_window.stamp_resume_marker!(reason: reason, suspended_at: suspended_at, attempt: attempt)
          execute_steps(opts: resume_request_opts(plan_only: @plan_only), plan_only: @plan_only)
        ensure
          resume_window.close_context!
        end
      end

      # Çapraz-süreç resume (Faz 2a, Σ-only): taze Loop örneğine resume
      # penceresi kurulur — [system-prompt, goal modu] → [task] → [Σ satırı] →
      # [goal_resumed imzası]. @goal_mode resume_from'un KENDİSİ tarafından
      # true set edilir (handler'a sızmaz). Sayaçlar Σ damgasındaki meta'dan
      # mutlak geri yüklenir; ilk kabul YENİ satır yazar (ledger_prev →
      # askı satırı), zincir ve rev monotonluğu mevcut sözleşmeyle sürer.
      def resume_from(goal_text:, ledger:, reason:, suspended_at: nil, attempt: 1, counters: {})
        @goal_mode = true
        restore_resume_counters!(counters)
        resume_window.open_context!
        begin
          env_snapshot = capture_prompt_env_snapshot
          system_prompt = render_system_prompt(mode: :goal, plan_only: false, extra_context: nil,
                                               env_snapshot: env_snapshot)
          resume_window.build_cross_process_prefix!(goal_text: goal_text, ledger: ledger,
                                                    system_prompt: system_prompt)
          @last_prompt_fingerprint = prompt_state_fingerprint(plan_only: false,
                                                              env_snapshot: env_snapshot)
          resume_window.stamp_resume_marker!(reason: reason, suspended_at: suspended_at, attempt: attempt)
          execute_steps(opts: resume_request_opts(plan_only: @plan_only), plan_only: @plan_only)
        ensure
          resume_window.close_context!
        end
      end

      # Serbest-metin turn'i için hata-sonrası devam sözleşmesi: LLM hatasıyla
      # ölen turn aynı Loop örneğinde, aynı @history ve adım bütçesiyle sürer
      # (continue_loop/resume! ile aynı execute_steps yolu; run() ASLA çağrılmaz
      # — sayaçların korunması sözleşmenin özüdür). on_step swap'ı sözleşmenin
      # parçası: ölü turn'in handler'ı eski renderer closure'ını taşır.
      def resume_turn!(reason: "llm_error_recovery", on_step: nil)
        @on_step = on_step if on_step
        # run()'ın ensure'i eski alt bağlamı imha etti; taze ctx.extend kur ve
        # koşu sonunda imha et (§C scoped sub-context disiplini — ResumeWindow
        # üzerinden, tek home).
        resume_window.reopen_context!
        begin
          # Plan 61 D-14 mold: marker kendi user mesajı olarak gider.
          @history << { role: "user", content: "<turn_resumed reason=\"#{Rubik::Platform.xml_escape(reason.to_s)[0, 300]}\" " \
                                               "step=\"#{@step_count}\" max_steps=\"#{@max_steps}\" message=\"The previous turn was interrupted by an LLM error. " \
                                               "Resuming the SAME task with full context and step budget preserved. Continue working toward completion.\" />" }
          execute_steps(opts: resume_request_opts(plan_only: @plan_only), plan_only: @plan_only)
        ensure
          resume_window.close_context!
          @loop_context = nil
        end
      end

      # Shared by both request paths (batch + streaming, Plan 63 Faz A):
      # compact the history in place and emit the :emergency_compact event
      # carrying the layer that produced the final history. Public because
      # StreamManager's compact callable drives it through the ShellDeps
      # façade. The compaction body lives in TurnExecutor#emergency_compact!
      # — one home for both channels; the announce is channel-parameterized.
      def emergency_compact_and_notify!(reason)
        turn_executor.emergency_compact!(reason)
      end

      def safe_config(key, default)
        Rubik::Config.get(@shell_deps.config, key, default)
      rescue KeyError, TypeError, NoMethodError
        default
      end

      # Turn-result contract (public: the user-channel adapter builds every
      # terminal through it; the shell drives continue_loop off loop_instance).
      def turn_result(success:, error: nil, output: nil, reason: nil)
        r = { ok: success, steps: @step_count, tokens: @total_tokens, streamed: @last_turn_streamed == true, loop_instance: self }
        r[:output] = output if output
        r[:error] = error if error
        r[:reason] = reason if reason
        r
      end

      private

      def loop_mode(plan_only, goal)
        return :plan if plan_only

        goal ? :goal : :default
      end

      # continue_loop'un opts sözleşmesinin aynısı: model override'ı yok.
      def resume_request_opts(plan_only: @plan_only)
        target_model = @active_model || @model
        opts = target_model ? { model: target_model } : {}
        if plan_only
          opts.delete(:tools)
        else
          opts[:tools] = @shell_deps.tool_registry.schemas
        end
        opts
      end

      # goal_resumed imza satırı ve sub-context düzeni ResumeWindow'da
      # (issue #475); Loop yalnızca sayaç geri yükleme ve request-opts
      # sözleşmelerini tutar.

      def restore_resume_counters!(counters)
        @step_count = counters[:steps].to_i
        @max_steps = counters[:max_steps].to_i if counters[:max_steps].to_i.positive?
        tokens = counters[:tokens].to_h
        @total_tokens = { input: (tokens[:input] || tokens["input"]).to_i,
                          output: (tokens[:output] || tokens["output"]).to_i }
      end

      # Registry-key + llm.* override resolution lives in ProviderResolver
      # (review Öneri 3). Loop keeps thin private delegates with the
      # original names/signatures so call sites and send()-based tests are
      # untouched.
      def provider_registry_key = provider_resolver.registry_key
      def provider_llm_config(key, default) = provider_resolver.llm_config(key, default)

      def execute_steps(opts:, plan_only: false, prompt_fresh: false)
        opts[:prompt_caching] = false if safe_config("llm.prompt_caching", "auto").to_s == "off" # #810 item 5: prompt-cache toggle
        @invalid_tool_count = 0
        turn_executor.reset!
        warned = false
        skip_prompt_refresh = prompt_fresh

        while @step_count < @max_steps
          check_cancelled!
          # Late-notice asymmetry is intentional: notices arriving after the
          # final step drain nowhere — the user channel (turn-end flush) and
          # manage_subagents wait remain their delivery path.
          drain_subagent_notices_into_history!
          @step_count += 1

          if skip_prompt_refresh
            skip_prompt_refresh = false
          else
            refresh_system_prompt_if_needed!(mode: loop_mode(plan_only, goal_mode?), plan_only: plan_only)
          end
          warned = @budget_manager.evaluate_step_budget_warning!(warned)
          verify_goal_ledger! if goal_mode?
          @budget_manager.evaluate_context_compaction!
          refresh_goal_ledger_row!

          if plan_only
            opts.delete(:tools)
          else
            opts[:tools] = @shell_deps.tool_registry.schemas
          end

          prov_name = provider_registry_key || "custom"

          @on_step&.call(
            type: :thinking,
            step: @step_count,
            max_steps: @max_steps,
            model: opts[:model] || @model,
            provider: prov_name
          )

          res = send_llm_request_with_recovery(opts)
          result = turn_executor.call(res, plan_only: plan_only)
          return result if result
        end

        { ok: false, error: "Max steps budget exceeded (#{@max_steps})", reason: :budget_exhausted, steps: @step_count, tokens: @total_tokens, loop_instance: self }
      end

      # Goal-ledger adım-baı yenilemesi (goal-ledger planı A): compaction
      # SONRADA, request ÖNCE — refresh her zaman güncel history referansını
      # görür (BudgetManager history'yi yeni diziye bağlar) ve güncel Σ
      # satırı her adımda garanti edilir. GOAL_LEDGER coeffect'i yoksa
      # (knob OFF ya da !goal dışı) tek satırda no-op — davranış değişmez.
      # Goal-ledger yeniden-doğrulama (plan B): :turn_finished goal
      # çalışırken HİÇ fire etmez (senkron bloklamalı !goal) — turn sınırı
      # execute_steps iterasyonudur, bu yüzden doğrudan hook. Hata
      # izolasyonu: doğrulama asla akışı bozmaz.
      def verify_goal_ledger!
        # Coeffect çözümü çağıranındır: Verifier Loop'un iç yüzünü tanımaz.
        ledger = Rubik::Coeffects.get(@shell_deps.runtime_manager&.context, Rubik::Coeffects::GOAL_LEDGER)
        return unless ledger

        Rubik::Orchestrator::GoalLedger::Verifier.verify!(ledger, trigger: :step, root_dir: @root_dir, config: @shell_deps.config)
      rescue StandardError => e
        # Dürüst kanal (Log.warn): doğrulama çöktüğünde drift tespiti
        # sessizce duramaz (sessiz-yutma yasağı; debug_warn ENV-gated no-op).
        Rubik::Log.warn(:orchestrator, "goal ledger verification failed (#{e.class}: #{e.message}); step continues unverified")
      end

      def refresh_goal_ledger_row!
        ledger = Rubik::Coeffects.get(@shell_deps.runtime_manager&.context, Rubik::Coeffects::GOAL_LEDGER)
        ledger&.refresh_in_history!(@history)
      rescue StandardError => e
        Rubik::Log.warn(:orchestrator, "goal ledger refresh failed (#{e.class}: #{e.message}); step continues")
      end

      def send_llm_request_with_recovery(opts)
        streaming_enabled = opts.key?(:stream) ? (opts[:stream] == true) : (provider_llm_config("stream", true) != false)

        # Plan 61 D-1/D-3: share the compaction math with the wire request —
        # Ollama needs context_limit (num_ctx) or it clips the prompt head;
        # strict providers need max_tokens or output falls back to ~1024.
        effective_opts = opts.key?(:on_retry) ? opts.dup : opts.merge(on_retry: @stream_manager.llm_retry_notifier)
        effective_opts[:context_limit] = @context_limit if @context_limit
        effective_opts[:max_tokens] = @max_output_tokens if @max_output_tokens&.positive?
        effective_opts[:stream_timeout] ||= provider_llm_config("stream_timeout", ProviderRecovery::STREAM_REQUEST_TIMEOUT)
        effective_opts[:open_timeout] ||= provider_llm_config("open_timeout", ProviderRecovery::DEFAULT_OPEN_TIMEOUT)
        effective_opts[:timeout] ||= effective_opts[:stream_timeout]
        # llm.* retry knobs join the timeout bridge above (per-call opts win).
        provider_resolver.apply_retry_defaults(effective_opts)
        provider_resolver.apply_reasoning_knobs(effective_opts)
        # Per-provider session header (opencode-style hard-400 gateways): one
        # call before the stream/batch branch covers both wire exits; the
        # identity is the shell coeffect (same anchor as the subagent lane).
        provider_resolver.apply_session_header!(
          effective_opts, Rubik::LLM::SessionHeader.session_key_from_context(@shell_deps.runtime_manager&.context)
        )

        if streaming_enabled && @provider.respond_to?(:stream_chat)
          @stream_manager.execute_streaming_request(effective_opts)
        else
          execute_batch_request(effective_opts)
        end
      end

      def execute_batch_request(opts)
        @last_turn_streamed = false
        ProviderRecovery.with_recovery(config: @shell_deps.config, compact: method(:emergency_compact_and_notify!)) do
          @provider.complete(@history, opts)
        end
      end
    end
  end
end
