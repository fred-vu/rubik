# frozen_string_literal: true

require_relative "../test_helper"
require "ripper"
require "rubik/coeffects"
require "rubik/repl/service_catalog"

# Issue #1349: Static contract guarding against unknown coeffect keys.
# Coeffects.canonical returns identity for unknown keys, so typos or ad-hoc
# literals would silently fail to match providers. This test cross-checks
# ServiceCatalog.wire_rows and every static literal coeffect key in lib/
# against the Rubik::Coeffects catalog.
class TestCoeffectsCatalogContract < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  LIB_DIR = File.join(ROOT, "lib")

  COEFFECT_METHODS = ["require", "provide", "unprovide", "get", "has?"].freeze
  COEFFECT_KEYWORDS = ["inject", "requires", "provides"].freeze
  CONTEXT_RECEIVER_PATTERN = /\A(?:@?(?:ctx|context|runtime_ctx|runtime_context|runtime_manager)|.*_ctx)\z/

  # Legacy internal context keys not yet promoted to Rubik::Coeffects constants.
  # Scoped by relative file path so they cannot spread; new keys must live in
  # Rubik::Coeffects.
  LEGACY_LITERAL_ALLOWLIST = {
    "lib/rubik/tools/builtins/synthesis.rb" => ["runtime_manager"],
    "lib/rubik/tools/builtins/unsynthesize.rb" => ["runtime_manager"],
    "lib/rubik/ui.rb" => ["ui", "theme"]
  }.freeze

  def self.catalog_keys
    @catalog_keys ||= begin
      canonical = Rubik::Coeffects.constants(false)
                                  .map { |name| Rubik::Coeffects.const_get(name) }
                                  .grep(String)
      aliases = Rubik::Coeffects::ALIAS_TO_CANONICAL.keys
      (canonical + aliases).map(&:downcase).uniq.freeze
    end
  end

  def test_service_catalog_wire_rows_keys_are_in_coeffects_catalog
    known = self.class.catalog_keys

    stub_shell = Object.new
    (Rubik::REPL::ServiceCatalog.reader_names + [:output, :input]).uniq.each do |reader|
      stub_shell.define_singleton_method(reader) { nil }
    end
    stub_parts = Hash.new { nil }

    wired_keys = Rubik::REPL::ServiceCatalog.wire_rows(stub_shell, stub_parts).keys
    refute_empty wired_keys, "ServiceCatalog.wire_rows must return provided coeffect keys"

    unknown = wired_keys.reject { |key| known.include?(key.to_s.downcase) }
    assert_empty unknown, "ServiceCatalog.wire_rows contains keys missing from Rubik::Coeffects: #{unknown.inspect}"
  end

  def test_lib_literal_coeffect_keys_are_in_coeffects_catalog
    violations = []

    Dir[File.join(LIB_DIR, "**", "*.rb")].each do |abs_path|
      rel_path = abs_path.delete_prefix("#{ROOT}/")
      source = File.read(abs_path)
      violations.concat(find_unknown_coeffect_literals(source, rel_path))
    end

    assert_empty violations,
                 "Found unknown literal coeffect keys in lib/:\n#{violations.join("\n")}"
  end

  def test_contract_scanner_rejects_unknown_literal_keys_and_accepts_known_ones
    bad_source = <<~RUBY
      ctx.require("unknown_coeffect_key")
      ctx.provide(:unknown_symbol_key, Object.new)
      ctx.unprovide("unknown_unprovide")
      ctx.get("unknown_get")
      ctx.has?(:unknown_has)
      @runtime_manager.register_component(
        "demo",
        inject: ["unknown_inject"],
        requires: [:unknown_req],
        provides: ["unknown_prov"]
      ) { |_c| nil }
    RUBY

    violations = find_unknown_coeffect_literals(bad_source, "lib/rubik/synthetic_bad.rb")
    assert_equal 8, violations.size, "expected all 8 unknown literal keys to be flagged, got: #{violations.inspect}"
    assert(violations.any? { |v| v.include?("unknown_coeffect_key") })
    assert(violations.any? { |v| v.include?("unknown_symbol_key") })
    assert(violations.any? { |v| v.include?("unknown_unprovide") })
    assert(violations.any? { |v| v.include?("unknown_get") })
    assert(violations.any? { |v| v.include?("unknown_has") })
    assert(violations.any? { |v| v.include?("unknown_inject") })
    assert(violations.any? { |v| v.include?("unknown_req") })
    assert(violations.any? { |v| v.include?("unknown_prov") })

    good_source = <<~RUBY
      ctx.require(Rubik::Coeffects::CONFIG)
      ctx.get("tool_registry")
      ctx.provide(:llm_client, Object.new)
      ctx.has?(:dmesg)
      ctx.provide("lsp:\#{lang}", client)
      @runtime_manager.register_component("ok", inject: [Rubik::Coeffects::CONFIG], provides: [:dmesg]) { |_c| nil }
    RUBY

    assert_empty find_unknown_coeffect_literals(good_source, "lib/rubik/synthetic_good.rb")
  end

  private

  def find_unknown_coeffect_literals(source, rel_path)
    sexp = Ripper.sexp(source)
    return [] unless sexp

    known = self.class.catalog_keys
    allowed = LEGACY_LITERAL_ALLOWLIST.fetch(rel_path, [])
    violations = []

    walk_sexp(sexp) do |node|
      case node.first
      when :method_add_arg
        check_method_call(node, rel_path, known, allowed, violations)
      when :assoc_new
        check_keyword_pair(node, rel_path, known, allowed, violations)
      end
    end

    violations
  end

  def walk_sexp(node, &)
    return unless node.is_a?(Array)

    yield node if node.first.is_a?(Symbol)
    node.each { |child| walk_sexp(child, &) if child.is_a?(Array) }
  end

  def check_method_call(node, rel_path, known, allowed, violations)
    call_node = node[1]
    arg_paren = node[2]
    return unless call_node.is_a?(Array) && call_node.first == :call

    receiver_node = call_node[1]
    method_ident = call_node[3]
    return unless method_ident.is_a?(Array) && method_ident.first == :@ident

    method_name = method_ident[1]
    line = method_ident[2]&.first
    return unless COEFFECT_METHODS.include?(method_name)

    receiver_kind = classify_receiver(receiver_node)
    return unless receiver_kind

    args = extract_call_args(arg_paren)
    key_arg = receiver_kind == :coeffects_module ? args[1] : args[0]
    literal = extract_static_literal(key_arg)
    return unless literal

    key = literal.downcase
    return if known.include?(key) || allowed.include?(key)

    violations << "#{rel_path}:#{line}: unknown coeffect key #{literal.inspect} in .#{method_name}(...)"
  end

  def check_keyword_pair(node, rel_path, known, allowed, violations)
    label = node[1]
    value = node[2]
    return unless label.is_a?(Array) && label.first == :@label

    kw = label[1].delete_suffix(":")
    line = label[2]&.first
    return unless COEFFECT_KEYWORDS.include?(kw)
    return unless value.is_a?(Array) && value.first == :array

    Array(value[1]).each do |elem|
      literal = extract_static_literal(elem)
      next unless literal

      key = literal.downcase
      next if known.include?(key) || allowed.include?(key)

      violations << "#{rel_path}:#{line}: unknown coeffect key #{literal.inspect} in #{kw}: [...]"
    end
  end

  def classify_receiver(node)
    return nil unless node.is_a?(Array)

    case node.first
    when :var_ref, :vcall
      ident = node[1]
      return nil unless ident.is_a?(Array)

      name = ident[1].to_s
      return :coeffects_module if name == "Coeffects"
      return :context if CONTEXT_RECEIVER_PATTERN.match?(name)
    when :const_path_ref
      const_ident = node[2]
      return :coeffects_module if const_ident.is_a?(Array) && const_ident[1] == "Coeffects"
    when :call
      # Chained accessors like `ctx.runtime_manager`, `@runtime_manager&.context`, `shell.runtime_manager.context`
      method_ident = node[3]
      return :context if method_ident.is_a?(Array) && ["context", "runtime_manager", "runtime_context"].include?(method_ident[1])
    end

    nil
  end

  def extract_call_args(arg_paren)
    return [] unless arg_paren.is_a?(Array)

    inner = arg_paren.first == :arg_paren ? arg_paren[1] : arg_paren
    return [] unless inner.is_a?(Array)

    if inner.first == :args_add_block
      args = inner[1]
      args.is_a?(Array) ? args : []
    else
      []
    end
  end

  def extract_static_literal(node)
    return nil unless node.is_a?(Array)

    case node.first
    when :string_literal
      content = node[1]
      return nil unless content.is_a?(Array) && content.first == :string_content

      parts = content[1..]
      return "" if parts.empty?
      return nil unless parts.all? { |part| part.is_a?(Array) && part.first == :@tstring_content }

      parts.map { |part| part[1] }.join
    when :symbol_literal
      sym = node[1]
      return nil unless sym.is_a?(Array) && sym.first == :symbol

      ident = sym[1]
      ident.is_a?(Array) ? ident[1].to_s : nil
    end
  end
end
