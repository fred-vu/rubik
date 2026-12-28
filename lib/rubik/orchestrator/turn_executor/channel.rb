# frozen_string_literal: true

module Rubik
  module Orchestrator
    class TurnExecutor
      # The per-channel policy adapter. Base class carries the shared
      # mechanics with no-op defaults where a channel legitimately has
      # nothing to do; channel-specific terminals raise
      # NotImplementedError — a missing terminal is a construction bug,
      # not a runtime condition (fail loud at the boundary).
      class Channel
        # ── nudge policy (channel-owned so the owner's accessor delegates) ──
        def nudge_policy
          @nudge_policy ||= NudgePolicy.new
        end

        # Default empty-response policy: the shared two-strike nudge. One
        # nudge row per empty, tool-less response; terminal failure on the
        # second consecutive strike.
        def empty_response_turn(res, nudge_message = empty_nudge_message(res))
          count = nudge_policy.register_empty!
          return empty_response_failure if nudge_policy.strike?(count)

          history << { role: "user", content: nudge_message }
          nil
        end

        # ── required state ──
        def history = raise NotImplementedError, "channel must expose the mutable conversation history"

        def tool_registry = nil

        def limits
          raise NotImplementedError, "channel must expose { context_limit:, max_output_tokens:, config: }"
        end

        def mint_call_id(_idx)
          raise NotImplementedError,
                "channel must mint ToolCallId ids (unique vs deterministic is per-channel doctrine)"
        end

        # ── response shaping ──
        # Native tool-call source from a raw provider response: the
        # tool_calls attribute when present; the funnel sanitizes it.
        def raw_tool_calls(res)
          # Issue #968: no tool_calls? gate — a duck predicate doing
          # .empty? on a scalar crashes before the funnel can sanitize.
          res.respond_to?(:tool_calls) ? res.tool_calls : []
        end

        def response_text(res) = res.text.to_s

        def final_text(_res, text) = text

        def track_usage(_res) = nil

        # -> nil (not applicable) | :consumed (rows+nudge appended; executor
        # continues) | Hash (terminal error).
        def handle_truncation(_res, _text, _tool_calls, _finish_reason) = nil

        # ── nudge texts ──
        def empty_nudge_message(_res) = "Your last response was empty. Continue the task or call the finish tool."

        def plan_nudge_message
          "Plan mode: tool calls are disabled. Respond with the numbered implementation plan as plain text."
        end

        # ── announce ──
        def announce_compaction(_reason, _layer) = nil

        def announce_llm_thought(_text, **) = nil

        # Goal-ledger observation projection (plan D): related-optional
        # capability — base channel is structurally inert (subagent planes
        # never absorb); UserChannel overrides.
        def absorb_directive = nil

        # ── terminals & dispatch ──
        def empty_response_failure
          raise NotImplementedError, "channel must build its terminal empty-response failure Hash"
        end

        def final_text_result(_final_text)
          raise NotImplementedError, "channel must build its text-completion terminal Hash"
        end

        def append_tool_call_row(_final_text, _tool_calls, reasoning_blocks: [])
          raise NotImplementedError, "channel must append the assistant tool-call row"
        end

        def on_finish(_args, _fallback_text)
          raise NotImplementedError, "channel must implement its finish semantics"
        end

        def execute_tool_call(_tool_call, _text)
          raise NotImplementedError, "channel must dispatch tool calls"
        end

        # Pairing row for a skipped tool_use id (issue #548).
        def pair_skipped_tool_call(tool_call)
          ToolHistory.write(history,
                            tool_call_id: tool_call["id"],
                            tool_name: tool_call["tool"].to_s,
                            status: :error,
                            duration_ms: 0.0,
                            content: "Tool call was not executed: the turn completed on an earlier tool call.")
          nil
        end

        # Canonical error row for unparsable String args (issue #55 3.4):
        # echo the rejected payload, keep the tool_call_id paired.
        def malformed_args_row(tool_call)
          ToolHistory.write(history,
                            tool_call_id: tool_call["id"],
                            tool_name: tool_call["tool"].to_s,
                            status: :error,
                            duration_ms: 0.0,
                            content: "Malformed tool call: arguments were not parsable as a JSON object, so the " \
                                     "tool was NOT executed. Rejected payload (whitespace-collapsed, first " \
                                     "#{MALFORMED_ARGS_FRAGMENT_CAP} chars): #{tool_call['malformed_args']}. " \
                                     "Re-issue the call with complete, valid JSON arguments.")
          nil
        end
      end

      # Two-strike empty-response counter, channel-owned so the owner
      # object (Loop) can delegate its public reader.
      class NudgePolicy
        DEFAULT_STRIKE_LIMIT = 2

        attr_reader :strike_limit, :count

        def initialize(strike_limit = DEFAULT_STRIKE_LIMIT)
          @strike_limit = strike_limit
          @count = 0
        end

        # Registers one empty response and returns the running count.
        def register_empty!
          @count += 1
        end

        def reset!
          @count = 0
        end

        def strike?(count = @count)
          count >= @strike_limit
        end
      end
    end
  end
end
