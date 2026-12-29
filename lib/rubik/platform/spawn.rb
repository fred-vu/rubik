# frozen_string_literal: true

require_relative "../errors"
require_relative "../log"

module Rubik
  module Platform
    # Raised when a child-process spawn cannot even be attempted: a missing
    # working directory, or a resolved binary that vanished between resolution
    # and spawn (issue #1307).
    class SpawnError < Rubik::Error; end

    # Spawn-boundary guard shared by every process launcher (issue #1307).
    # Path#which keeps returning forward-slashed absolute paths for its other
    # callers; the Windows backslash flip happens here only, at the point where
    # CreateProcess is actually asked to start the child.
    module Spawn
      module_function

      # On Windows, CreateProcess cannot start a forward-slashed .cmd/.bat shim
      # (scoop/npm ruby-lsp.cmd): the child prints "The system cannot find the
      # path specified." before any pipe is wired, so the diagnostic reaches no
      # drain and surfaces only as a generic "handshake failed". Flip the
      # separators for argv[0] only; arguments are user data, not a binary path.
      def normalize_binary(path, windows: Rubik::Platform.windows?)
        return path if path.nil? || !windows

        path.to_s.tr("/", "\\")
      end

      # argv copy with argv[0] normalised, remaining arguments untouched.
      def prepare_argv(argv, windows: Rubik::Platform.windows?)
        parts = argv.map(&:to_s)
        parts[0] = normalize_binary(parts[0], windows: windows) unless parts.empty?
        parts
      end

      # Open3 never validates chdir:, so a missing directory surfaces as a bare
      # Errno::ENOENT that reads exactly like a missing binary.
      def validate_chdir!(chdir, context:)
        return chdir if chdir.nil? || File.directory?(chdir)

        message = "#{context} working directory does not exist: #{chdir}"
        Rubik::Log.error(:platform, message)
        raise SpawnError, message
      end

      # TOCTOU re-check: which() resolved the binary earlier, but spawn happens
      # later. Confirm the exact argv[0] is still there right before Open3 hands
      # it to the OS. Bare names (no separator) are left to the OS PATH lookup
      # on purpose — File.file? would break every "ruby"-style caller.
      def validate_binary!(binary, context:)
        return binary if binary.nil? || binary.empty?
        return binary unless binary.include?("/") || binary.include?("\\")
        return binary if File.file?(binary)

        message = if File.directory?(binary)
                    "#{context} executable path is a directory: #{binary}"
                  else
                    "#{context} executable no longer exists: #{binary}"
                  end
        Rubik::Log.error(:platform, message)
        raise SpawnError, message
      end

      # True when +error+ came from the spawn itself rather than from the
      # protocol conversation that follows it.
      def spawn_failure?(error)
        error.is_a?(SystemCallError) || error.is_a?(SpawnError)
      end

      # One diagnostic line for a handshake/spawn rescue: it labels the failure
      # for what it really was and appends the child's own stderr tail, so a
      # broken shim stops showing up only as "handshake failed" (issue #1307).
      def failure_summary(error, tail = [], context: "handshake")
        label = spawn_failure?(error) ? "spawn failed" : "#{context} failed"
        line = "#{label}: #{error.class}: #{error.message}"
        lines = Array(tail).map { |entry| entry.to_s.strip }.reject(&:empty?)
        return line if lines.empty?

        "#{line} | child stderr tail: #{lines.join(' / ')}"
      end
    end
  end
end
