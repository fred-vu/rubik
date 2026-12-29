# frozen_string_literal: true

require "tty-spinner"

require_relative "../log"
require_relative "capability"
require_relative "frame"
require_relative "../config_reader"

module Rubik
  module UI
    # Live status spinner shown while the orchestrator queries the LLM:
    # cycling English verbs (Claude-Code-style) plus elapsed seconds, drawn
    # on a single terminal line. Owns a background thread whose lifecycle is
    # tied to #stop/#kill; the Runtime RenderService registers `kill` as a
    # context inverse so disposed shells never leak spinner threads.
    class Spinner
      TICK_SECONDS = 0.12
      ELAPSED_STEP = 1.0

      # Wraps a TTY IO when theme color/ANSI output is disabled so
      # tty-spinner never emits cursor or erase CSI sequences (\e[...).
      class PlainOutput
        CURSOR_COL_1 = "\e[1G"
        CLEAR_LINE = "\e[2K"

        def initialize(io)
          @io = io
          @last_line_width = 0
        end

        def tty?
          @io.respond_to?(:tty?) && @io.tty?
        end

        def print(*args)
          text = args.map { |arg| sanitize(arg.to_s) }.join
          return if text.empty?

          @io.print(text)
        end

        def flush
          @io.flush if @io.respond_to?(:flush)
        end

        private

        def sanitize(str)
          cleared = str.gsub(CLEAR_LINE) do
            blank = @last_line_width.positive? ? "\r#{' ' * @last_line_width}\r" : "\r"
            @last_line_width = 0
            blank
          end
          plain = Capability.strip_ansi(cleared.gsub(CURSOR_COL_1, "\r"))
          update_line_width(plain)
          plain
        end

        def update_line_width(plain)
          plain.each_line(chomp: false) do |segment|
            if segment.include?("\n")
              @last_line_width = 0
            elsif segment.include?("\r")
              tail = segment.split("\r", -1).last.to_s
              @last_line_width = [@last_line_width, Frame.display_width(tail)].max unless tail.empty?
            else
              @last_line_width += Frame.display_width(segment)
            end
          end
        end
      end

      def initialize(io, theme, config: nil)
        @io = io
        @theme = theme
        @config = config
        @thread = nil
        @mutex = Mutex.new
        @cv = ConditionVariable.new
        @stopped = false
        @spinner = nil
        @started_at = nil
        @last_elapsed_shown = -1
      end

      def enabled?
        @config ? Rubik::Config.get(@config, "ui.spinner", true) != false : true
      end

      def spinning?
        @mutex.synchronize { !@stopped && @thread&.alive? == true }
      end

      # Starts spinning with the next verb from the theme's rotation.
      # No-op when the surface is disabled (non-TTY, tests, quiet terminals).
      def start(step: nil, max_steps: nil)
        return unless enabled?
        return if spinning?

        verb = next_verb
        step_part = step && max_steps ? " [#{step}/#{max_steps}]" : ""
        if reduced_motion?
          # Static single-line mode: no spin thread, no animation. One plain
          # line is enough on a motion-reduced terminal.
          @io.print("#{fitted_message("#{@theme.paint(verb, :accent)}#{step_part}")}\n")
          @io.flush if @io.respond_to?(:flush)
          return
        end

        initial_msg = fitted_message("#{@theme.paint(verb, :accent)}#{step_part}")
        @mutex.synchronize do
          return if !@stopped && @thread&.alive?

          @stopped = false
          @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @last_elapsed_shown = -1
          spinner = build_spinner
          @spinner = spinner
          # Initial update runs before the first spin, so tty-spinner has not
          # transitioned to :spinning yet and performs no terminal IO here.
          spinner.update(msg: initial_msg)
          @thread = spawn_tick_thread(spinner, verb, step_part)
        end
      end

      def build_spinner
        ansi = @theme.color?
        output = ansi ? @io : PlainOutput.new(@io)
        # The message template carries :spinner and :msg tokens so #update
        # actually substitutes the verb/step/elapsed text; `clear: true`
        # makes tty-spinner erase its own line on stop (no stray frame).
        TTY::Spinner.new(":spinner :msg", output: output, format: :spin,
                                          hide_cursor: ansi, clear: true)
      end

      def spawn_tick_thread(spinner, verb, step_part)
        Thread.new do
          first_tick = true
          loop do
            tick = @mutex.synchronize do
              if first_tick
                first_tick = false
              else
                @cv.wait(@mutex, TICK_SECONDS) unless @stopped
              end
              next nil if @stopped || !@thread.equal?(Thread.current) || !@spinner.equal?(spinner) || spinner.done?

              elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at
              needs_update = elapsed - @last_elapsed_shown >= ELAPSED_STEP
              @last_elapsed_shown = elapsed if needs_update
              [needs_update, elapsed]
            end
            break unless tick

            needs_update, elapsed = tick
            begin
              spinner.update(msg: fitted_message(current_message(verb, step_part, elapsed))) if needs_update
              spinner.spin
            rescue StandardError => e
              # A dead tick thread must not take the REPL down, but the
              # failure is never silent (AGENTS.md §5): report, then exit.
              Rubik::Log.warn(:ui, "spinner tick failed: #{e.class}: #{e.message}")
              @mutex.synchronize { @stopped = true if @thread.equal?(Thread.current) }
              break
            end
          end
        end
      end

      # Stops the spinner and clears its line so the caller can print freely.
      # `final:` optionally leaves a completion note on the cleared line.
      def stop(final: nil)
        thread = @mutex.synchronize do
          @stopped = true
          @cv.broadcast
          current = @thread
          @thread = nil
          current
        end
        thread&.join(0.5) if thread && thread != Thread.current

        @mutex.synchronize do
          if @spinner
            begin
              @spinner.stop
              @io.print(final) unless final.nil?
              @io.flush if @io.respond_to?(:flush)
            rescue StandardError => e
              # Cleanup must never mask the caller's in-flight exception
              # (AGENTS.md §5): report the IO failure and still nil @spinner
              # so repeated stops stay idempotent.
              Rubik::Log.warn(:ui, "spinner cleanup failed: #{e.class}: #{e.message}")
            ensure
              @spinner = nil
            end
          end
        end
      end
      alias kill stop
      alias dispose stop

      def current_message(verb, step_part, elapsed)
        seconds = elapsed.to_i
        suffix = seconds.positive? ? " · #{seconds}s" : ""
        "#{@theme.paint(verb, :accent)}#{step_part}#{suffix} (ctrl+c: interrupt)"
      end

      # REDUCE_MOTION follows the NO_COLOR convention: presence with a
      # truthy value opts into a static, animation-free single line.
      def reduced_motion?
        value = ENV.fetch("REDUCE_MOTION", nil)
        return false if value.nil? || value.strip.empty?

        !Rubik::UI::Capability::FALSY_ENV_VALUES.include?(value.strip.downcase)
      end

      # One tty-spinner frame clears exactly one line, so a wrapped message
      # would leave residue. Fit it to the terminal width (minus a small
      # safety margin) before it reaches the renderer.
      def fitted_message(message)
        Frame.truncate_plain(@theme, message, [Frame.width(@io) - 2, 1].max)
      end

      def next_verb
        @verb_index = ((@verb_index || -1) + 1) % @theme.spinner_verbs.size
        @theme.spinner_verbs[@verb_index]
      end
    end
  end
end
