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

      Run = Struct.new(:thread, :final)
      private_constant :Run

      def initialize(io, theme, config: nil)
        @io = io
        @theme = theme
        @config = config
        @run = nil
        @mutex = Mutex.new
        @cv = ConditionVariable.new
        @output_mutex = Mutex.new
      end

      def enabled?
        @config ? Rubik::Config.get(@config, "ui.spinner", true) != false : true
      end

      def spinning?
        @mutex.synchronize { @run&.thread&.alive? == true }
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

        @mutex.synchronize do
          return if @run&.thread&.alive?

          run = Run.new
          run.thread = Thread.new do
            # A restart after a timed-out join must wait for the previous
            # worker to restore the cursor before drawing.
            @output_mutex.synchronize { render(run, verb, step_part) }
          end
          @run = run
        end
      end

      # Signal the worker and wait briefly for cleanup, even on a slow TTY.
      # `final:` optionally leaves a completion note on the cleared line.
      def stop(final: nil)
        thread = @mutex.synchronize do
          return unless @run

          @run.final = final
          current = @run.thread
          @run = nil
          @cv.broadcast
          current
        end
        thread.join(0.5) unless thread == Thread.current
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

      private

      def render(run, verb, step_part)
        return unless @mutex.synchronize { @run.equal?(run) }

        message = fitted_message("#{@theme.paint(verb, :accent)}#{step_part}")
        if @theme.color?
          spinner = TTY::Spinner.new(":spinner :msg", output: @io, format: :spin,
                                                     hide_cursor: true, clear: true)
          spinner.update(msg: message)
          animate(run, spinner, verb, step_part)
        else
          # Even with hide_cursor off, tty-spinner moves and clears the line.
          @io.print("#{Capability.strip_ansi(message)}\n")
          @io.flush if @io.respond_to?(:flush)
          @mutex.synchronize { @cv.wait(@mutex) while @run.equal?(run) }
        end
      rescue StandardError => e
        Rubik::Log.warn(:ui, "spinner tick failed: #{e.class}: #{e.message}")
      ensure
        finish(run, spinner)
      end

      def animate(run, spinner, verb, step_part)
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        last_elapsed_shown = -1
        loop do
          spinner.spin
          active = @mutex.synchronize do
            @cv.wait(@mutex, TICK_SECONDS) if @run.equal?(run)
            @run.equal?(run)
          end
          break unless active && !spinner.done?

          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
          if elapsed - last_elapsed_shown >= ELAPSED_STEP
            last_elapsed_shown = elapsed
            spinner.update(msg: fitted_message(current_message(verb, step_part, elapsed)))
          end
        end
      end

      def finish(run, spinner)
        spinner&.stop
        final = @mutex.synchronize { run.final }
        @io.print(final) unless final.nil?
        @io.flush if @io.respond_to?(:flush)
      rescue StandardError => e
        Rubik::Log.warn(:ui, "spinner cleanup failed: #{e.class}: #{e.message}")
      ensure
        @mutex.synchronize { @run = nil if @run.equal?(run) }
      end
    end
  end
end
