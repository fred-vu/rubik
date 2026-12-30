# frozen_string_literal: true

require "digest"
require_relative "../../platform"

module Rubik
  module REPL
    module Pruner
      # Bounded LIFO snapshot stack for in-session prune undo.
      # Captures deep-cloned pre-apply window messages paired with the
      # SHA-256 fingerprint of the post-apply window so stale undos
      # (after the conversation moves on) are rejected without mutation.
      class UndoStack
        MAX_DEPTH = 10

        attr_reader :max_depth

        def initialize(max_depth: MAX_DEPTH)
          @max_depth = [max_depth.to_i, 1].max
          @lock = Mutex.new
          @entries = []
        end

        def self.fingerprint(messages)
          Digest::SHA256.hexdigest(Platform.safe_json_generate(canonicalize(Array(messages))))
        end

        def self.canonicalize(obj)
          case obj
          when Hash
            obj.each_with_object({}) { |(k, v), out| out[k.to_s] = canonicalize(v) }
               .sort_by { |k, _| k }
               .to_h
          when Array
            obj.map { |item| canonicalize(item) }
          when Symbol
            { "__symbol__" => obj.to_s }
          when String, Numeric, TrueClass, FalseClass, NilClass
            obj
          else
            { "__class__" => obj.class.name, "value" => obj.to_s }
          end
        end

        def self.deep_clone(obj)
          case obj
          when Hash
            obj.each_with_object({}) { |(k, v), out| out[deep_clone(k)] = deep_clone(v) }
          when Array
            obj.map { |item| deep_clone(item) }
          when String
            obj.dup
          else
            begin
              obj.dup
            rescue TypeError
              obj
            end
          end
        end

        def record(before_messages:, after_messages:, receipt: {})
          entry = {
            before_messages: self.class.deep_clone(Array(before_messages)),
            after_fingerprint: self.class.fingerprint(after_messages),
            receipt: receipt.is_a?(Hash) ? self.class.deep_clone(receipt).freeze : {},
            recorded_at: Time.now
          }.freeze

          @lock.synchronize do
            @entries << entry
            @entries.shift while @entries.size > @max_depth
          end
          entry
        end

        def update_latest_after_fingerprint!(messages)
          @lock.synchronize do
            return false if @entries.empty?

            top = @entries.last
            @entries[-1] = top.merge(after_fingerprint: self.class.fingerprint(messages)).freeze
            true
          end
        end

        # Pops and returns [deep_cloned_before_messages, receipt] if the
        # live window fingerprint matches the top snapshot's post-apply
        # fingerprint. Returns [nil, :empty] or [nil, :stale] without
        # modifying the stack on mismatch.
        def pop_if_matching(current_messages)
          @lock.synchronize do
            return [nil, :empty] if @entries.empty?

            top = @entries.last
            return [nil, :stale] unless self.class.fingerprint(current_messages) == top[:after_fingerprint]

            entry = @entries.pop
            [self.class.deep_clone(entry[:before_messages]), entry[:receipt]]
          end
        end

        def self.rejection_message(reason)
          if reason == :empty
            "Nothing to undo: no prune snapshots are recorded."
          else
            "Undo rejected: conversation window changed since the last prune apply. Window left untouched."
          end
        end

        def depth
          @lock.synchronize { @entries.size }
        end

        def empty?
          depth.zero?
        end

        def clear!
          @lock.synchronize { @entries.clear }
        end
      end
    end
  end
end
