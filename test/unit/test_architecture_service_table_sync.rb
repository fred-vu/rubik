# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1352: keeps the per-service injection-path table in
# docs/explanation/architecture.md (§3.1) locked to REPL::ServiceCatalog::ENTRIES
# and Rubik::Coeffects so added, removed, or re-keyed services cannot drift.
class TestArchitectureServiceTableSync < Minitest::Test
  DOC_PATH = File.expand_path("../../docs/explanation/architecture.md", __dir__)
  SECTION_HEADING = "### 3.1 Per-Service Injection-Path Inventory (`ServiceCatalog`)"
  PHASE4_COEFFECTS = {
    ast_graph: Rubik::Coeffects::AST_GRAPH,
    context_index: Rubik::Coeffects::CONTEXT_INDEX
  }.freeze

  def setup
    @doc = File.read(DOC_PATH)
    @rows = parse_service_table(@doc)
  end

  def test_section_exists_and_has_rows
    assert_includes @doc, SECTION_HEADING
    refute_empty @rows, "expected §3.1 service injection-path table rows in architecture.md"
  end

  def test_documented_services_match_service_catalog_entries_exactly
    catalog_names = Rubik::REPL::ServiceCatalog::ENTRIES.map { |e| e.name.to_s }
    doc_names = @rows.map { |r| r[:service] }

    missing = catalog_names - doc_names
    extra = doc_names - catalog_names
    assert_empty missing, "ServiceCatalog entries missing from architecture.md §3.1: #{missing.inspect}"
    assert_empty extra, "Stale entries in architecture.md §3.1 not in ServiceCatalog: #{extra.inspect}"
    assert_equal doc_names.uniq, doc_names, "duplicate service rows in architecture.md §3.1"
  end

  def test_documented_coeffect_keys_match_catalog_and_coeffects_ssot
    by_service = @rows.to_h { |r| [r[:service], r] }

    Rubik::REPL::ServiceCatalog::ENTRIES.each do |entry|
      row = by_service.fetch(entry.name.to_s)
      expected_key = entry.provide || PHASE4_COEFFECTS[entry.name]

      if expected_key
        assert_includes row[:coeffect], "`\"#{expected_key}\"`",
                        "architecture.md §3.1 row for :#{entry.name} must document coeffect key #{expected_key.inspect}"
      else
        assert_equal "`—`", row[:coeffect],
                     "architecture.md §3.1 row for non-provided :#{entry.name} must mark coeffect as `—`"
      end
    end
  end

  private

  def parse_service_table(doc)
    section = doc.split(SECTION_HEADING, 2).last
    return [] unless section

    section = section.split(/^##\s/, 2).first
    section.lines.filter_map do |line|
      next unless line.start_with?("|")
      next if line.include?("| Service (") || line.match?(/^\|\s*:?-+:?\s*\|/)

      cols = line.split("|").map(&:strip)[1..]
      next unless cols && cols.size >= 3

      service = cols[0].delete("`")
      { service: service, coeffect: cols[1], path: cols[2] }
    end
  end
end
