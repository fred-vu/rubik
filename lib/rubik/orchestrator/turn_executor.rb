# frozen_string_literal: true

require "json"
require_relative "../platform"
require_relative "../text/message_shapes"
require_relative "tool_call_id"
require_relative "tool_history"
require_relative "provider_recovery"
require_relative "turn_executor/json_call_fallback"

module Rubik
  module Orchestrator
    # THE shared response-processing spine for both agent channels (the
    # agent-turn-executor plan): Loop (user channel) and Subagent::StepRunner
    # (subagent channel) become thin parameterizations of this executor —
    # neither carries its own copy of "one provider response → history
    # mutations → (nudge | final text | tool dispatch) → turn decision".
    #
    # Stateless-per-call: one instance per channel, built eagerly by its
    # owner in Loop#initialize. Channel policy lives in the adapters (Channel
    # base + UserChannel + SubagentChannel); request assembly stays
    # channel-native on purpose — stream vs batch and their recovery stacks
    # genuinely differ, so the channel hands the executor the raw response
    # and ProviderRecovery keeps wrapping the provider CALL at its three
    # sites. The compaction actuator it drives (emergency_compact!) has
    # exactly one home: here.
    class TurnExecutor
      # JSON-text tool-call fallback (Plan 61): the parser lives in the
      # JsonCallFallback leaf (issue #750's string-literal-aware repair); this
      # delegation keeps the public class-level surface stable.
      def self.parse_tool_call(text)
        JsonCallFallback.parse_tool_call(text)
      end

      class << self
        def extract_finish_reason(res)
          return nil unless res.respond_to?(:raw) && res.raw.is_a?(Hash)

          # Issue #968: scalar choices/choice/delta degrade instead of crashing on dig.
          raw = res.raw
          choice = raw["choices"].is_a?(Array) ? raw["choices"][0] : nil
          finish = choice.is_a?(Hash) ? choice["finish_reason"] : nil
          delta = raw["delta"].is_a?(Hash) ? raw["delta"] : {}
          raw["finish_reason"] || finish || raw["stop_reason"] || delta["stop_reason"] || raw["done_reason"]
        end

        # Registry-canonical finish detection: a call is the finish call when
        # the registry resolves it to a terminal tool (Declaration terminal:,
        # projected by Catalog). The name compare stays as the duck-typed
        # fallback — fake/dynamic registries can resolve plain objects whose
        # class carries no Declaration (a terminal?-less "finish" must still
        # complete the turn, or the loop waits forever); an unregistered case
        # variant ("Finish") downcases to finish too.
        def finish_call?(tool_registry, tool_call)
          t_name = tool_call["tool"] || tool_call[:tool]
          resolved = tool_registry.respond_to?(:get) ? tool_registry.get(t_name) : nil
          return true if resolved.respond_to?(:terminal?) && resolved.terminal?

          (resolved ? resolved.name : t_name).to_s.downcase == "finish"
        end
      end

      def initialize(channel:)
        @channel = channel
      end

      attr_reader :channel

      # Channel-owned counter (Loop's public empty_response_count reader
      # delegates here).
      def nudge_policy = channel.nudge_policy

      # Per-run reset of channel-owned counters (empty-response strikes).
      def reset!
        channel.nudge_policy.reset!
      end

      # THE seam. Processes one provider response: normalize tool calls
      # (native + JSON fallback, channel-minted ids), truncation hook,
      # plan-mode branch, empty-nudge, assistant row, finish detection,
      # tool-dispatch loop.
      #
      # Returns nil to continue the step loop, or the terminal Hash (the
      # channel's own result contract) to stop it.
      def call(res, plan_only: false)
        channel.track_usage(res)

        # safe_utf8 before strip: degraded providers can echo invalid byte
        # sequences (inside JSON string values JSON.parse would even accept
        # them) — strip regexes the text and would kill the turn on the
        # spot. Model-controlled text is sanitized at this one boundary.
        text_resp = Platform.safe_utf8(channel.response_text(res)).to_s.strip
        tool_calls = normalize_tool_calls(res, text_resp)

        handled = channel.handle_truncation(res, text_resp, tool_calls, self.class.extract_finish_reason(res).to_s)
        return nil if handled == :consumed
        return handled if handled.is_a?(Hash)

        return plan_turn(res, text_resp, tool_calls) if plan_only
        return text_turn(res, text_resp) if tool_calls.empty?

        channel.check_cancelled! if channel.respond_to?(:check_cancelled!)
        tool_turn(res, text_resp, tool_calls)
      end

      # Emergency compaction, ONE home for both channels: the compaction
      # math stays in Prompt::EmergencyCompactor.compact!, the announce is
      # channel-parameterized. Returns the layer that produced the final
      # history (the Loop seam's documented contract).
      def emergency_compact!(reason)
        limits = channel.limits
        layer = Rubik::Prompt::EmergencyCompactor.compact!(
          channel.history, context_limit: limits[:context_limit], max_output_tokens: limits[:max_output_tokens],
                           config: ProviderRecovery.compaction_config(limits[:config]),
                           absorb: channel.absorb_directive,
                           reserved_tokens: limits[:reserved_tokens] || 0
        )
        channel.announce_compaction(reason, layer)
        layer
      end

      # Capped at the same 200 chars the streaming diagnostics path
      # (:malformed_tool_args) shows the UI.
      MALFORMED_ARGS_FRAGMENT_CAP = 200

      private

      # One shared normalizer for both channels (wire-identical: every
      # provider path already emits string-keyed {"id","tool","args"} —
      # ChunkAssembler and the three batch providers). Builds fresh
      # normalized hashes with a channel-minted id per call; the JSON-text
      # fallback (Plan 61) parses a non-native model's JSON reply into one
      # call.
      def normalize_tool_calls(res, text_resp)
        # Issue #960: single funnel for both channels — scalar/junk-entry
        # tool_calls (including duck-typed subagent responses that bypass
        # Response) degrade to no calls instead of crashing on #to_a or
        # Hash lookups. (.to_a was a false guard: NoMethodError on
        # Integer/String, key/value pairs on Hash.) #969: [{}] shells degrade here too.
        raw_calls = Rubik::Text::MessageShapes.history_tool_calls(channel.raw_tool_calls(res))
        if raw_calls.empty?
          parsed = self.class.parse_tool_call(text_resp)
          raw_calls = [parsed] if parsed.is_a?(Hash) && (parsed["tool"] || parsed[:tool]).to_s.match?(/\S/) # only {"tool": ...} is a call (issue #678)
        end

        raw_calls.map.with_index do |tc, idx|
          id = ToolCallId.present_id(tc) || channel.mint_call_id(idx)
          name = tc["tool"] || tc[:tool] || tc["name"] || tc[:name]
          normalize_one_tool_call(tc, id, name)
        end
      end

      # Undecodable args (unparsable JSON string, valid non-object, native
      # non-Hash payload) are NOT dispatched as {}: the row carries
      # "malformed_args" and tool_turn writes a canonical error row quoting
      # the rejected payload (issue #55 3.4) instead of producing a
      # downstream missing-parameter or guard error the model cannot
      # connect to the real cause. The marker may also arrive pre-attached
      # from a provider-layer parse (chunk_assembler, openai_compatible,
      # ollama degrade sites). Absent/nil args stay a legal {} dispatch
      # (tools without parameters).
      def normalize_one_tool_call(call, id, name)
        raw_args = call["args"] || call[:args] || call["arguments"] || call[:arguments]
        provider_fragment = call["malformed_args"] || call[:malformed_args]
        row = { "id" => id, "tool" => name }
        case raw_args
        when String
          parsed = parse_json_args(raw_args)
          if parsed.is_a?(Hash)
            row["args"] = parsed
          else
            row["args"] = {}
            row["malformed_args"] = malformed_args_fragment(raw_args)
          end
        when Hash
          row["args"] = raw_args
        when nil
          row["args"] = {}
        else
          row["args"] = {}
          row["malformed_args"] = malformed_args_fragment(raw_args.to_s)
        end
        row["malformed_args"] = malformed_args_fragment(provider_fragment) if provider_fragment && !row["malformed_args"]
        row
      end

      def malformed_args_fragment(raw)
        # safe_utf8 first: raw model-controlled args can carry invalid byte
        # sequences (JSON.parse tolerates them inside string values), and
        # gsub with a regex source raises ArgumentError on those — the one
        # raise this bounded-error path must never produce.
        fragment = Platform.safe_utf8(raw).to_s.gsub(/\s+/, " ").strip
        fragment.length > MALFORMED_ARGS_FRAGMENT_CAP ? "#{fragment[0, MALFORMED_ARGS_FRAGMENT_CAP]}..." : fragment
      end

      def parse_json_args(raw)
        JSON.parse(raw)
      rescue JSON::ParserError
        nil
      end

      # A whole-response tool call is a format violation; prose with a JSON example is still a plan.
      def plan_turn(res, text_resp, tool_calls)
        return channel.empty_response_turn(res, channel.plan_nudge_message) if JsonCallFallback.plan_format_violation?(text_resp, tool_calls, channel.raw_tool_calls(res))

        final_text_turn(res, text_resp)
      end

      def text_turn(res, text_resp)
        return channel.empty_response_turn(res) if text_resp.empty?

        final_text_turn(res, text_resp)
      end

      def final_text_turn(res, text_resp)
        # Issue #909 decision: reasoning blocks are scoped to tool-bearing
        # turns. A text-only turn is terminal (there is no tool loop that
        # would replay the blocks into a follow-up request), so its blocks
        # are intentionally not persisted; the next request starts fresh.
        channel.nudge_policy.reset!
        channel.final_text_result(channel.final_text(res, text_resp))
      end

      def tool_turn(res, text_resp, tool_calls)
        channel.nudge_policy.reset!
        # One stitched text for the assistant row AND tool dispatch, so a
        # bare finish after truncation sees the partial (issue #547).
        final = channel.final_text(res, text_resp)
        channel.append_tool_call_row(final, tool_calls, reasoning_blocks: res.respond_to?(:reasoning_blocks) ? res.reasoning_blocks : [])
        streamed = res.respond_to?(:streamed) && res.streamed == true
        channel.announce_llm_thought(text_resp, streamed: streamed) if !text_resp.empty? && tool_calls.none? { |tc| self.class.finish_call?(channel.tool_registry, tc) }

        tool_calls.each_with_index do |tc, idx|
          # finish is exempt (pinned by test_orchestrator_stream): its args
          # are optional and the fallback text carries the message, so a
          # malformed finish must still complete the turn gracefully instead
          # of error-rowing the completion signal into a retry cycle.
          if tc["malformed_args"] && !self.class.finish_call?(channel.tool_registry, tc)
            channel.malformed_args_row(tc)
            next
          end
          result = channel.execute_tool_call(tc, final)
          next unless result

          # Pair calls that follow a terminal one (issue #548).
          tool_calls[(idx + 1)..]&.each { |later| channel.pair_skipped_tool_call(later) }
          return result
        end
        nil
      end
    end
  end
end

require_relative "turn_executor/channel"
