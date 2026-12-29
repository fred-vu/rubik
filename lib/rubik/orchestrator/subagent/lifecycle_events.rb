# frozen_string_literal: true

require_relative "../../events"
require_relative "../../log"
require_relative "notices"

module Rubik
  module Orchestrator
    module Subagent
      # Emits UI-agnostic, sanitized subagent lifecycle events over the
      # EventBus (issue #1313). Kept outside Notices::EVENTS and
      # NoticeRouter::WAKE_KINDS so informational lifecycle telemetry never
      # pollutes conversation history or wakes autonomous maestro turns.
      module LifecycleEvents
        module_function

        # Synchronous emission via Notices.emit (outside locks) so spawn /
        # redeploy callers and FIFO subscribers observe prior queued
        # state_changed events as already delivered.
        def started(inst, event_bus)
          return if event_bus.nil? || inst.nil?

          payload = build_payload(inst, state: inst.state)
          Notices.emit(event_bus, Rubik::Events::SUBAGENT_STARTED, payload,
                       fallback: "[Subagent] '#{inst.id}' started event emit failed")
        end

        # Non-blocking post via Dispatcher#post so Lifecycle#transition! can
        # safely report every state edge even when an outer caller holds the
        # instance or supervisor monitor (avoids sync_drain deadlocks).
        def state_changed(inst, event_bus, from_state:, to_state:)
          return if event_bus.nil? || inst.nil?

          fallback = "[Subagent] '#{inst.id}' state_changed event emit failed"
          return if from_state.nil? || to_state.nil? || from_state.to_sym == to_state.to_sym

          payload = build_payload(inst, state: to_state, from_state: from_state, to_state: to_state)
          if event_bus.respond_to?(:post)
            event_bus.post(Rubik::Events::SUBAGENT_STATE_CHANGED, payload,
                           subsystem: Notices::SUBSYSTEM, level: :info)
          else
            Notices.emit(event_bus, Rubik::Events::SUBAGENT_STATE_CHANGED, payload, fallback: fallback)
          end
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator, "#{fallback} (#{e.class}: #{e.message})")
        end

        # Minimal sanitized payload: never includes raw prompts, system
        # prompts, results, errors, or secrets.
        def build_payload(inst, state:, from_state: nil, to_state: nil)
          payload = {
            id: inst.id.to_s,
            parent_id: inst.parent_id.to_s,
            role: inst.role.to_s,
            type: inst.type_name.to_s,
            state: state.to_sym,
            max_steps: inst.max_steps,
            storage_id: inst.storage_id.to_s,
            started_at: inst.started_at&.iso8601
          }
          if from_state || to_state
            payload[:from_state] = from_state&.to_sym
            payload[:to_state] = to_state&.to_sym
          end
          payload
        end
      end
    end
  end
end
