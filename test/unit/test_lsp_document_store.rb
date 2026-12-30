# frozen_string_literal: true

require_relative "../test_helper"

# Focused unit tests for Rubik::LSP::DocumentStore (issue #1360):
# closed-document tombstone bounding, recency-preserving eviction, and
# unchanged stage_version / reset semantics.
class TestLSPDocumentStore < Minitest::Test
  def setup
    @mutex = Mutex.new
    @cv = ConditionVariable.new
  end

  def test_closed_documents_evicts_oldest_tombstones_when_exceeding_cap
    store = Rubik::LSP::DocumentStore.new(@mutex, @cv, max_closed_documents: 3)

    ["/tmp/a.rb", "/tmp/b.rb", "/tmp/c.rb", "/tmp/d.rb", "/tmp/e.rb"].each do |path|
      store.stage_version(path, "x = 1", 1)
      store.evict(path)
    end

    assert_equal 3, store.closed_document_count
    refute store.closed?("/tmp/a.rb")
    refute store.closed?("/tmp/b.rb")
    assert store.closed?("/tmp/c.rb")
    assert store.closed?("/tmp/d.rb")
    assert store.closed?("/tmp/e.rb")
  end

  def test_re_evicting_tombstoned_path_refreshes_recency
    store = Rubik::LSP::DocumentStore.new(@mutex, @cv, max_closed_documents: 3)

    ["/tmp/a.rb", "/tmp/b.rb", "/tmp/c.rb"].each { |p| store.evict(p) }
    # Touch /tmp/a.rb so /tmp/b.rb becomes the oldest tombstone.
    store.evict("/tmp/a.rb")
    store.evict("/tmp/d.rb")

    assert_equal 3, store.closed_document_count
    assert store.closed?("/tmp/a.rb"), "re-evicted path should remain tombstoned"
    refute store.closed?("/tmp/b.rb"), "oldest untouched tombstone should be evicted"
    assert store.closed?("/tmp/c.rb")
    assert store.closed?("/tmp/d.rb")
  end

  def test_stage_version_clears_tombstone_on_reopen
    store = Rubik::LSP::DocumentStore.new(@mutex, @cv, max_closed_documents: 3)
    store.stage_version("/tmp/a.rb", "v1", 1)
    store.evict("/tmp/a.rb")
    assert store.closed?("/tmp/a.rb")

    store.stage_version("/tmp/a.rb", "v2", 2)

    refute store.closed?("/tmp/a.rb")
    assert store.open?("/tmp/a.rb")
    assert_equal 0, store.closed_document_count
  end

  def test_reset_clears_all_closed_tombstones
    store = Rubik::LSP::DocumentStore.new(@mutex, @cv, max_closed_documents: 3)
    ["/tmp/a.rb", "/tmp/b.rb"].each { |p| store.evict(p) }
    assert_equal 2, store.closed_document_count

    store.reset

    assert_equal 0, store.closed_document_count
    refute store.closed?("/tmp/a.rb")
    refute store.closed?("/tmp/b.rb")
  end

  def test_default_cap_uses_max_closed_documents_constant
    assert_operator Rubik::LSP::DocumentStore::MAX_CLOSED_DOCUMENTS, :>, 0
    store = Rubik::LSP::DocumentStore.new(@mutex, @cv)
    assert_equal 0, store.closed_document_count
  end
end
