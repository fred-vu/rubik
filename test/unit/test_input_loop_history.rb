# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1354: InputLoop must cap @reline::HISTORY, read the last entry in
# O(1) without calling #to_a (no full-array copy per line), and clear
# history on shell teardown.
class TestInputLoopHistory < Minitest::Test
  class NoToAHistory
    attr_reader :entries

    def initialize
      @entries = []
    end

    def push(value)
      @entries.push(value)
    end

    def empty?
      @entries.empty?
    end

    def size
      @entries.size
    end

    def [](index)
      @entries[index]
    end

    def shift(count = 1)
      @entries.shift(count)
    end

    def clear
      @entries.clear
    end

    def to_a
      raise "history.to_a must not be called on the hot path"
    end
  end

  class LoopHost
    include Rubik::REPL::InputLoop

    attr_reader :executed, :reline

    def initialize(history:, max_entries: nil, grace_interactive: false)
      @reline = Module.new
      @reline.const_set(:HISTORY, history)
      @executed = []
      @max_entries = max_entries
      @interactive_prompt_loop = grace_interactive
      @config = { "ui.prompt_grace_window_ms" => 0 }
      @input = StringIO.new
      @output = StringIO.new
    end

    def interactive_input? = @interactive_prompt_loop
    def execute_input(text) = @executed << text
    def stop = nil
    def max_history_entries = @max_entries || super
  end

  def test_process_accepted_line_caps_history_and_retains_tail_without_to_a
    history = NoToAHistory.new
    host = LoopHost.new(history: history, max_entries: 5, grace_interactive: false)

    (1..12).each do |i|
      host.process_accepted_line("line-#{i}", [], nil, i.to_f)
    end

    assert_equal 5, history.size
    assert_equal ["line-8", "line-9", "line-10", "line-11", "line-12"], history.entries
  end

  def test_process_accepted_line_skips_consecutive_duplicates_without_to_a
    history = NoToAHistory.new
    host = LoopHost.new(history: history, max_entries: 5, grace_interactive: false)

    host.process_accepted_line("same", [], nil, 1.0)
    host.process_accepted_line("same", [], nil, 2.0)
    host.process_accepted_line("   ", [], nil, 3.0)
    host.process_accepted_line("next", [], nil, 4.0)

    assert_equal ["same", "next"], history.entries
  end

  def test_submit_interactive_prompt_caps_history_and_avoids_to_a
    history = NoToAHistory.new
    host = LoopHost.new(history: history, max_entries: 4, grace_interactive: true)

    (1..9).each do |i|
      host.submit_interactive_prompt("prompt-#{i}")
    end

    assert_equal 4, history.size
    assert_equal ["prompt-6", "prompt-7", "prompt-8", "prompt-9"], history.entries
  end

  def test_default_cap_constant_is_bounded_positive_integer
    assert_kind_of Integer, Rubik::REPL::InputLoop::MAX_HISTORY_ENTRIES
    assert_operator Rubik::REPL::InputLoop::MAX_HISTORY_ENTRIES, :>, 0
  end

  def test_shell_stop_clears_reline_history
    tmp = Dir.mktmpdir("rubik_history_stop")
    reline = Module.new
    reline.const_set(:HISTORY, ["first", "second"])
    cfg = Rubik::Config.new(root_dir: tmp, home_dir: File.join(tmp, "home"))
    shell = Rubik::REPL::Shell.new(config: cfg, output: StringIO.new, root_dir: tmp, reline: reline)

    refute_empty reline::HISTORY
    shell.stop
    assert_empty reline::HISTORY
  ensure
    remove_temp_dir(tmp) if tmp
  end
end
