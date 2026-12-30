# frozen_string_literal: true

module Rubik
  module REPL
    # Öneri 3 (Kademe 4): Shell'den ayrılan AST ısınma bloğu. warm_ast_graph
    # ısınmayı senkron ya da arka plan thread'inde tetikler; stop_background_indexer
    # ve join_indexer_safely indexer thread'inin çökmesiz teardown'unu (Audit 1)
    # sağlar; perform_warm_ast_graph delta tarama → indeksleme → stale temizliği →
    # cache kalıcılığı zincirini yürütür.
    # Durum Shell'de yaşar (@indexer_thread, @buffer_manager, @context_index,
    # @ast_graph, @cache_store, @logger, @event_bus); mixin yalnızca ısınma
    # politikasını kodlar.
    module AstWarmup
      # #685: teardown must not block the main thread on an indexer that
      # ignores the cooperative stop flag (the flag is checked per file).
      INDEXER_JOIN_TIMEOUT = 2.0
      # #1356: bounded join after escalating a timed-out indexer thread to kill.
      INDEXER_KILL_JOIN_TIMEOUT = 0.5

      # Öneri 3 (Kademe 4): warm_ast_graph / stop_background_indexer /
      # join_indexer_safely / perform_warm_ast_graph,
      # lib/rubik/repl/ast_warmup.rb mixin'ine taşındı (AST grafiği ısınma ve
      # arka plan indexer yaşam döngüsü).

      def warm_ast_graph(async: true)
        if async
          stop_background_indexer
          if active_indexer_runs.any? { |run| run[:thread].alive? }
            debug_warn("Skipping new AST warmup: previous background indexer thread is still alive")
            return @indexer_thread
          end

          # Per-run cancellation token so a timed-out previous run can never
          # have its stop flag cleared by a subsequent warm cycle.
          stop_token = { requested: false }
          warmup_token = @ast_graph.begin_warmup if @ast_graph.respond_to?(:begin_warmup)
          thread = Thread.new do
            Thread.current[:rubik_ast_warmup_token] = warmup_token
            perform_warm_ast_graph(stop_token: stop_token)
          rescue StandardError, SystemStackError => e
            @ast_graph.finish_warmup(warmup_token, state: :failed) if warmup_token
            @logger&.warn("AST graph background indexer thread error: #{e.class}: #{e.message}")
          ensure
            Thread.current[:rubik_ast_warmup_token] = nil
          end
          @indexer_thread = thread
          active_indexer_runs << { thread: thread, stop_token: stop_token }
          ctx = @runtime_manager&.context || (respond_to?(:context) ? context : nil)
          if ctx.respond_to?(:register_disposable) && ctx != @indexer_disposable_ctx
            @indexer_disposable_ctx = ctx
            ctx.register_disposable { stop_background_indexer }
          end
          thread
        else
          stop_token = { requested: false }
          warmup_token = @ast_graph.begin_warmup if @ast_graph.respond_to?(:begin_warmup)
          previous_token = Thread.current[:rubik_ast_warmup_token]
          Thread.current[:rubik_ast_warmup_token] = warmup_token
          begin
            perform_warm_ast_graph(stop_token: stop_token)
          ensure
            Thread.current[:rubik_ast_warmup_token] = previous_token
            @ast_graph.finish_warmup(warmup_token) if warmup_token
          end
        end
      end

      # Single-homed "workspace roots changed → resync index → re-warm AST"
      # sequence (formerly hand-wired in !workspace add/remove and reactive
      # config wiring). sync_roots already performs additional_roots= +
      # full_scan + fiber reconcile; the sync re-warm keeps symbols fresh
      # before control returns to the caller.
      def sync_workspace_index!
        return unless @context_index

        Rubik::Runtime::IndexService.sync_roots(
          @runtime_manager, @context_index,
          additional_roots: @buffer_manager&.additional_roots
        )
        warm_ast_graph(async: false)
      end

      # Audit 1: teardown/join of the background indexer never crashes shutdown
      # or blocks symbol lookups; detail surfaced via debug_warn. The bounded
      # join mechanics live in Concurrency::Join; the failure log channel
      # stays here.
      #
      # Cooperative cancellation first, escalating to bounded Thread#kill +
      # bounded join when the worker does not exit within INDEXER_JOIN_TIMEOUT
      # (#1356). Cache writes use Platform.atomic_write (temp file + rename)
      # and perform_warm_ast_graph finishes warmup tokens in ensure, so killing
      # a wedged thread cannot corrupt the cache or wedge future warmups.
      def stop_background_indexer
        runs = active_indexer_runs
        runs << { thread: @indexer_thread, stop_token: nil } if @indexer_thread && runs.none? { |r| r[:thread].equal?(@indexer_thread) }
        return if runs.empty?

        request_indexer_stops(runs)
        runs.each do |run|
          result = if run[:thread].equal?(@indexer_thread)
                     join_indexer_safely(INDEXER_JOIN_TIMEOUT)
                   else
                     join_indexer_thread(run[:thread], INDEXER_JOIN_TIMEOUT)
                   end
          next unless result == :timeout

          debug_warn("Background AST indexer did not stop within #{INDEXER_JOIN_TIMEOUT}s — terminating thread")
          run[:thread].kill
          kill_result = join_indexer_thread(run[:thread], INDEXER_KILL_JOIN_TIMEOUT)
          debug_warn("Background AST indexer remained alive after kill within #{INDEXER_KILL_JOIN_TIMEOUT}s") if kill_result == :timeout
        end
        runs.select! { |run| run[:thread].alive? }
        @indexer_thread = runs.last&.fetch(:thread, nil)
      rescue StandardError => e
        debug_warn("Background AST indexer teardown failed: #{e.class}: #{e.message}")
        nil
      end

      def join_indexer_safely(timeout = nil)
        join_indexer_thread(@indexer_thread, timeout)
      end

      def join_indexer_thread(thread, timeout = nil)
        result = Rubik::Concurrency::Join.thread(thread, timeout: timeout)
        debug_warn("Background AST indexer join failed: #{result.class}: #{result.message}") if result.is_a?(StandardError)
        result
      end

      def perform_warm_ast_graph(stop_token: nil)
        stop_requested = -> { stop_token ? stop_token[:requested] : false }
        warmup_token = Thread.current[:rubik_ast_warmup_token]
        warmup_token ||= @ast_graph.begin_warmup if @ast_graph.respond_to?(:begin_warmup)
        # Retry failed parsers once per indexing batch (issue #1005).
        Rubik::AST::TreeSitterExtractor.retry_failed_parsers! if defined?(Rubik::AST::TreeSitterExtractor)
        warmup_state = :ready
        root_d = @buffer_manager&.root_dir || Dir.pwd
        delta = @context_index.incremental_scan
        indexed_files = @ast_graph.indexed_paths
        indexed_set = indexed_files.to_h { |path| [Rubik::Platform.normalize_path(File.expand_path(path)), true] }
        modified_set = delta[:modified].to_h { |rel_file| [rel_file, true] }

        # Skip delta[:added] entries already loaded cleanly in @ast_graph (e.g.
        # from a verified CacheStore on boot) so startup warm-up does not
        # re-parse the whole repo; always re-index delta[:modified] and retry
        # :failed/:unavailable entries after retry_failed_parsers!.
        candidates = (delta[:added] + delta[:modified] + @context_index.files.keys).uniq
        files_to_process = []
        candidates.each do |rel_file|
          break if stop_requested.call

          full_path = File.expand_path(rel_file, root_d)
          next unless Rubik::AST::Extractor.supports_path?(full_path) && File.exist?(full_path)

          if modified_set[rel_file]
            files_to_process << rel_file
          else
            norm = Rubik::Platform.normalize_path(full_path)
            files_to_process << rel_file if !indexed_set[norm] || [:failed, :unavailable].include?(@ast_graph.extraction_status(full_path))
          end
        end
        total_operations = files_to_process.length + delta[:deleted].length
        @ast_graph.update_warmup(warmup_token, indexed: 0, total: total_operations) if warmup_token
        completed_operations = 0

        files_to_process.each do |rel_file|
          break if stop_requested.call

          full_path = File.expand_path(rel_file, root_d)
          @ast_graph.index_file(full_path)
          completed_operations += 1
          @ast_graph.update_warmup(warmup_token, indexed: completed_operations, total: total_operations) if warmup_token
        end

        delta[:deleted].each do |rel_file|
          break if stop_requested.call

          full_path = File.expand_path(rel_file, root_d)
          @ast_graph.remove_file(full_path)
          completed_operations += 1
          @ast_graph.update_warmup(warmup_token, indexed: completed_operations, total: total_operations) if warmup_token
        end

        return if stop_requested.call

        purged = Rubik::Runtime::ASTService.purge_stale_entries!(@ast_graph, @context_index, root_d)

        if @cache_store && File.directory?(root_d) && !stop_requested.call &&
           (!files_to_process.empty? || !delta[:deleted].empty? || purged.positive?)
          @ast_graph.save_to_cache(@cache_store)
        end
      rescue StandardError, SystemStackError => e
        warmup_state = :failed
        @logger&.warn("AST graph warm failed: #{e.message}")
        @event_bus&.emit(:ast_warm_failed, error: e.message)
        nil
      ensure
        @ast_graph.finish_warmup(warmup_token, state: warmup_state) if warmup_token
      end

      private

      def request_indexer_stops(runs)
        runs.each { |run| run[:stop_token][:requested] = true if run[:stop_token] }
      end

      def active_indexer_runs
        @indexer_runs ||= []
        @indexer_runs.select! { |run| run[:thread].alive? }
        @indexer_runs
      end
    end
  end
end
