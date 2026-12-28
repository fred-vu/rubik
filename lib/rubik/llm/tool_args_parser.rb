# frozen_string_literal: true

require "json"

module Rubik
  module LLM
    # Shared tool-call argument JSON parser for batch providers and stream
    # assembly. Returns [args_hash, malformed_fragment_or_nil], preserving
    # rejected payloads so executors can echo them back to the model.
    module ToolArgsParser
      module_function

      def parse(raw, allow_empty_string: false, on_parse_error: nil)
        return [raw, nil] if raw.is_a?(Hash)
        return [{}, nil] if raw.nil?

        if raw.is_a?(String)
          return [{}, nil] if allow_empty_string && raw.empty?

          begin
            parsed = JSON.parse(raw)
            parsed.is_a?(Hash) ? [parsed, nil] : [{}, raw]
          rescue JSON::ParserError
            on_parse_error&.call(raw)
            [{}, raw]
          end
        else
          [{}, raw.to_s]
        end
      end
    end
  end
end
