# frozen_string_literal: true

require_relative "../test_helper"
require_relative "test_ui_capability"

class TestUISpinner < Minitest::Test
  # A TTY with a deliberately narrow window so message truncation is visible.
  class NarrowTTYIO < FakeTTYIO
    def winsize
      [30, 12]
    end
  end

  def setup
    @tmp_dirs = []
    @env_snapshot = snapshot_env("REDUCE_MOTION")
  end

  def teardown
    restore_env(@env_snapshot)
    @tmp_dirs.each { |d| FileUtils.rm_rf(d) }
  end

  def fresh_config
    root = Dir.mktmpdir("rubik_spin")
    home = Dir.mktmpdir("rubik_spin_home")
    @tmp_dirs << root << home
    Rubik::Config.new(root_dir: root, home_dir: home)
  end

  def theme
    Rubik::UI::Theme.new(enabled: true)
  end

  def test_start_and_stop_lifecycle_on_tty
    io = FakeTTYIO.new
    spinner = Rubik::UI::Spinner.new(io, theme)

    spinner.start(step: 1, max_steps: 40)
    assert spinner.spinning?

    spinner.stop
    refute spinner.spinning?
  end

  def test_stop_is_idempotent
    spinner = Rubik::UI::Spinner.new(FakeTTYIO.new, theme)
    spinner.stop
    spinner.stop
    refute spinner.spinning?
  end

  def test_repeated_cycles_do_not_leak_threads
    baseline = Thread.list.size
    spinner = Rubik::UI::Spinner.new(FakeTTYIO.new, theme)

    50.times do
      spinner.start(step: 1, max_steps: 10)
      spinner.stop
    end

    assert_operator Thread.list.size, :<=, baseline + 1,
                    "spinner threads must not accumulate (AGENTS.md leaked-side-effect rule)"
  ensure
    spinner&.kill
  end

  def test_kill_alias_matches_stop
    spinner = Rubik::UI::Spinner.new(FakeTTYIO.new, theme)
    spinner.start
    spinner.kill
    refute spinner.spinning?
  end

  def test_disabled_via_config_never_spins
    config = fresh_config
    config.set("ui.spinner", false)
    spinner = Rubik::UI::Spinner.new(FakeTTYIO.new, theme, config: config)

    refute spinner.enabled?
    spinner.start
    refute spinner.spinning?
  end

  def test_context_dispose_kills_live_spinner_via_lifo_inverse
    # The AGENTS.md guarantee, actually exercised: a live spinner thread is
    # terminated by the context's registered inverse, not by happenstance.
    ctx = Rubik::Runtime::Context.new
    spinner = Rubik::UI::Spinner.new(FakeTTYIO.new, theme)
    ctx.on_dispose { spinner.kill }

    spinner.start(step: 1, max_steps: 5)
    assert spinner.spinning?
    ctx.dispose
    refute spinner.spinning?
  end

  def test_tick_failure_is_reported_not_silently_swallowed
    # AGENTS.md §5 (Silent Failure Swallowing): a tick-thread IO failure must
    # be reported to stderr and end the thread — never vanish silently.
    broken_later = Class.new do
      def initialize
        @broken = false
      end

      attr_accessor :broken

      def tty?
        true
      end

      def print(*)
        raise IOError, "simulated stream failure" if @broken

        nil
      end

      def flush; end
    end

    io = broken_later.new
    spinner = Rubik::UI::Spinner.new(io, theme)

    captured_stderr = StringIO.new
    original_stderr = $stderr
    $stderr = captured_stderr
    begin
      spinner.start(step: 1, max_steps: 5)
      assert spinner.spinning?

      io.broken = true # next tick's spin raises inside the tick thread
      assert wait_until(2.0, step: 0.02) { !spinner.spinning? }, "tick thread must exit after its failure"

      refute spinner.spinning?, "tick thread must exit after its failure"
      assert_includes captured_stderr.string, "spinner tick failed:",
                      "tick failure must be reported to stderr, never silently swallowed"
    ensure
      $stderr = original_stderr
      begin
        spinner.stop
      rescue StandardError
        # io is broken by design; best-effort cleanup only
      end
    end
  end

  def test_render_service_refresh_keeps_omega_accumulator_bounded
    # Zero-restart rule: N refreshes must not stack N delete/kill inverses
    # into the Omega accumulator (each provide keeps exactly one inverse).
    shell = Rubik::REPL::Shell.new(config: fresh_config, output: StringIO.new)
    baseline = shell.runtime_manager.context.disposable_count

    50.times { shell.refresh_ui! }

    assert_equal baseline, shell.runtime_manager.context.disposable_count,
                 "refresh_ui! must swap services without growing Omega"
  ensure
    shell&.stop
  end

  # Issue #1023: one tty-spinner frame clears one line, so an over-wide
  # message must be fitted to the terminal before it reaches the renderer.
  def test_updated_message_is_truncated_to_terminal_width
    io = NarrowTTYIO.new
    spinner = Rubik::UI::Spinner.new(io, Rubik::UI::Theme.new(enabled: false))
    message = spinner.send(:fitted_message, "Thinking [1/40] · 5s (ctrl+c: interrupt)")

    assert_operator Rubik::UI::Frame.display_width(message), :<=, Rubik::UI::Frame.width(io) - 2
    assert_includes message, Rubik::UI::Theme.new(enabled: false).glyph(:ellipsis)
  end

  # Issue #1023: REDUCE_MOTION opts into a static single line — no thread,
  # no animation, no ctrl+c suffix that belongs to the animated tick.
  def test_reduce_motion_prints_one_static_line_without_a_thread
    ENV["REDUCE_MOTION"] = "1"
    io = FakeTTYIO.new
    spinner = Rubik::UI::Spinner.new(io, Rubik::UI::Theme.new(enabled: false))

    spinner.start(step: 1, max_steps: 10)

    refute spinner.spinning?, "static mode must not start a spin thread"
    assert_equal 1, io.string.lines.size
    assert_includes io.string, "Thinking"
    refute_includes io.string, "ctrl+c"
  ensure
    spinner&.stop
  end

  def test_reduce_motion_falsey_value_keeps_animated_mode
    ENV["REDUCE_MOTION"] = "0"
    io = FakeTTYIO.new
    spinner = Rubik::UI::Spinner.new(io, Rubik::UI::Theme.new(enabled: false))

    refute spinner.send(:reduced_motion?)
    spinner.start(step: 1, max_steps: 10)
    assert spinner.spinning?
  ensure
    spinner&.stop
  end

  # Like NO_COLOR, an empty/whitespace value must NOT opt into reduced motion.
  def test_reduce_motion_empty_or_whitespace_keeps_animated_mode
    ["", "  ", "\t"].each do |value|
      ENV["REDUCE_MOTION"] = value
      spinner = Rubik::UI::Spinner.new(FakeTTYIO.new, Rubik::UI::Theme.new(enabled: false))

      refute spinner.send(:reduced_motion?), "REDUCE_MOTION=#{value.inspect} must not opt in"
    end
  end

  def test_stop_joins_tick_thread_cooperatively_without_thread_kill
    io = FakeTTYIO.new
    spinner = Rubik::UI::Spinner.new(io, Rubik::UI::Theme.new(enabled: false))

    spinner.start(step: 1, max_steps: 5)
    assert spinner.spinning?
    thread = spinner.instance_variable_get(:@thread)
    kill_called = false
    thread.define_singleton_method(:kill) { kill_called = true }

    spinner.stop(final: "done\n")

    refute kill_called, "Spinner#stop must wake and join cooperatively rather than calling Thread#kill"
    refute thread.alive?
    refute spinner.spinning?
    assert_includes io.string, "done\n"
  end

  def test_stale_tick_thread_exits_after_stop_timeout_and_restart
    io = FakeTTYIO.new
    spinner = Rubik::UI::Spinner.new(io, Rubik::UI::Theme.new(enabled: false))

    spinner.start(step: 1, max_steps: 5)
    old_thread = spinner.instance_variable_get(:@thread)

    # Simulate stop timing out before old_thread drains, followed by a fresh start.
    old_thread.define_singleton_method(:join) { |_timeout = nil| nil }
    spinner.stop
    spinner.start(step: 2, max_steps: 5)
    new_thread = spinner.instance_variable_get(:@thread)

    refute_same old_thread, new_thread
    # Wake old_thread via real Thread#join; it must see it is no longer @thread and exit.
    Thread.instance_method(:join).bind_call(old_thread, 1)
    refute old_thread.alive?, "stale tick thread must exit rather than ticking the restarted spinner"
    assert spinner.spinning?
  ensure
    spinner&.stop
  end

  # Issue #1327: initial TTY::Spinner#spin IO must not run while holding @mutex
  # or block Spinner#start on a slow terminal write.
  def test_mutex_not_held_during_slow_initial_spin_io
    entered_print = Queue.new
    release_print = Queue.new
    slow_tty = Class.new do
      def initialize(entered, release)
        @entered = entered
        @release = release
        @first = true
      end

      def tty?
        true
      end

      def print(*)
        if @first
          @first = false
          @entered << true
          @release.pop
        end
        nil
      end

      def flush; end
    end

    io = slow_tty.new(entered_print, release_print)
    spinner = Rubik::UI::Spinner.new(io, theme)

    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    spinner.start(step: 1, max_steps: 5)
    start_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

    assert entered_print.pop(timeout: 2.0), "initial spin should invoke io.print on the tick thread"
    assert_operator start_elapsed, :<, 0.25, "Spinner#start must not block on slow initial TTY IO"

    mutex = spinner.instance_variable_get(:@mutex)
    acquired = mutex.try_lock
    assert acquired, "@mutex must not be held while initial TTY::Spinner#spin IO is blocked"
    mutex.unlock if acquired
    assert spinner.spinning?, "spinning? must return without blocking on slow initial spin IO"
  ensure
    release_print << true
    spinner&.stop
  end

  # Issue #1327: disabling Theme must suppress cursor and erase CSI escape
  # sequences even when the output reports tty? == true.
  def test_disabled_theme_emits_no_csi_escape_sequences_on_tty
    io = FakeTTYIO.new
    spinner = Rubik::UI::Spinner.new(io, Rubik::UI::Theme.new(enabled: false))

    spinner.start(step: 1, max_steps: 5)
    assert wait_until(2.0, step: 0.01) { !io.string.empty? }, "plain spinner should still render a frame"
    spinner.stop(final: "done\n")

    refute_match(/\e\[/, io.string, "Theme(enabled: false) must not emit CSI escape sequences")
    refute_includes io.string, "\e", "Theme(enabled: false) must not emit raw ESC bytes"
    assert_includes io.string, "Thinking [1/5]"
    assert_match(/\r +\r+done\n\z/, io.string,
                 "final output must follow a plain line clear, not concatenate onto the last frame")
  ensure
    spinner&.stop
  end
end
