# frozen_string_literal: true

require_relative "../test_helper"

# Rubik::Storage::Search — saf arama metni katmanı (issue #473): sorgu
# tokenizasyonu, samanlık kurulumu, kayıt başına katlanmış alanlar ve
# token-AND aday eşiği. Dosya sistemi / Store durumundan bağımsız.
class TestStorageSearch < Minitest::Test
  def test_tokens_fold_and_split_the_query
    assert_equal [], Rubik::Storage::Search.tokens("   ")
    assert_equal ["deploy", "quarterly"], Rubik::Storage::Search.tokens("Deploy QUARTERLY")
    # TR I-sınıfı katlaması (folding.rb sözleşmesi)
    assert_equal ["irgat"], Rubik::Storage::Search.tokens("IRGAT")
  end

  def test_haystack_of_covers_title_body_and_tags_folded
    record = { "title" => "Gateway Ops", "body" => "Handshake RETRY", "tags" => ["Ağ", "ops"] }
    haystack = Rubik::Storage::Search.haystack_of(record)
    assert_equal "gateway ops\nhandshake retry\nağ\nops", haystack
  end

  def test_folded_fields_of_pairs_title_and_tags
    record = { "title" => "Gateway Ops", "tags" => ["Ağ", "OPS"] }
    assert_equal ["gateway ops", "ağ\nops"], Rubik::Storage::Search.folded_fields_of(record)
  end

  def test_matching_indices_requires_every_token
    records = [
      { "title" => "alpha beta" },
      { "title" => "alpha only" },
      { "title" => "beta alpha gamma" }
    ]
    haystacks = records.map { |r| Rubik::Storage::Search.haystack_of(r) }
    assert_equal [0, 2], Rubik::Storage::Search.matching_indices(records, haystacks, ["alpha", "beta"])
    assert_equal [0, 1, 2], Rubik::Storage::Search.matching_indices(records, haystacks, ["alpha"])
    assert_equal [], Rubik::Storage::Search.matching_indices(records, haystacks, ["alpha", "delta"])
  end

  def test_ranking_handles_empty_records_and_zero_length_haystacks_without_nan
    empty_corpus = [{ records: [], haystacks: [], folded_fields: [], has: [[]] }]
    assert_equal [], Rubik::Storage::Ranking.rank(tokens: ["alpha"], corpus: empty_corpus, require_all: true)

    zero_dl_rec = { "type" => "note", "row" => 1, "updated_at" => "2026-01-01T00:00:00Z" }
    zero_dl_corpus = [{ records: [zero_dl_rec], haystacks: [""], folded_fields: [["", ""]], has: [[true]] }]
    assert_equal [zero_dl_rec], Rubik::Storage::Ranking.rank(tokens: ["alpha"], corpus: zero_dl_corpus, require_all: true)
  end

  def test_ranking_preserves_exact_tie_breaking_order
    # Identical score (same haystack and fields): tie-break by updated_at DESC, then type ASC, then row ASC.
    r1 = { "type" => "note", "row" => 2, "updated_at" => "2026-01-01T00:00:00Z" }
    r2 = { "type" => "note", "row" => 1, "updated_at" => "2026-01-01T00:00:00Z" }
    r3 = { "type" => "goal", "row" => 9, "updated_at" => "2026-01-01T00:00:00Z" }
    r4 = { "type" => "wiki", "row" => 5, "updated_at" => "2026-02-01T00:00:00Z" }
    records = [r1, r2, r3, r4]
    corpus = [{
      records: records,
      haystacks: Array.new(4, "alpha"),
      folded_fields: Array.new(4, ["alpha", ""]),
      has: [Array.new(4, true)]
    }]

    ranked = Rubik::Storage::Ranking.rank(tokens: ["alpha"], corpus: corpus, require_all: true)
    assert_equal [r4, r3, r2, r1], ranked
  end
end
