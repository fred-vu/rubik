# frozen_string_literal: true

module Rubik
  module Orchestrator
    module Subagent
      # Owns the parked worker gate used to make subagent startup reversible.
      module StartGate
        def start_async(defer_start: false, &on_complete)
          run_gate = Queue.new
          return false unless arm_run_state!(run_gate)

          ready = Queue.new
          thread = spawn_worker_thread(run_gate, ready, on_complete)
          @monitor.synchronize do
            @thread = thread
            # The readiness wait moves into release_start! (still under THIS
            # monitor, never the supervisor's) so a deferred spawn can do its
            # blocking gate wait outside the supervisor critical section (#680).
            @start_ready = ready
          end
          release_start! unless defer_start
          true
        rescue StandardError
          abort_start!
          raise
        end

        # The spawn transaction releases the worker only after every
        # fallible registration step has completed.
        def release_start!
          @monitor.synchronize do
            return false unless @start_gate && !@start_aborted
            # A kill landing between activation and release must win: never
            # start a worker whose run was already cancelled (#680).
            return false if canceling? || settled? || disposed?

            # The worker arms its cleanup before enabling interrupts. Wait for
            # that signal under the instance monitor (not the supervisor's).
            @start_ready&.pop
            @start_ready = nil

            profile_name = @profile_snapshot&.name || @type_name
            profile_version = @profile_snapshot ? @profile_snapshot.profile_version.to_s : "unknown"
            @journal&.record_run_started(run: @run_seq, role: @role, type: @type_name, prompt: @prompt,
                                         profile_name: profile_name, profile_version: profile_version)
            @start_gate << :start
            @start_gate = nil
          end
          true
        end

        def abort_start!
          thread = @monitor.synchronize do
            @start_aborted = true
            gate = @start_gate
            @start_gate = nil
            gate << :abort if gate
            @thread
          end

          if thread && thread != Thread.current
            thread.join(0.5)
            if thread.alive?
              thread.kill
              thread.join(0.5) # bounded: a stuck inverse must not hang rollback (#553)
            end
          end
          cleanup_context
          true
        end

        private

        def arm_run_state!(run_gate)
          @monitor.synchronize do
            return false if @thread&.alive?

            @started_at = Time.now
            @run_started_monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            @run_started_step = @budget.current_step
            @run_seq += 1
            @start_aborted = false
            @start_gate = run_gate
            transition!(:running)
            @unit&.sync_state!
            true
          end
        end

        def spawn_worker_thread(run_gate, ready, on_complete)
          Thread.new do
            Thread.handle_interrupt(Object => :never) do
              ready << true # cleanup is armed before cancellation is enabled
              Thread.handle_interrupt(Object => :immediate) do
                run_execution_cycle if run_gate.pop == :start
              end
            ensure
              finish_worker_cycle(on_complete)
            end
          end
        end

        def finish_worker_cycle(on_complete)
          snap = snapshot_worker_completion
          if snap[:aborted]
            cleanup_context
            return
          end

          @journal&.record_run_finished(run: snap[:run_seq], state: snap[:state], result: snap[:result],
                                        result_ref: snap[:result_ref], outcome: snap[:state],
                                        error_summary: snap[:last_error],
                                        duration_ms: snap[:duration_ms],
                                        step_count: snap[:step_count],
                                        profile_name: snap[:profile_name], profile_version: snap[:profile_version])
          save_transcript! if snap[:transcript_path].nil?
          snap[:cancelled_by_operator] ? cleanup : cleanup_context
          on_complete&.call(self)
        end

        def snapshot_worker_completion
          @monitor.synchronize do
            @ended_at ||= Time.now
            profile_name = @profile_snapshot&.name || @type_name
            profile_version = @profile_snapshot ? @profile_snapshot.profile_version.to_s : "unknown"
            {
              aborted: @start_aborted,
              run_seq: @run_seq,
              state: @state.to_s,
              result: @result,
              result_ref: (result_ref if settled?),
              last_error: @last_error,
              transcript_path: @transcript_path,
              cancelled_by_operator: @cancelled_by_operator,
              duration_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @run_started_monotonic) * 1000).round,
              step_count: [@budget.current_step - @run_started_step, 0].max,
              profile_name: profile_name,
              profile_version: profile_version
            }
          end
        end
      end
    end
  end
end
