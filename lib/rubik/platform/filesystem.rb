# frozen_string_literal: true

require "fileutils"
require "securerandom"

require_relative "../errors"
require_relative "../log"

module Rubik
  module Platform
    # Issue #811 (fail-closed durability): a data fsync that fails means the
    # write's durability cannot be established, so atomic_write must report
    # failure instead of returning success. `path` names the file that was
    # being written; the original fsync failure rides Exception#cause (the
    # error is raised from inside the fsync rescue, like Buffer's
    # ApplyFailedError convention).
    class DurabilityError < Rubik::Error
      attr_reader :path

      def initialize(path, cause)
        @path = path
        super("durability could not be established for #{path} (fsync failed: #{cause.class}: #{cause.message})")
      end
    end

    # File system operations (atomic writes, newline normalization).
    # Extracted from lib/rubik/platform.rb (Plan 86 D-4).
    module FileSystem
      def self.included(base)
        base.extend self
      end

      def atomic_write(target_path, content)
        dir = File.dirname(target_path)
        FileUtils.mkdir_p(dir) unless File.directory?(dir)

        existing_mode = existing_file_mode(target_path)
        tmp_file = "#{target_path}.tmp.#{::Process.pid}.#{SecureRandom.hex(12)}"
        created = false

        begin
          File.open(tmp_file, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |f|
            created = true
            write_and_fsync_io(f, target_path, content)
          end
          File.chmod(existing_mode, tmp_file) if existing_mode
          rename_with_retry(tmp_file, target_path)
          # Issue #811 step 1: force the containing directory to disk BEFORE the
          # ensure below unlinks the temp file (best-effort by design).
          fsync_parent_directory(target_path)
        ensure
          # Only remove the temp file we created; never delete a pre-placed
          # path (e.g. an attacker's symlink) that made O_EXCL fail.
          cleanup_temp_file(tmp_file) if created
        end
      end

      # Best-effort parent-directory fsync for atomic_write (issue #811).
      # POSIX: a directory opened read-only can be fsynced to make the
      # rename's directory entry durable. Windows cannot File.open a
      # directory, so the platform guard skips it there; unsupported
      # answers (EINVAL/ENOSYS/EBADF/ENOENT, NotImplementedError) and any
      # other failure are tolerated quietly with a debug log — never a
      # raise, never Kernel#warn. Unlike the data fsync this is explicitly
      # NOT fail-closed: the issue licenses best-effort for the directory
      # fsync only.
      def fsync_parent_directory(target_path)
        return if windows?

        File.open(File.dirname(target_path), File::RDONLY, &:fsync)
      rescue Errno::EINVAL, Errno::ENOSYS, Errno::EBADF, Errno::ENOENT, NotImplementedError => e
        Rubik::Log.debug(:platform,
                         "atomic_write: parent-directory fsync unsupported for #{target_path} (#{e.class}); " \
                         "rename entry not forced durable")
      rescue StandardError => e
        Rubik::Log.debug(:platform,
                         "atomic_write: parent-directory fsync failed for #{target_path} " \
                         "(#{e.class}: #{e.message}); rename entry not forced durable")
      end

      def normalize_newlines(content)
        content.to_s.gsub("\r\n", "\n")
      end

      # UTF-8 read path for project files: tags the bytes as UTF-8 regardless
      # of the OS default external encoding (Windows codepages must not leak
      # into Rubik's pipeline) and scrubs invalid sequences so the model,
      # history, and regex consumers never receive broken encoding. All
      # buffer hash computations share this path, so a broken-encoding file
      # shifts its digest once and then stays stable.
      def read_text(path)
        Rubik::Platform.safe_utf8(File.read(path, encoding: "UTF-8"))
      end

      private

      # Preserve the target's permission bits (issue #543): File.open creates
      # a 0644 temp file and rename keeps the temp's mode.
      def existing_file_mode(target_path)
        stat = File.stat(target_path)
        stat.mode & 0o7777 if stat.file?
      rescue Errno::ENOENT
        nil
      end

      def write_and_fsync_io(io, target_path, content)
        io.write(content)
        io.flush
        begin
          io.fsync
        rescue StandardError, NotImplementedError => e
          raise DurabilityError.new(target_path, e)
        end
      end

      # Atomic replace without unlinking first (closing TOCTOU), with brief
      # retries for Windows transient locks.
      def rename_with_retry(tmp_file, target_path)
        retries = 3
        begin
          File.rename(tmp_file, target_path)
        rescue SystemCallError => e
          if retries.positive?
            retries -= 1
            sleep 0.02
            retry
          end
          Rubik::Log.debug(:platform, "atomic_write failed for #{target_path}: #{e.class}: #{e.message}")
          raise
        end
      end

      def cleanup_temp_file(tmp_file)
        FileUtils.rm_f(tmp_file)
      rescue StandardError
        nil
      end
    end
  end
end
