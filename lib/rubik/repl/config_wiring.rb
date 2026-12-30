# frozen_string_literal: true

require_relative "../config_reader"
require_relative "../log"

module Rubik
  module REPL
    # Wires reactive configuration observers to Shell subsystems.
    # Returns an array of cleanup procs (inverses) that can be unrolled on shutdown.
    module ConfigWiring
      class << self
        def wire(shell)
          config = shell.config
          return [] unless config.respond_to?(:on_change)

          cleanups = []

          cleanups << config.on_change("workspace") do |key, val, _old|
            wire_workspace_change(shell, key, val)
          end

          cleanups << config.on_change("context") do |key, val, _old|
            wire_context_change(shell, key, val)
          end

          cleanups << config.on_change("lsp") do |key, val, _old|
            wire_lsp_change(shell, key, val)
          end

          cleanups << config.on_change("ast.grammar_download_timeout_seconds") do |_key, val, _old|
            Rubik::AST::GrammarPack.download_timeout_seconds = val if defined?(Rubik::AST::GrammarPack)
          end

          ["llm", "models", "model", "providers", "router"].each do |prefix|
            cleanups << config.on_change(prefix) do |_key, _val, _old|
              wire_llm_change(shell)
            end
          end

          cleanups << config.on_change("ui") do |_key, _val, _old|
            shell.refresh_ui! if shell.respond_to?(:refresh_ui!)
          end

          cleanups << config.on_change("skills") do |_key, _val, _old|
            shell.skill_manager&.apply_config!(tool_registry: shell.tool_registry)
          end

          cleanups << config.on_change("security.command_allowlist") do |_key, val, _old|
            wire_security_change(shell, val)
          end

          cleanups << config.on_change("security.allow_safe_probes") do |_key, val, _old|
            next unless shell.guard.respond_to?(:allow_safe_probes=)

            shell.guard.allow_safe_probes = ([true, "true"].include?(val))
          end

          # Issue #809: the selectable permission gate is live-reconfigurable
          # too — a mid-session !config set must not need a restart. Unknown
          # mode values fail closed to deny inside the broker.
          cleanups << config.on_change("security.approval_mode") do |_key, val, _old|
            shell.guard.approval_mode = val if shell.guard.respond_to?(:approval_mode=)
          end

          cleanups << config.on_change("security.auto_approve") do |_key, val, _old|
            shell.guard.auto_approve = val if shell.guard.respond_to?(:auto_approve=)
          end

          # Audit destination is live-reconfigurable too (nil/blank disables,
          # Guard#audit_log_path= normalizes) — otherwise a mid-session
          # !config set security.audit_log_path would confirm silently while
          # events kept flowing to the old path.
          cleanups << config.on_change("security.audit_log_path") do |_key, val, _old|
            shell.guard.audit_log_path = val if shell.guard.respond_to?(:audit_log_path=)
          end

          # network.allow is retired: the runner reads sandbox.allow_network
          # only, so the mirror pushed writes into a key nothing reads back.
          # The incantation stays accepted; it warns instead of mirroring.
          cleanups << config.on_change("network.allow") do |_key, _val, _old|
            Rubik::Log.warn(:config, "[ConfigWiring] [DEPRECATION] Config key 'network.allow' is deprecated and has no effect. Use 'sandbox.allow_network' instead.")
          end

          cleanups
        end

        private

        def wire_workspace_change(shell, key, typed_val)
          case key
          when "workspace.additional_roots"
            changed = sync_guarded_paths(
              shell, typed_val, shell.buffer_manager&.additional_roots || [],
              label: "additional root",
              on_add: ->(r) { shell.buffer_manager&.add_root(r) },
              on_remove: ->(r) { shell.buffer_manager&.remove_root(r) }
            )
            if changed && Rubik::Config.get(shell.config, "workspace.auto_index_additional", true) && shell.context_index
              shell.context_index.additional_roots = shell.buffer_manager&.additional_roots
              shell.context_index.full_scan
              shell.warm_ast_graph(async: false) if shell.respond_to?(:warm_ast_graph)
            end
          when "workspace.allowed_external_dirs"
            sync_guarded_paths(
              shell, typed_val, shell.buffer_manager&.allowed_external_dirs || [],
              label: "allowed directory",
              on_add: lambda do |d|
                shell.buffer_manager.add_allowed_dir(d) if shell.buffer_manager.respond_to?(:add_allowed_dir)
                shell.sandbox_runner&.add_allowed_dir(d)
              end,
              on_remove: lambda do |d|
                next if shell.sandbox_runner&.scratch_dir && Rubik::Platform.path_equal?(shell.sandbox_runner.scratch_dir, d)
                next if Rubik::Workspace::TempDirBoundary.seeded_dir?(d, config: shell.config, guard: shell.guard)

                shell.buffer_manager.remove_allowed_dir(d) if shell.buffer_manager.respond_to?(:remove_allowed_dir)
                shell.sandbox_runner&.remove_allowed_dir(d)
              end
            )
          when "workspace.allow_external_writes"
            shell.buffer_manager.allow_external_writes = typed_val if shell.buffer_manager.respond_to?(:allow_external_writes=)
          when "workspace.allow_temp_dir"
            Rubik::Workspace::TempDirBoundary.sync!(
              enabled: typed_val,
              config: shell.config,
              buffer: shell.buffer_manager,
              runner: shell.sandbox_runner,
              guard: shell.guard
            )
          end
        end

        def sync_guarded_paths(shell, typed_val, current_paths, label:, on_add:, on_remove:)
          return false unless typed_val.is_a?(Array)

          base_dir = shell.buffer_manager&.root_dir || Dir.pwd
          expanded = typed_val.map { |entry| File.expand_path(entry.to_s, base_dir) }
          added = expanded - current_paths
          removed = current_paths - expanded

          added.each do |path|
            if shell.guard
              begin
                shell.guard.verify_root_safety!(path)
              rescue Rubik::Security::BlockedWriteError => e
                Rubik::Log.warn(:config, "[ConfigWiring] #{e.message}. Skipping #{label} #{path}.")
                next
              end
            end
            on_add.call(path)
          end
          removed.each { |path| on_remove.call(path) }
          added.any? || removed.any?
        end

        def wire_context_change(shell, key, _typed_val)
          return unless ["context.include", "context.exclude"].include?(key)
          return unless shell.context_index.respond_to?(:update_file_filters)

          inc = Rubik::Config.get(shell.config, "context.include", [])
          exc = Rubik::Config.get(shell.config, "context.exclude", [])
          shell.context_index.update_file_filters(includes: inc, excludes: exc)
          shell.warm_ast_graph(async: false) if shell.respond_to?(:warm_ast_graph)
        end

        def wire_lsp_change(shell, key, typed_val)
          shell.lsp_manager&.stop_all if key == "lsp.enabled" && typed_val == false
        end

        # Reactive command-allowlist wiring (Plan: komut-allowlist): config is
        # the single source of truth; the live Guard is reconfigured in place —
        # zero restart (Plan 75 pattern).
        def wire_security_change(shell, typed_val)
          return unless typed_val.is_a?(Array)
          return unless shell.guard.respond_to?(:set_allowed_commands)

          shell.guard.set_allowed_commands(typed_val)
        end

        def wire_llm_change(shell)
          shell.refresh_llm_registry! if shell.respond_to?(:refresh_llm_registry!)
        end
      end
    end
  end
end
