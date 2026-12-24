# frozen_string_literal: true

# Follows Pi's local shell operations (packages/coding-agent/src/core/tools/
# bash.ts, utils/child-process.ts and utils/shell.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module Tools
    # A command in its own process group, with standard output and standard
    # error in one pipe, so that it can be ended with everything it started.
    class ProcessGroup
      READ_BYTES = 64 * 1024
      # How long a command that has exited may stay quiet before a child that
      # still holds the pipe is left behind.
      IDLE_SECONDS = 0.1
      # How long a group may take to end after TERM before it is killed.
      KILL_AFTER_SECONDS = 1.0

      # @dynamic status, exit_after
      attr_reader :status, :exit_after

      def initialize(argv, cwd:)
        reader, writer = IO.pipe
        begin
          @pid = spawn(*argv, chdir: cwd, pgroup: true, in: File::NULL, out: writer, err: writer)
        rescue StandardError
          reader.close
          raise
        ensure
          writer.close
        end
        @reader = reader
        @buffer = "".b
        @started = @heard = now
        @ended = @eof = false
      end

      # Reads until the command ends, +timeout+ seconds pass or +stopped+
      # answers true, and says which. Yields what was read, in a buffer that the
      # next read overwrites, and nil each time nothing was.
      def follow(timeout, stopped)
        deadline = timeout && (@started + timeout)
        until finished?
          return :aborted if stopped.call
          return :timed_out if deadline && now >= deadline

          yield read(@eof ? 0.005 : 0.05)
          reap
        end
        @ended = true
        :exited
      end

      # Ends the whole group: TERM, then KILL for what ignores it. Yields what
      # is still read, so a command cannot block on a full pipe meanwhile.
      def terminate
        signal(:TERM)
        deadline = now + KILL_AFTER_SECONDS
        yield read(0.01) while alive? && now < deadline
        kill
        deadline = now + IDLE_SECONDS
        yield read(0.01) until @eof || now >= deadline
        @ended = true
      end

      # Kills the group unless it ended, so no caller leaves it running.
      def close
        kill unless @ended
        @reader.close
      end

      private

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def finished?
        status = @status
        return false unless status

        exited = @started + @exit_after.to_f
        @eof || now - (@heard > exited ? @heard : exited) >= IDLE_SECONDS
      end

      def read(wait)
        if @eof
          sleep(wait)
          return
        end
        return unless @reader.wait_readable(wait)

        read = @reader.read_nonblock(READ_BYTES, @buffer, exception: false) #: String | Symbol | nil
        case read
        when String
          @heard = now
          @buffer
        when nil
          @eof = true
          nil
        end
      end

      def reap
        return if @status

        _, @status = Process.wait2(@pid, Process::WNOHANG)
        @exit_after = now - @started if @status
      end

      def alive?
        reap
        Process.kill(0, -@pid)
        true
      rescue Errno::ESRCH
        false
      end

      def kill
        signal(:KILL)
        @status ||= Process.wait2(@pid)&.last
      end

      def signal(name)
        Process.kill(name, -@pid)
      rescue Errno::ESRCH, Errno::EPERM
        # Nothing is left in the group that may be signalled.
      end
    end
  end
end
