# frozen_string_literal: true

# Follows Pi's local shell operations (packages/coding-agent/src/core/tools/
# bash.ts, utils/child-process.ts and utils/shell.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module Tools
    # A command in a session of its own, with standard output and standard
    # error in one pipe. It can be ended with everything it started, and it has
    # no terminal to write to or read from.
    class ProcessGroup
      READ_BYTES = 64 * 1024
      # How long a command that has exited may stay quiet before a child that
      # still holds the pipe is left behind.
      IDLE_SECONDS = 0.1
      # How long a group may take to end after TERM before it is killed.
      KILL_AFTER_SECONDS = 1.0
      # How long a wait for output lasts before a cancel is looked for.
      POLL_SECONDS = 0.01
      # How long a cancel gives the command itself to end before it goes on.
      SETTLE_SECONDS = 0.02
      # The most that is still taken of what waits when a cancel comes. A command
      # that keeps writing fills the pipe again as fast as it is read.
      DRAIN_BYTES = 256 * 1024

      # @dynamic status, exit_after
      attr_reader :status, :exit_after

      # +env+, when given, is the whole environment of the command.
      def initialize(argv, cwd:, env: nil)
        reader, writer = IO.pipe
        begin
          @pid = start(argv, cwd, writer, env)
          # Reaps the command the moment it ends, whoever is looking.
          @waiter = Process.detach(@pid)
        rescue StandardError
          reader.close
          raise
        ensure
          writer.close
        end
        @reader = reader
        @buffer = "".b
        @started = @heard = now
        @ended = @eof = @asked = false
      end

      # Reads until the command ends, +timeout+ seconds pass or +stopped+
      # answers true, and says which. Yields what was read, in a buffer that the
      # next read overwrites, and nil each time nothing was.
      def follow(timeout, stopped)
        deadline = timeout && (@started + timeout)
        until finished?
          if stopped.call
            drain { |chunk| yield chunk }
            return :aborted
          end
          return :timed_out if deadline && now >= deadline

          yield read(@eof ? 0.005 : POLL_SECONDS)
          reap
        end
        @ended = true
        :exited
      end

      # Sends TERM and waits a moment for the command itself, so that one which
      # ends at once is reaped before the caller goes on. +terminate+ does the
      # rest.
      def stop
        signal(:TERM)
        @asked = true
        @waiter.join(SETTLE_SECONDS)
      end

      # Ends the whole group: TERM, then KILL for what ignores it, sooner when
      # +hurry+ answers true. Yields what is still read, so a command cannot
      # block on a full pipe meanwhile.
      def terminate(hurry = -> { false })
        signal(:TERM) unless @asked
        deadline = now + KILL_AFTER_SECONDS
        yield read(0.01) while alive? && now < deadline && !hurry.call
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

      # Yields what is already in the pipe, without waiting for more.
      def drain
        taken = 0
        while taken < DRAIN_BYTES && !@eof && (chunk = read(0.0))
          taken += chunk.bytesize
          yield chunk
        end
      end

      # Ruby's spawn can open no session, so this forks, and the child only calls
      # setsid and exec. Returns once the command runs: the child then leads its
      # group, so that no signal sent to it can be missed.
      def start(argv, cwd, writer, env)
        started, failed = IO.pipe
        begin
          pid = fork do
            Process.setsid
            exec(env || ENV.to_h, *argv, chdir: cwd, in: File::NULL, out: writer, err: writer, close_others: true,
                                         unsetenv_others: true)
          rescue SystemCallError => error
            failed.write(error.errno.to_s)
          ensure
            # Reached only when exec failed; the parent's exit handlers are not the
            # child's.
            exit!(127)
          end
          failed.close
          errno = started.read.to_s
          return pid if errno.empty?

          Process.wait(pid)
          raise SystemCallError.new(argv.first, Integer(errno))
        ensure
          failed.close
          started.close
        end
      end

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
        return if @status || @waiter.alive?

        @status = @waiter.value
        @exit_after = now - @started
      end

      def alive?
        reap
        Process.kill(0, -@pid)
        true
      # macOS answers EPERM for a group of which only zombies are left, as a
      # command that was just ended is until it is reaped.
      rescue Errno::ESRCH, Errno::EPERM
        false
      end

      def kill
        signal(:KILL)
        @status ||= @waiter.value
      end

      def signal(name)
        Process.kill(name, -@pid)
      rescue Errno::ESRCH, Errno::EPERM
        # Nothing is left in the group that may be signalled.
      end
    end

    # Commands that were cancelled. Each is ended in the background, so that
    # nobody waits for it, and what is left of them is killed when their tool is
    # unloaded.
    class Leftovers
      def initialize
        @lock = Thread::Mutex.new
        @ending = {} #: Hash[ProcessGroup, Thread]
        @hurried = false
      end

      # Ends +group+ and closes it. What it still writes is read and dropped.
      def take(group)
        group.stop
        @lock.synchronize do
          @ending[group] = Thread.new do
            group.terminate(-> { @hurried }) { nil }
          ensure
            group.close
            @lock.synchronize { @ending.delete(group) }
          end
        end
      end

      # Kills at once what has not ended yet, and returns when nothing is left.
      def close
        @hurried = true
        @lock.synchronize { @ending.values }.each(&:join)
      end
    end
  end
end
