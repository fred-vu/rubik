# frozen_string_literal: true

require_relative "../errors"

module Rubik
  module Orchestrator
    # Raised when a cooperative cancellation token triggers during
    # Rubik::Orchestrator::Loop#run (issue #1252).
    class CancelledError < Rubik::Error
      attr_reader :reason, :step

      def initialize(reason = "turn cancelled", step: nil)
        @reason = reason.to_s
        @step = step
        super(@reason)
      end

      def self.cancelled?(token:, check:)
        (token&.cancelled? == true) || (check&.call == true)
      end

      def self.check!(token:, check:, on_step: nil, step: 0, max_steps: 0)
        return unless cancelled?(token: token, check: check)

        reason = token.respond_to?(:reason) && token.reason ? token.reason : "turn cancelled"
        on_step&.call(type: :turn_cancelled, step: step, max_steps: max_steps, reason: reason)
        raise new(reason, step: step)
      end
    end
  end
end
