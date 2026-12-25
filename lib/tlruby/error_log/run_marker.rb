# frozen_string_literal: true

require "json"
require "securerandom"
require "time"

module TLRuby
  class ErrorLog
    # Tells the next start about a run that did not close: SIGKILL, SIGABRT, a
    # crash of the interpreter, an exception out of the program. Each process
    # holds a lock on a file of its own for as long as it lives, so a file whose
    # lock is free was left behind, whatever became of its process id. Where the
    # file system has no locks nothing is said, rather than a false alarm.
    class RunMarker
      def initialize(log)
        @log = log
        folder = log.folder
        @folder = folder && File.join(folder, "running")
        @file = nil
        @path = nil
        @crashed = false
      end

      # Marks the process as running for as long as the block runs. The mark
      # stays when an exception that is no signal and no exit leaves the block:
      # Ctrl+C, SIGTERM and SIGHUP are ordinary ends.
      def guard
        start
        begin
          yield
        rescue SignalException, SystemExit
          raise
        rescue Exception # rubocop:disable Lint/RescueException -- noted and raised again
          crashed!
          raise
        ensure
          finish
        end
      end

      # For a caller that rescues the failure itself.
      def crashed!
        @crashed = true
      end

      # Records the runs that ended without closing and returns the line to show,
      # once: their marks are taken away.
      def sweep
        folder = @folder
        return unless folder

        ended = Dir.glob("*.run", base: folder).filter_map { |name| abandoned(File.join(folder, name)) }
        return if ended.empty?

        written = ended.map do |run|
          @log.note("run", "tlruby (pid #{run["pid"]}, started #{run["started"]}) ended without closing, " \
                           "session #{run["session"] || "none"}")
        end.all?
        times = ended.size == 1 ? "last time" : "#{ended.size} times"
        where = written ? "details in #{@log.shown_path}" : "the error log could not be written"
        "tlruby ended unexpectedly #{times} (#{where})"
      rescue SystemCallError, IOError => error
        @log.fail_with(error)
        nil
      end

      private

      # Locked before it gets the name that is looked for, so that no other
      # process can take a mark that is just being made.
      def start
        folder = @folder
        return unless folder

        Sink.folder!(File.dirname(folder))
        Sink.folder!(folder)
        @crashed = false
        name = File.join(folder, "#{Process.pid}-#{SecureRandom.hex(4)}")
        file = File.open("#{name}.tmp", File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600)
        file.flock(File::LOCK_EX | File::LOCK_NB)
        mark = JSON.generate(pid: Process.pid, started: Time.now.iso8601, session: @log.session_id)
        # Not through the reactor's hooks, which make Ruby warn over the screen.
        Fiber.blocking { file.syswrite(mark) }
        File.rename("#{name}.tmp", "#{name}.run")
        @file = file
        @path = "#{name}.run"
      rescue Errno::ENOTSUP, Errno::EOPNOTSUPP, Errno::ENOSYS, Errno::ENOLCK
        # Without locks a live run cannot be told from an ended one: no mark.
        file&.close
        File.unlink("#{name}.tmp") if file
      rescue SystemCallError, IOError => error
        file&.close
        @log.fail_with(error)
      end

      # Closing frees the lock; a mark that stays is then found by a next start.
      def finish
        file = @file
        path = @path
        return unless file && path

        @file = nil
        begin
          File.unlink(path) unless @crashed
        rescue SystemCallError => error
          @log.fail_with(error)
        ensure
          file.close
        end
      end

      def abandoned(path)
        File.open(path, File::RDONLY | Sink::FLAGS) do |file|
          next unless file.stat.file? && file.flock(File::LOCK_EX | File::LOCK_NB) && current?(file, path)

          run = parse(Fiber.blocking { file.read.to_s })
          File.unlink(path)
          run
        end
      rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTSUP, Errno::EOPNOTSUPP, Errno::ENOSYS, Errno::ENOLCK
        nil
      end

      # Another start may have taken the mark between the open and the lock.
      def current?(file, path) = File.lstat(path).ino == file.stat.ino

      def parse(text)
        run = JSON.parse(text)
        run.is_a?(Hash) ? run : {}
      rescue JSON::ParserError
        {}
      end
    end
  end
end
