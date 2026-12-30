# frozen_string_literal: true

require_relative "grammar_pack" # lazy-loaded tree_sitter_language_pack resolver (#871, #1301)
require_relative "parser_failure_cache"
require_relative "../log"
require_relative "extraction_result"
require_relative "treesitter/base_walker"
require_relative "treesitter/python_walker"
require_relative "treesitter/go_walker"
require_relative "treesitter/rust_walker"
require_relative "treesitter/typescript_walker"
require_relative "treesitter/c_walker"
require_relative "treesitter/zig_walker"

module Rubik
  module AST
    class TreeSitterExtractor
      @parser_generation = 0
      @generation_mutex = Mutex.new
      @failed_parsers = {}
      @transient_failures = {}
      @failure_cache = ParserFailureCache.new(failed_parsers: @failed_parsers, transient_failures: @transient_failures)

      LANGUAGE_MAP = {
        ".py" => { parser: "python", walker: TreeSitter::PythonWalker },
        ".pyi" => { parser: "python", walker: TreeSitter::PythonWalker },
        ".go" => { parser: "go", walker: TreeSitter::GoWalker },
        ".rs" => { parser: "rust", walker: TreeSitter::RustWalker },
        ".ts" => { parser: "typescript", walker: TreeSitter::TypeScriptWalker },
        ".tsx" => { parser: "tsx", walker: TreeSitter::TypeScriptWalker },
        ".mts" => { parser: "typescript", walker: TreeSitter::TypeScriptWalker },
        ".js" => { parser: "javascript", walker: TreeSitter::TypeScriptWalker },
        ".jsx" => { parser: "javascript", walker: TreeSitter::TypeScriptWalker },
        ".mjs" => { parser: "javascript", walker: TreeSitter::TypeScriptWalker },
        ".c" => { parser: "c", walker: TreeSitter::CWalker },
        ".h" => { parser: "c", walker: TreeSitter::CWalker },
        ".cpp" => { parser: "cpp", walker: TreeSitter::CWalker },
        ".hpp" => { parser: "cpp", walker: TreeSitter::CWalker },
        ".cc" => { parser: "cpp", walker: TreeSitter::CWalker },
        ".cxx" => { parser: "cpp", walker: TreeSitter::CWalker },
        ".hxx" => { parser: "cpp", walker: TreeSitter::CWalker },
        ".zig" => { parser: "zig", walker: TreeSitter::ZigWalker }
      }.freeze

      # `.h` is ambiguous (C and C++ share it): sniff C++-only constructs.
      CPP_HEADER_MARKERS = [
        /\bnamespace\s+[A-Za-z_]/, /\btemplate\s*</, /\bclass\s+[A-Za-z_]\w*\s*:/,
        /\b(?:public|private|protected)\s*:/, /\busing\s+namespace\b/, /\bstd::/
      ].freeze

      class << self
        def available?
          GrammarPack.available?
        end

        def supports?(ext)
          LANGUAGE_MAP.key?(ext.to_s.downcase)
        end

        def supported_extensions
          LANGUAGE_MAP.keys
        end

        # Pass cache_failure: false for security classifiers to retry after a bounded cooldown (#1314, #1330).
        def parser_for(lang_name, cache_failure: true)
          generation, blocked = @generation_mutex.synchronize { [@parser_generation, @failure_cache.blocked?(lang_name, cache_failure: cache_failure)] }
          return nil if blocked

          if Thread.current[:rubik_ts_parser_generation] != generation
            Thread.current[:rubik_ts_parsers] = {}
            Thread.current[:rubik_ts_parser_generation] = generation
          end
          Thread.current[:rubik_ts_parsers][lang_name] ||= begin
            parser = GrammarPack.parser(lang_name)
            @generation_mutex.synchronize { @failure_cache.record_success(lang_name) }
            parser
          rescue StandardError => e
            Rubik::Log.warn(:ast, @generation_mutex.synchronize { @failure_cache.record_failure(lang_name, e, cache_failure: cache_failure) })
            nil
          end
        end

        def retry_failed_parsers!
          @generation_mutex.synchronize { @failure_cache.clear! }
        end

        def clear_parsers!
          @generation_mutex.synchronize { [@parser_generation += 1, @failure_cache.clear!] }
          GrammarPack.reset!
          Thread.current[:rubik_ts_parsers] = {}
        end

        def extract(file_path, content = nil)
          result = extract_result(file_path, content)
          result.trustworthy? ? result.symbols : nil
        end

        # Structured outcome (issue #147): status plus best-effort symbols (AST::ExtractionResult).
        def extract_result(file_path, content = nil)
          return unavailable_result unless available?

          ext = File.extname(file_path).downcase
          code = content || (File.exist?(file_path) ? File.read(file_path) : "")
          return ExtractionResult.new(symbols: [], status: :ok, source: :tree_sitter) if code.empty?

          code = code.encode("UTF-8", invalid: :replace, undef: :replace) unless code.valid_encoding?
          mapping = mapping_for(ext, code)
          return unavailable_result unless mapping

          parser = parser_for(mapping[:parser])
          return unavailable_result("no parser for #{mapping[:parser]}") unless parser

          tree = parser.parse(code)
          return failed_result("parser returned no tree") unless tree&.root_node

          walker = mapping[:walker].new(file_path, code)
          symbols = walker.walk(tree.root_node) || []
          if root_has_error?(tree.root_node)
            return failed_result("tree-sitter reported syntax errors with no symbols") if symbols.empty?

            return ExtractionResult.new(symbols: symbols, status: :partial, source: :tree_sitter, detail: "tree-sitter reported syntax errors")
          end
          if walker.respond_to?(:truncated?) && walker.truncated?
            return ExtractionResult.new(symbols: symbols, status: :partial, source: :tree_sitter, detail: "AST walk truncated at max depth 50")
          end

          ExtractionResult.new(symbols: symbols, status: :ok, source: :tree_sitter)
        rescue StandardError, SystemStackError, ScriptError => e
          Rubik::Log.warn(:ast, "TreeSitter extraction failed for #{file_path}: #{e.message}") if ENV["RUBIK_DEBUG"]
          failed_result("#{e.class}: #{e.message}")
        end

        private

        def mapping_for(ext, code)
          mapping = LANGUAGE_MAP[ext]
          return mapping unless ext == ".h" && cpp_header?(code)

          LANGUAGE_MAP[".hpp"] || mapping
        end

        def cpp_header?(code)
          CPP_HEADER_MARKERS.any? { |marker| marker.match?(code) }
        end

        def root_has_error?(node)
          return node.has_error? if node.respond_to?(:has_error?)

          node.has_error if node.respond_to?(:has_error)
        end

        def failed_result(detail)
          ExtractionResult.new(symbols: [], status: :failed, source: :none, detail: detail)
        end

        def unavailable_result(detail = nil)
          ExtractionResult.new(symbols: [], status: :unavailable, source: :fallback, detail: detail)
        end
      end
    end
  end
end
