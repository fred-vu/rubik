# frozen_string_literal: true

module Rubik
  module REPL
    module Commands
      # Session-scoped log of operator-approval requests filed by the agent
      # via !request-dir (issue #806). Filing NEVER grants access: the entry
      # is inert bookkeeping for the operator (surface: !requests), who then
      # decides with !allow-dir. Purely in-memory (one instance per Shell,
      # owned by Shell#pending_path_requests) — no persistence, no config or
      # buffer-manager mutation anywhere on this path.
      class PathRequestLog
        # Structured request: {path, scope, requested_by, at, status}.
        # `status` starts "pending" and stays there until an operator acts;
        # nothing on the agent path may transition it.
        Entry = Struct.new(:path, :scope, :requested_by, :at, :status, keyword_init: true)

        # Issue #1361: cap session-scoped request log so long sessions cannot
        # accumulate unbounded entries.
        MAX_ENTRIES = 100

        def initialize(max_entries: MAX_ENTRIES)
          @max_entries = max_entries
          @entries = []
        end

        # Files one request and returns the entry. Deduplicates repeated
        # pending filings for the same (path, scope) by updating metadata and
        # refreshing recency, and evicts oldest entries beyond @max_entries.
        # Callers must not mutate manager root sets or config around this call.
        def file!(path:, scope:, requested_by:, at:)
          existing = @entries.find { |e| e.status == "pending" && e.path == path && e.scope == scope }
          if existing
            existing.requested_by = requested_by
            existing.at = at
            @entries.delete(existing)
            @entries << existing
            return existing
          end

          entry = Entry.new(path: path, scope: scope, requested_by: requested_by,
                            at: at, status: "pending")
          @entries << entry
          overflow = @entries.size - @max_entries
          @entries.shift(overflow) if overflow.positive?
          entry
        end

        # Marks matching pending requests as resolved and removes them from
        # the log so completed entries do not accumulate over long sessions.
        def resolve!(path:, scope: nil)
          resolved = []
          @entries.reject! do |entry|
            matched = entry.status == "pending" && entry.path == path && (scope.nil? || entry.scope == scope)
            if matched
              entry.status = "resolved"
              resolved << entry
            end
            matched
          end
          resolved
        end

        def clear!
          cleared = @entries.dup
          @entries.clear
          cleared
        end

        def entries
          @entries.dup
        end

        def pending
          @entries.select { |e| e.status == "pending" }
        end

        def empty?
          @entries.empty?
        end
      end
    end
  end
end
