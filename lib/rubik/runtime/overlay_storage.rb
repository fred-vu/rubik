# frozen_string_literal: true

require "json"
# save_manifest atomik yazımı Platform.atomic_write kullanır; dosyanın tek başına
# require edilmesi durumunda da çözümlenebilsin diye açık yüklenir.
require_relative "../errors"
require_relative "../platform"
require_relative "../log"
require_relative "package_inventory"
require_relative "manifest_store"
require_relative "synthesized_command_context"
require_relative "synthesized_tool_context"
require_relative "overlay_guard"
require_relative "overlay_layout"
require_relative "overlay_integrity"
require_relative "overlay_kinds"

module Rubik
  module Runtime
    # Overlay manifest/lifecycle coordinator: public facade over OverlayLayout,
    # OverlayIntegrity, OverlayKinds, OverlayGuard (issue #447), and
    # ManifestStore (issue #426), and the single home of the scrubbed-binding
    # overlay_eval sink.
    class OverlayStorage
      # Registration refusal (issue #448): register_command silently returns
      # false on a built-in name collision; eval_command turns that into
      # this typed refusal so the [OVERLAY] fallback path and the loaded
      # list stay honest. Callers rescue StandardError, so the class change
      # is transparent to them.
      class RegistrationRefusedError < Rubik::Error; end

      OVERLAY_PROC_TOOL_MUTEX = Mutex.new
      private_constant :OVERLAY_PROC_TOOL_MUTEX

      # Lazily defines a single named BaseTool subclass for proc-based overlay
      # tools without adding a load-time runtime -> tools require edge.
      def self.overlay_proc_tool_class
        return const_get(:OverlayProcTool) if const_defined?(:OverlayProcTool, false)

        OVERLAY_PROC_TOOL_MUTEX.synchronize do
          return const_get(:OverlayProcTool) if const_defined?(:OverlayProcTool, false)

          klass = Class.new(Rubik::Tools::BaseTool) do
            def initialize(name:, description:, risk:, params_schema:, handler:, runtime_context:)
              super(name: name, description: description, risk: risk,
                    maestro_blocked: [:write, :execute].include?(risk), params_schema: params_schema)
              @handler = handler
              @runtime_context = runtime_context
            end

            def execute(args = {}, ctx = nil)
              if @handler.respond_to?(:arity) && @handler.arity.zero?
                @handler.call
              elsif Rubik::Runtime::SynthesizedToolContext.accepts_context?(@handler)
                effective_ctx = ctx || @runtime_context || Rubik::Runtime::Context.new
                sealed_ctx = Rubik::Runtime::SynthesizedToolContext.wrap(effective_ctx)
                @handler.call(args, sealed_ctx)
              else
                @handler.call(args)
              end
            end
          end
          const_set(:OverlayProcTool, klass)
        end
      end

      attr_reader :root_dir, :home_dir

      COMMAND_SENTINEL = OverlayKinds::COMMAND_SENTINEL
      TOOL_SENTINEL = OverlayKinds::TOOL_SENTINEL
      Kind = OverlayKinds::Kind
      COMMAND_KIND = OverlayKinds::COMMAND_KIND
      TOOL_KIND = OverlayKinds::TOOL_KIND

      def initialize(root_dir: Dir.pwd, home_dir: ENV.fetch("HOME", nil), guard: nil, runtime_manager: nil, runtime_context: nil)
        @layout = OverlayLayout.new(root_dir: root_dir, home_dir: home_dir)
        @root_dir = @layout.root_dir
        @home_dir = @layout.home_dir
        @runtime_manager = runtime_manager
        @runtime_context = runtime_context
        # Issue #447: the guard/trust plane is OverlayGuard. The layout owns
        # the directory table and hands it over frozen; the `guard:` kwarg seam
        # is forwarded as-is, and the ManifestStore trust-mode seam (issue #426)
        # is injected as the single RUBIK_TRUST_OVERLAYS read.
        @overlay_guard = OverlayGuard.new(allowed_dirs: @layout.allowed_overlay_dirs, guard: guard,
                                          trust_mode: -> { manifest_store.trust_mode? })
        @integrity = OverlayIntegrity.new(manifest_store: manifest_store, overlay_guard: @overlay_guard,
                                          sentinels: [COMMAND_SENTINEL, TOOL_SENTINEL])
        @kinds = OverlayKinds.new(layout: @layout, manifest_store: manifest_store,
                                  overlay_guard: @overlay_guard, integrity: @integrity,
                                  load_manifest: ->(dir) { load_manifest(dir) },
                                  save_manifest: ->(dir, manifest) { save_manifest(dir, manifest) })
        ensure_directories
      end

      # Shared manifest primitives (issue #426) live on ManifestStore; this
      # store wires the overlay-dir validation + containment checks into it.
      def manifest_store
        @manifest_store ||= ManifestStore.new(validate_path: lambda { |path, dir|
          @overlay_guard.ensure_valid_overlay_dir!(dir)
          @overlay_guard.ensure_contained_path!(path, dir)
        })
      end

      def project_commands_dir
        @layout.project_commands_dir
      end

      def global_commands_dir
        @layout.global_commands_dir
      end

      def project_tools_dir
        @layout.project_tools_dir
      end

      def global_tools_dir
        @layout.global_tools_dir
      end

      def ensure_directories
        @layout.ensure_directories
      end

      def manifest_path(dir)
        manifest_store.manifest_path(dir)
      end

      def load_manifest(dir)
        manifest_store.load_manifest(dir)
      end

      def save_manifest(dir, manifest)
        manifest_store.save_manifest(dir, manifest)
      end

      def normalize_content(raw)
        @integrity.normalize_content(raw)
      end

      def record_hash(dir, filename, scope)
        @integrity.record_hash(dir, filename, scope)
      end

      def verify_integrity(file_path, dir, bootstrap_eligible: false)
        @integrity.verify_integrity(file_path, dir, bootstrap_eligible: bootstrap_eligible)
      end

      def save_command(name, code, scope: :project, description: "Custom command")
        @kinds.save(COMMAND_KIND, name, code, scope: scope, description: description)
      end

      def delete_command(name, scope: :project)
        @kinds.delete(COMMAND_KIND, name, scope: scope)
      end

      def list_commands
        # Global commands; project commands (can override global) — sıra ve dönüş şekli korunur.
        @integrity.verified_dir_entries(global_commands_dir, :global) +
          @integrity.verified_dir_entries(project_commands_dir, :project)
      end

      def load_all(shell, _manager = nil)
        @kinds.load_entries(COMMAND_KIND, list_commands) do |name, code, scope|
          eval_command(shell, name, code, scope)
          true
        end
      end

      def eval_command(shell, cmd_name, code, scope)
        description = @kinds.overlay_description(code, scope, "command")
        proc_handler = compile_command_handler(code)

        registered = shell.register_command(cmd_name, description: "#{description} [#{scope}]", custom: true) do |args, ctx|
          dispatch_command_handler(proc_handler, args, ctx, shell)
        end
        # register_command, built-in çakışmasında sessizce false döner; red,
        # load_all'un [OVERLAY] yoluna düşsün ve loaded listesi doğru kalsın.
        raise RegistrationRefusedError, "registration refused for '#{cmd_name}' (name collides with a built-in)" if registered == false
      end

      def save_tool(name, code, scope: :project, description: "Custom native tool", params_schema: nil, risk: :execute)
        @kinds.save(TOOL_KIND, name, code, scope: scope, description: description, params_schema: params_schema, risk: risk)
      end

      def delete_tool(name, scope: :project)
        @kinds.delete(TOOL_KIND, name, scope: scope)
      end

      def list_tools
        @integrity.verified_dir_entries(global_tools_dir, :global) +
          @integrity.verified_dir_entries(project_tools_dir, :project)
      end

      def load_tools(tool_registry, runtime_manager: nil, runtime_context: nil)
        @kinds.load_entries(TOOL_KIND, list_tools) do |name, code, scope|
          tool_inst = eval_tool(name, code, scope, runtime_manager: runtime_manager, runtime_context: runtime_context)
          next false unless tool_inst

          tool_registry.register(tool_inst, origin: :overlay)
          true
        end
      end

      def eval_tool(name, code, scope, runtime_manager: nil, runtime_context: nil)
        description = @kinds.overlay_description(code, scope, "tool")
        schema = parse_tool_schema(name, code)
        risk = parse_tool_risk(code)
        evaluated = overlay_eval(code)

        if evaluated.is_a?(Class) && evaluated < Rubik::Tools::BaseTool
          evaluated.new
        elsif evaluated.respond_to?(:call)
          self.class.overlay_proc_tool_class.new(
            name: name,
            description: "#{description} [#{scope}]",
            risk: risk,
            params_schema: schema,
            handler: evaluated,
            runtime_context: resolve_tool_runtime_context(runtime_manager, runtime_context)
          )
        end
      end

      private

      # Sealed default (issue #398): bare bodies are wrapped into a sealed
      # 2-arity handler binding `output` from `ctx.out` without exposing `shell`.
      def compile_command_handler(code)
        return overlay_eval(code) if handler_literal?(code)

        overlay_eval("->(args, ctx) {\noutput = ctx.respond_to?(:out) ? ctx.out : nil\n#{code}\n}")
      end

      def dispatch_command_handler(proc_handler, args, ctx, shell)
        if proc_handler.arity == 1
          proc_handler.call(args)
        elsif raw_shell_handler?(proc_handler)
          # Explicit 3-required-positional operator-trusted escape hatch (issue #398).
          out_ctx = resolve_raw_command_output(ctx, shell)
          proc_handler.call(args, out_ctx.respond_to?(:out) ? out_ctx.out : out_ctx, shell)
        else
          # Sealed path for 2-arity and variadic handlers.
          Rubik::Log.warn(:overlay, "[rubik] overlay command invoked without a dispatch CommandContext") unless ctx || ENV["RUBIK_TEST"]
          sealed_ctx = Rubik::Runtime::SynthesizedCommandContext.wrap(ctx, shell: shell)
          proc_handler.call(args, sealed_ctx)
        end
      end

      def resolve_raw_command_output(ctx, shell)
        return ctx if ctx
        return shell.output unless shell.respond_to?(:command_context)

        Rubik::Log.warn(:overlay, "[rubik] overlay command invoked without a dispatch CommandContext") unless ENV["RUBIK_TEST"]
        shell.command_context
      end

      def parse_tool_schema(name, code)
        schema_match = code.match(/# Schema:\s*(.*)/)
        return {} unless schema_match

        JSON.parse(schema_match[1])
      rescue JSON::ParserError
        Rubik::Log.warn(:overlay, "[rubik] overlay tool '#{name}' has a malformed '# Schema:' header; treating as no-arg schema")
        {}
      end

      def parse_tool_risk(code)
        risk_match = code.match(/# Risk:\s*(.*)/)
        risk = risk_match ? risk_match[1].strip.to_sym : :execute
        [:read, :write, :execute].include?(risk) ? risk : :execute
      end

      def resolve_tool_runtime_context(runtime_manager, runtime_context)
        runtime_mgr = runtime_manager || @runtime_manager
        runtime_context || @runtime_context ||
          (runtime_mgr&.context if runtime_mgr.respond_to?(:context)) ||
          Rubik::Runtime::Context.new
      end

      # A bare body containing the word "proc" (e.g. "processing") must stay
      # on the sealed path; only a trailing lambda/proc literal is an explicit
      # handler (issue #691). AST parsing is CRuby-only, so other runtimes fall
      # back to an anchored prefix check rather than a substring scan.
      def handler_literal?(code)
        source = code.to_s
        return source.strip.match?(/\A(?:->|lambda\b|proc\b)/) unless defined?(RubyVM::AbstractSyntaxTree)

        tail = RubyVM::AbstractSyntaxTree.parse(source).children.last
        return false unless tail.is_a?(RubyVM::AbstractSyntaxTree::Node)

        # A literal may also be called inline (->(...) { ... }.call(...)); that
        # is still an explicit handler, not an ordinary bare body.
        receiver = tail.type == :CALL ? tail.children.first : tail
        return true if receiver.is_a?(RubyVM::AbstractSyntaxTree::Node) && receiver.type == :LAMBDA
        return false unless receiver.type == :ITER

        call = receiver.children.first
        call.is_a?(RubyVM::AbstractSyntaxTree::Node) && call.type == :FCALL && [:lambda, :proc].include?(call.children.first)
      rescue ArgumentError, SyntaxError
        false
      end

      # The raw-shell escape hatch requires exactly three REQUIRED positional
      # parameters. A splat/optional/kwargs handler can look 3-arity by
      # `arity` (e.g. -3) but is not an explicit operator-authored contract.
      def raw_shell_handler?(handler)
        return handler.arity == 3 unless handler.respond_to?(:parameters)

        positional = handler.parameters.select { |param| [:req, :opt, :rest].include?(param[0]) }
        positional.size == 3 && positional.all? { |kind, _| kind == :req }
      end

      # Single home of the overlay eval sink and its rubocop disable: the code
      # is guard-checked at synthesis (or bootstrap acceptance) and its disk
      # hash verified against the manifest before this runs.
      def overlay_eval(code)
        eval(code, clean_eval_binding, __FILE__, __LINE__) # rubocop:disable Security/Eval -- overlay çekirdeği; sentez anında (veya bootstrap kabulünde) guard kontrolünden geçti VE disk hash'i manifestle doğrulandı (verify_integrity)
      end

      def clean_eval_binding
        Object.new.instance_eval { binding }
      end

      def sentinel_file?(path)
        @integrity.sentinel_file?(path)
      end
    end
  end
end
