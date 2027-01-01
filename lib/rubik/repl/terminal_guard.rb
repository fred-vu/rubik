# frozen_string_literal: true

require "monitor"
require_relative "../ui/capability"
require_relative "console_io_errors"

module Rubik
  module REPL
    # Guard protecting Reline input buffer and screen from async notices (Plan 105).
    # When reading, clears the line, prints, and calls Reline.redisplay.
    class TerminalGuard
      include MonitorMixin

      # #686: a quiet stream session has no prompt to flush the inbox.
      QUIET_INBOX_LIMIT = 100

      attr_accessor :quiet, :output, :reline

      def initialize(output: $stdout, reline: Reline, quiet: false)
        super()
        @output = output
        @reline = reline
        @quiet = quiet
        @reading = false
        @collecting = false
        @inbox = []
        @inbox_dropped = 0
        @write_monitor = Monitor.new
      end

      def reading?
        synchronize { @reading }
      end

      def with_reading
        synchronize { @reading = true }
        yield
      ensure
        synchronize { @reading = false }
      end

      def print_safe_notice(text, force: false)
        return false if text.nil? || text.to_s.empty?

        clean_text = Rubik::UI::Capability.strip_ansi(text.to_s).sub(/\A\n+/, "")
        buffered, reading = synchronize do
          if @quiet && !force
            @inbox << clean_text
            if @inbox.size > QUIET_INBOX_LIMIT
              @inbox.shift
              @inbox_dropped += 1
            end
            [true, false]
          else
            [false, @reading]
          end
        end
        return false if buffered

        write_notices([clean_text], reading: reading)
        true
      end

      def quiet?
        synchronize { @quiet }
      end

      def inbox
        synchronize { @inbox.dup }
      end

      def flush_notices!
        items, reading = synchronize do
          next [nil, false] if @inbox.empty? && @inbox_dropped.zero?

          drained = @inbox.dup
          dropped = @inbox_dropped
          @inbox.clear
          @inbox_dropped = 0
          [dropped.positive? ? ["…#{dropped} more notice(s) suppressed", *drained] : drained, @reading]
        end
        return false if items.nil?

        write_notices(items, reading: reading)
        true
      end

      # Plan 109 / #1373: blocked reading with an empty line — the only state
      # where an injected Enter cannot truncate typing. A double without
      # line_buffer cannot prove emptiness: log once, read as "not idle".
      def idle_and_empty?
        synchronize do
          return false unless @reading

          unless @reline.respond_to?(:line_buffer)
            Rubik::Log.warn_once(:missing_line_buffer, :repl, "Reline double lacks line_buffer; reactive wake skipped")
            return false
          end
          @reline.line_buffer.to_s.strip.empty?
        end
      end

      # Plan 109: wake a blocked empty readline by injecting an Enter. Reline's
      # IO gates poll and re-check their ungetc buffer, so the injection reaches
      # the blocked reader (pinned by test_reline_wakeup_contract.rb);
      # idle_and_empty? is re-evaluated under the monitor; the residual
      # check/consume window is inherent and accepted. with_reading never holds
      # this monitor during readline, so this cannot deadlock with it.
      # Issue #1373: transient failures log once and degrade to false; others
      # propagate (notice_write convention). Carry into wake! when #1372 lands.
      def safe_wakeup!
        synchronize do
          return false if @collecting || !idle_and_empty?

          unless @reline.respond_to?(:ungetc)
            Rubik::Log.warn_once(:missing_ungetc, :repl, "Reline double lacks ungetc; reactive wake skipped")
            return false
          end

          begin
            @reline.ungetc("\n".ord)
          rescue StandardError => e
            raise unless ConsoleIoErrors.transient?(e)

            ConsoleIoErrors.log_once(:wakeup, e)
            return false
          end
          true
        end
      end

      # Plan 109: paste collectors set this so a wake never injects a blank
      # Enter into pasted text — it defers to the next regular prompt.
      def with_collecting
        synchronize { @collecting = true }
        yield
      ensure
        synchronize { @collecting = false }
      end

      private

      # Terminal writes happen outside the monitor (issue #635): a blocked
      # stdout must not stall every thread waiting on guard state.
      def write_notices(items, reading:)
        # Re-check under the guard monitor: with_reading does not hold it across the user's read, so the caller's flag can be stale (#635).
        effective_reading = reading && synchronize { @reading }
        ConsoleIoErrors.notice_write(:terminal_notice_write) do
          @write_monitor.synchronize do
            @output.print "\r\e[2K" if effective_reading
            items.each { |item| @output.puts item.to_s }
            redisplay_cleanly if effective_reading
            @output.flush if @output.respond_to?(:flush)
          end
        end
      end

      def redisplay_cleanly
        if @reline.respond_to?(:line_editor) && @reline.line_editor
          le = @reline.line_editor
          le.send(:clear_rendered_screen_cache) if le.respond_to?(:clear_rendered_screen_cache, true)
        end
        @reline.redisplay if @reline.respond_to?(:redisplay)
      rescue StandardError
        nil
      end
    end
  end
end
