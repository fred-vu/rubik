# frozen_string_literal: true

require "pathname"
require_relative "../coeffects"
require_relative "../platform"
require_relative "../service_registration"

module Rubik
  module Runtime
    module IndexService
      module_function

      def register(context_or_manager, index)
        Rubik::ServiceRegistration.call(context_or_manager) do |ctx|
          next index unless ctx

          ctx.provide(Rubik::Coeffects::CONTEXT_INDEX, index)
          index
        end
      end

      def sync_roots(context_or_manager, index, additional_roots:, ast_graph: nil, cache_store: nil)
        return unless index

        index.additional_roots = Array(additional_roots)
        index.full_scan

        context_or_manager.reconcile_all if context_or_manager.respond_to?(:reconcile_all)

        if ast_graph
          root_d = index.root_dir

          # Retry failed parsers at each new indexing batch (issue #1005).
          Rubik::AST::TreeSitterExtractor.retry_failed_parsers! if defined?(Rubik::AST::TreeSitterExtractor)

          supported_exts = defined?(Rubik::AST::Extractor) ? Rubik::AST::Extractor.supported_extensions : []
          indexed_set = ast_graph.indexed_paths.to_h { |path| [Rubik::Platform.normalize_path(File.expand_path(path)), true] }
          indexed_any = false

          # Skip files already cleanly loaded in ast_graph so root syncs do not
          # re-parse the whole repo; still retry :failed/:unavailable entries
          # after retry_failed_parsers!.
          index.files.each_key do |rel_file|
            ext = File.extname(rel_file).downcase
            next unless supported_exts.include?(ext)

            full_path = File.expand_path(rel_file, root_d)
            next unless File.exist?(full_path)

            norm = Rubik::Platform.normalize_path(full_path)
            next if indexed_set[norm] && ![:failed, :unavailable].include?(ast_graph.extraction_status(full_path))

            ast_graph.index_file(full_path)
            indexed_any = true
          end

          if indexed_any && cache_store && File.directory?(root_d)
            begin
              ast_graph.save_to_cache(cache_store)
            rescue => e
              Rubik::Log.warn(:ast, "AST graph cache save failed (#{e.class}: #{e.message}); stale cache retained")
              nil
            end
          end
        end

        index
      end
    end
  end
end
