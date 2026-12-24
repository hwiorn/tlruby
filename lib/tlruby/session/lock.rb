# frozen_string_literal: true

require "fileutils"
require_relative "entry"

module TLRuby
  module Session
    # One process's use of one session file, for as long as it runs: flock on
    # "<session>.lock", which holds the owner's PID. The kernel releases it when
    # the process ends, however it ends. Ruby opens files close-on-exec, so the
    # commands tools start do not inherit it.
    #
    # The original Pi takes no lock and appends to whatever file it has open.
    # With Pi on the same session the lines of both stay in the file; each
    # program goes on from its own last entry, which makes a branch, and whoever
    # opens the file next follows the branch of its last line.
    class Lock
      # How long a new owner gets to put its PID in the file.
      PATIENCE = 0.5

      def self.acquire(session, warnings:)
        path = "#{session}.lock"
        loop do
          lock = attempt(File.open(path, File::RDWR | File::CREAT, 0o600), path, session, warnings)
          return lock if lock
        end
      end

      # Returns nil when the last owner removed the file under us.
      def self.attempt(file, path, session, warnings)
        unless file.flock(File::LOCK_EX | File::LOCK_NB)
          file.close
          raise Error, in_use(session, path)
        end
        unless current?(file, path)
          file.close
          return
        end

        file.truncate(0)
        file.syswrite(Process.pid.to_s)
        new(file, path)
      # What flock raises on a file system that has no locks.
      rescue Errno::ENOTSUP, Errno::EOPNOTSUPP, Errno::ENOSYS, Errno::ENOLCK => error
        file.close
        FileUtils.rm_f(path)
        warnings.puts "warning: this file system does not support locking (#{error.message}), so a second " \
                      "tlruby process could write #{session} at the same time"
        new(nil, path)
      end

      def self.current?(file, path)
        File.stat(path).ino == file.stat.ino
      rescue Errno::ENOENT
        false
      end

      def self.in_use(session, path)
        pid = holder(path)
        owner = pid ? "another tlruby process (PID #{pid})" : "another process"
        "the session is in use by #{owner}: #{session}"
      end

      # A PID of a process that has ended is what the owner before left, so the
      # new owner is waited for.
      def self.holder(path)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PATIENCE
        while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          pid = File.exist?(path) ? File.read(path).to_i : 0
          return pid if pid.positive? && running?(pid)

          sleep 0.01
        end
        nil
      end

      def self.running?(pid)
        Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      private_class_method :attempt, :current?, :in_use, :holder, :running?

      def initialize(file, path)
        @file = file
        @path = path
      end

      # The file is removed while still locked, so that whoever opened it before
      # that sees it is gone and takes the new one.
      def release
        file = @file
        return unless file

        @file = nil
        FileUtils.rm_f(@path)
        file.close
      end
    end
  end
end
