# frozen_string_literal: true

require_relative "entry"

module TLRuby
  module Session
    # Session-scoped advisory file lock used to serialize approval verification
    # and ledger commits against concurrent input enqueue/dequeue acceptance.
    # Always fails closed by raising Session::Error when the lock cannot be
    # acquired, fails security checks (symlink, hardlink, wrong owner, loose
    # permissions, inode swap), times out, or when the expected session id no
    # longer matches.
    module InputLock
      DEFAULT_TIMEOUT = 5.0
      POLL_INTERVAL = 0.01
      OPEN_FLAGS = File::RDWR | File::CREAT | File::NOFOLLOW

      def self.lock_path(session_path)
        raise Error, "Session path is required for input lock" if session_path.nil? || session_path.empty?

        resolved = File.realdirpath(File.expand_path(session_path))
        "#{resolved}.input.lock"
      end

      def self.with_lock(session_path, expected_session_id: nil, current_session_id: nil, timeout: DEFAULT_TIMEOUT)
        verify_session!(expected_session_id, current_session_id)
        path = lock_path(session_path)
        held = held_locks
        if (entry = held[path])
          held_file, depth = entry
          verify_file!(held_file, path)
          verify_session!(expected_session_id, current_session_id)
          held[path] = [held_file, depth + 1]
          begin
            result = yield
            verify_file!(held_file, path)
            return result
          ensure
            remaining = ((held[path]&.last) || 1) - 1
            if remaining <= 0
              held.delete(path)
            else
              held[path] = [held_file, remaining]
            end
          end
        end

        file = acquire(path, timeout)
        held[path] = [file, 1]
        swapped = nil #: Error?
        begin
          verify_file!(file, path)
          verify_session!(expected_session_id, current_session_id)
          result = yield
          verify_file!(file, path)
          result
        rescue Error => error
          swapped = error
          raise
        ensure
          held.delete(path)
          begin
            file.flock(File::LOCK_UN)
          rescue SystemCallError, IOError
            raise unless swapped
          ensure
            begin
              file.close
            rescue SystemCallError, IOError
              raise unless swapped
            end
          end
          raise swapped if swapped
        end
      end

      def self.with_locks(session_paths, timeout: DEFAULT_TIMEOUT, &block)
        ordered = session_paths.compact.reject(&:empty?).map { |p| File.expand_path(p) }.uniq.sort
        return block.call if ordered.empty?

        acquire_ordered(ordered, 0, timeout, block)
      end

      def self.acquire_ordered(ordered, index, timeout, block)
        return block.call if index >= ordered.size

        with_lock(ordered[index], timeout: timeout) do
          acquire_ordered(ordered, index + 1, timeout, block)
        end
      end

      def self.verify_session!(expected_session_id, current_session_id)
        return if expected_session_id.nil?

        actual = current_session_id.is_a?(Proc) ? current_session_id.call : current_session_id
        return if expected_session_id == actual

        raise Error, "Session mismatch under input lock: expected #{expected_session_id}, got #{actual}"
      end

      def self.verify_file!(file, path)
        fstat = file.stat
        lstat = File.lstat(path)
        raise Error, "Input lock path is a symlink: #{path}" if lstat.symlink?
        raise Error, "Input lock inode replaced: #{path}" unless lstat.dev == fstat.dev && lstat.ino == fstat.ino

        check_stat!(fstat, path, "fd")
        check_stat!(lstat, path, "path")
      rescue SystemCallError => error
        raise Error, "Input lock verification failed (#{path}): #{error.message}"
      end

      def self.check_stat!(stat, path, label)
        raise Error, "Input lock #{label} is not a regular file: #{path}" unless stat.file?
        raise Error, "Input lock #{label} owner mismatch: #{path}" unless stat.uid == Process.euid
        raise Error, "Input lock #{label} has unexpected hardlinks (#{stat.nlink}): #{path}" unless stat.nlink == 1
        raise Error, "Input lock #{label} permissions too permissive: #{path}" unless (stat.mode & 0o077).zero?
      end

      def self.acquire(path, timeout)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        file = File.open(path, OPEN_FLAGS, 0o600)
        verify_file!(file, path)
        loop do
          if file.flock(File::LOCK_EX | File::LOCK_NB)
            verify_file!(file, path)
            return file
          end

          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            file.close
            raise Error, "Input lock timeout: #{path}"
          end
          sleep(POLL_INTERVAL)
        end
      rescue Error
        file&.close unless file&.closed?
        raise
      rescue SystemCallError => error
        file&.close unless file&.closed?
        raise Error, "Input lock unavailable (#{path}): #{error.message}"
      end

      def self.held_locks
        locks = Thread.current[:tlruby_input_locks]
        unless locks.is_a?(Hash)
          locks = {} #: Hash[String, [File, Integer]]
          Thread.current[:tlruby_input_locks] = locks
        end
        locks
      end

      private_class_method :acquire_ordered, :verify_session!, :verify_file!, :check_stat!, :acquire, :held_locks
    end
  end
end
