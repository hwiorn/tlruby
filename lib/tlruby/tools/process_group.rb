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
      # How long a released guard is waited for.
      RELEASE_SECONDS = 0.5
      # Leaves a guard in the group of the command and prints its process id. The
      # guard is nobody's child in the command, so no wait there meets it, and as
      # long as it lives the number of the group cannot become another's. It ends
      # the group when it is told to, or when tlruby is gone and its orders pipe
      # closes. It also passes TERM or KILL on when the command itself is no
      # longer there to hold the number. It signals only its own group, never a
      # number. Nobody writes to
      # descriptor 4: it closes when the guard and its sleep are gone. The
      # command starts only when the guard says so on descriptor 5, which it
      # does for a go that comes before any order to end. Until then the group
      # holds no command to be given time, and is killed at once.
      GUARD = <<~SH.freeze
        trap '' HUP INT QUIT PIPE TERM
        exec 3<&0
        {
          waiting=yes
          while read -r word <&3; do
            case $word in
              go) echo >&5; exec 5>&-; waiting= ;;
              leave) exit 0 ;;
              term) kill -TERM 0 ;;
              kill) kill -KILL 0 ;;
              end) break ;;
            esac
          done
          [ -z "$waiting" ] || kill -KILL 0
          kill -TERM 0
          sleep #{KILL_AFTER_SECONDS.ceil}
          kill -KILL 0
        } >/dev/null 2>&1 &
        echo $!
      SH
      # The groups still in tlruby's hand, for an exit that runs no cleanup, each
      # with a reader of its guard taken at the launch. One delete hands a group
      # over, so no lock is needed: who gets the reader decides what the guard is
      # told, and closes the reader. A group missed here is ended by its guard
      # all the same.
      OWNED = {} #: Hash[ProcessGroup, IO]
      # Closed by the emergency exit, and nothing opens it again. A launch enters
      # OWNED before it looks here, and the exit closes this before it reads
      # OWNED, so a command is either refused or taken.
      SEAL = Thread::Queue.new

      # Lets no further command start and takes every group still owned, for a
      # caller that ends the process next, tells each guard to end its group and waits for the guards to be gone.
      # It waits for no other thread and signals no number.
      def self.end_owned
        SEAL.close
        taken = {} #: Hash[ProcessGroup, IO]
        OWNED.keys.each do |group|
          watch = OWNED.delete(group)
          taken[group] = watch if watch
        end
        taken.each_key(&:order_end)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + KILL_AFTER_SECONDS + RELEASE_SECONDS
        taken.each_value do |watch|
          watch.wait_readable([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0.0].max)
          watch.close
        end
      end

      # @dynamic status, exit_after
      attr_reader :status, :exit_after

      # +env+, when given, is the whole environment of the command.
      def initialize(argv, cwd:, env: nil, hook_io: nil)
        @hook_io = hook_io
        opened = [] #: Array[IO]
        kept = [] #: Array[IO]
        begin
          # The output of the command, the orders to the guard, what the guard
          # holds open while it lives, and what the command and its children do.
          @reader, writer = pipe(opened)
          orders, @orders = pipe(opened)
          @guarded, guarded = pipe(opened)
          @alive, alive = pipe(opened)
          @buffer = "".b
          @ended = @eof = @asked = false
          # The child can run while its launch is being acknowledged.
          @started = now
          start(argv, cwd, env, writer, orders, guarded, alive, opened)
          kept = [@reader, @orders, @guarded, @alive]
        ensure
          (opened - kept).each(&:close)
        end
        @heard = now
      end

      # Reads until the command ends, +timeout+ seconds pass or +stopped+
      # answers true, and says which. Yields what was read, in a buffer that the
      # next read overwrites, and nil each time nothing was.
      def follow(timeout, stopped, owned: -> { false })
        deadline = timeout && (@started + timeout)
        until owned.call ? (ended? && @eof) : finished?
          if stopped.call
            drain { |chunk| yield chunk }
            return :aborted
          end
          return :timed_out if deadline && now >= deadline

          yield read(@eof ? 0.005 : POLL_SECONDS)
          reap
        end
        # A hook cannot leave a writer behind or authorize on a partial verdict.
        if @hook_io
          kill
          @ended = true
          return @eof ? :exited : :timed_out
        end
        # A task owns even a child that closed all descriptors. Once the
        # leader was reaped only its guard can still signal the group.
        order("kill") if owned.call
        release
        @ended = true
        :exited
      end

      # Sends TERM and waits a moment for the command itself, so that one which
      # ends at once is reaped before the caller goes on. +terminate+ does the
      # rest.
      def stop
        signal(:TERM)
        @asked = true
        deadline = now + SETTLE_SECONDS
        reap
        until @status || now >= deadline
          sleep(0.002)
          reap
        end
      end

      # Ends the whole group: TERM, then KILL for what ignores it, sooner when
      # +hurry+ answers true. Yields what is still read, so a command cannot
      # block on a full pipe meanwhile.
      def terminate(hurry = -> { false })
        signal(:TERM) unless @asked
        deadline = now + KILL_AFTER_SECONDS
        yield read(0.01) while !ended? && now < deadline && !hurry.call
        kill
        deadline = now + IDLE_SECONDS
        yield read(0.01) until @eof || now >= deadline
        @ended = true
      end

      # Kills the group unless it ended, so no caller leaves it running.
      def close
        kill unless @ended
        close_pipes
      end

      def order_end = order("end")

      private

      # Yields what is already in the pipe, without waiting for more.
      def drain
        taken = 0
        while taken < DRAIN_BYTES && !@eof && (chunk = read(0.0))
          taken += chunk.bytesize
          yield chunk
        end
      end

      # A pipe which is in +opened+ from the start, so that a launch which fails
      # later can close it.
      def pipe(opened)
        ends = IO.pipe
        opened.concat(ends)
        ends
      end

      # Ruby's spawn can open no session, so this forks. Returns once the command
      # runs: the child then leads its group and the guard is in it.
      def start(argv, cwd, env, writer, orders, guarded, alive, opened)
        started, failed = pipe(opened)
        # Where the guard says its id.
        ids, named = pipe(opened)
        # Where the guard lets the command start.
        allowed, allow = pipe(opened)
        adopted = false
        begin
          # For the emergency exit, which has to know of the command before it
          # can run: an order given now waits in the pipe for the guard.
          OWNED[self] = @guarded.dup
          raise Errno::ECANCELED, argv.first if SEAL.closed?

          # A Linux sandbox is another exec before the requested shell.
          # Its private channel closes on successful shell exec, not when
          # the sandbox helper starts. Neither command output nor status
          # 126 can stand in for the acknowledgement.
          wrapped = defined?(Sandbox) && argv[2] == Sandbox::LAUNCHER && argv.first == RbConfig.ruby
          @pid = fork do
            @launch_pipe = failed if wrapped
            lead(argv, cwd, env, writer, orders, guarded, alive, named, allowed, allow)
          rescue SystemCallError => error
            failed.write(error.errno.to_s)
          ensure
            # Reached only when exec failed; the parent's exit handlers are not
            # the child's.
            exit!(127)
          end
          # These are the child's. They are closed before anything here can block,
          # so that each pipe closes with its last holder over there.
          [writer, orders, guarded, alive, failed, named, allowed, allow].each(&:close)
          # The guard is there once it has said its id. Its pipe keeps this go
          # behind an order to end which was given before.
          id = ids.gets
          order("go") unless SEAL.closed?
          errno = started.read.to_s
          if wrapped
            raise Errno::EIO, "sandbox launch" if errno.empty?

            errno = errno.delete_prefix("ready:")
          end
          raise SystemCallError.new(argv.first, Integer(errno)) unless errno.empty?
          # Ended before the guard could say it.
          raise Errno::ECANCELED, argv.first unless id

          @guard = Integer(id)
          adopted = true
        ensure
          unless adopted
            # @pid stays unassigned when fork never returned: only the reservation is ours.
            instance_variable_defined?(:@pid) ? abandon : OWNED.delete(self)&.close
          end
        end
      end

      # Runs in the forked child, and only returns by raising.
      def lead(argv, cwd, env, writer, orders, guarded, alive, named, allowed, allow)
        Process.setsid
        # The guard must see the pipe close when tlruby is gone.
        @orders.close
        guard = { 4 => guarded, 5 => allow, chdir: "/", in: orders, out: named, err: File::NULL, close_others: true,
                  # untyped: spawn's type knows no descriptor past the third.
                  unsetenv_others: true } #: untyped
        launcher = spawn({ "PATH" => "/bin:/usr/bin" }, "/bin/sh", "-c", GUARD, guard)
        _, launched = Process.wait2(launcher)
        raise Errno::EAGAIN unless launched&.success?

        allow.close
        raise Errno::ECANCELED unless allowed.getc

        options = { alive => alive, chdir: cwd, in: File::NULL, out: writer, err: writer, close_others: true,
                    # untyped: exec's type knows no descriptor past the third.
                    unsetenv_others: true } #: untyped
        if (channel = @launch_pipe)
          options[channel] = channel
          argv = argv.dup.insert(3, "--ack", channel.fileno.to_s)
        end
        streams = @hook_io
        options.merge!(in: streams.first, err: streams.last) if streams
        exec(env || ENV.to_h, *argv, options)
      end

      # The command did not start, or could not be taken over: nothing of it
      # stays. It is given up before it is reaped, while its numbers are still its
      # own, so nobody aims at them afterwards.
      def abandon
        OWNED.delete(self)&.close
        [@pid, -@pid].each do |id|
          Process.kill(:KILL, id)
        rescue Errno::ESRCH, Errno::EPERM
          # Gone already, or no group of its own yet.
        end
        Process.wait(@pid)
      end

      def close_pipes = [@reader, @orders, @guarded, @alive].each(&:close)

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

        _, status = Process.wait2(@pid, Process::WNOHANG)
        return unless status

        @status = status
        @exit_after = now - @started
      end

      # Whether the command has exited and nothing it started still holds the
      # pipe it was given for this.
      def ended?
        reap
        !@status.nil? && @alive.read_nonblock(READ_BYTES, exception: false).nil?
      end

      # The guard holds its pipe open for as long as it lives.
      def guard_gone?(wait = 0.0)
        return false unless @guarded.wait_readable(wait)

        @guarded.read_nonblock(READ_BYTES, exception: false).nil?
      rescue IOError
        true
      end

      def order(word)
        @orders.write_nonblock("#{word}\n", exception: false)
      rescue Errno::EPIPE, IOError
        # The guard is gone, and there is nobody to tell.
      end

      # The number of the group is surely its own only while the command is not
      # reaped. After that the guard is asked, which signals the group it is in.
      def signal(name)
        @status ? order(name.to_s.downcase) : signal_group(name)
      end

      # For a caller which knows that the number of the group is its own.
      def signal_group(name)
        Process.kill(name, -@pid)
      # macOS answers EPERM for a group of which only zombies are left.
      rescue Errno::ESRCH, Errno::EPERM
        # Nothing is left that may be signalled.
      end

      def kill
        signal(:KILL)
        @status ||= Process.wait2(@pid)&.last
        release
      end

      # Lets the group go: the guard leaves, and nothing signals it any more.
      def release
        watch = OWNED.delete(self)
        return unless watch

        watch.close
        order("leave")
        Process.wait(@guard) if guard_gone?(RELEASE_SECONDS)
      rescue Errno::ECHILD, Errno::ESRCH
        # An orphan may already be gone when the scheduler opens its pidfd.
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
