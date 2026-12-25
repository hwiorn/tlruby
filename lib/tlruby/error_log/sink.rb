# frozen_string_literal: true

require "fileutils"

module TLRuby
  class ErrorLog
    # The files on disk: owner only, never through a symlink, the newest kept.
    # A full file is renamed to <name>.1, over the one that was there.
    class Sink
      TRIES = 50
      PAUSE_SECONDS = 0.002
      # NOFOLLOW refuses a symlink; NONBLOCK keeps a pipe from holding us.
      FLAGS = File::NOFOLLOW | File::NONBLOCK

      # @dynamic path
      attr_reader :path

      # Makes +folder+ with its parents, or takes it if it is a folder of ours.
      def self.folder!(folder)
        FileUtils.mkdir_p(File.dirname(folder), mode: 0o700)
        begin
          Dir.mkdir(folder, 0o700)
        rescue Errno::EEXIST
          # Looked at below, like one just made.
        end
        found = File.lstat(folder)
        raise IOError, "#{folder} is not a folder" unless found.directory?
        raise IOError, "#{folder} belongs to someone else" unless found.uid == Process.uid

        File.chmod(0o700, folder) unless found.mode & 0o777 == 0o700
      end

      def self.own!(file)
        found = file.stat
        raise IOError, "#{file.path} is not a file of this user" unless found.file? && found.uid == Process.uid

        file.chmod(0o600) unless found.mode & 0o777 == 0o600
      end

      def initialize(folder, name, max_bytes)
        @folder = folder
        @path = File.join(folder, name)
        @max_bytes = max_bytes
      end

      # Outside the reactor's hooks: a read or a write through them makes Ruby
      # warn about IO::Buffer over the screen, and the lock is not held across a
      # switch of tasks.
      def write(line)
        Fiber.blocking { append(line) }
      end

      private

      def append(line)
        self.class.folder!(@folder)
        locked do |held|
          rotate(line.bytesize) if held
          File.open(@path, File::RDWR | File::APPEND | File::CREAT | FLAGS, 0o600) do |file|
            self.class.own!(file)
            # A full disk or a kill may have left half a line behind.
            line = "\n#{line}" if cut_short?(file)
            rest = line.b
            rest = rest.byteslice(file.syswrite(rest)..).to_s until rest.empty?
          end
        end
      end

      def cut_short?(file)
        return false if file.size.zero?

        file.sysseek(-1, IO::SEEK_END)
        file.sysread(1) != "\n"
      end

      # Yields true with the lock held. A process stopped while it holds the
      # lock must not stop this one, so after a while the line is appended
      # without it and only the rotation waits for another time.
      def locked
        File.open("#{@path.delete_suffix(".jsonl")}.lock", File::RDWR | File::CREAT | FLAGS, 0o600) do |file|
          self.class.own!(file)
          yield take(file)
        end
      end

      def take(file)
        TRIES.times do
          return true if file.flock(File::LOCK_EX | File::LOCK_NB)

          sleep PAUSE_SECONDS
        end
        false
      rescue Errno::ENOTSUP, Errno::EOPNOTSUPP, Errno::ENOSYS, Errno::ENOLCK
        false
      end

      def rotate(adding)
        found = File.lstat(@path)
        File.rename(@path, "#{@path}.1") if found.file? && found.size.positive? && found.size + adding > @max_bytes
      rescue Errno::ENOENT
        # Nothing there yet.
      end
    end
  end
end
