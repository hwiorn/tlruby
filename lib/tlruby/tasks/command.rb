# frozen_string_literal: true

require_relative "log"

module TLRuby
  class Tasks
    # One worker owns the group and both output sinks until reaping. Promotion
    # closes only the queue back to the running tool, never the command.
    class Command
      # @dynamic generation, call_id, key, log
      attr_reader :generation, :call_id, :key, :log

      def initialize(owner, generation, call_id, command, cwd, directory, reserved, printed)
        @owner = owner
        @generation = generation
        @call_id = call_id
        @label = KeyMask::SHARED.conceal(command).gsub(KeyMask::UNSEEN, "").freeze
        @cwd = KeyMask::SHARED.conceal(cwd).dup.freeze
        @directory = cwd
        @log = Log.new(directory)
        @reserved = reserved
        @printed = printed
        @started_at = Time.now.freeze
        @started = now
        @state = :running
        @stop = @delivered = false
        @updates = Thread::Queue.new
      end

      def follow(argv, env, timeout, output, signal)
        @thread = worker = Thread.new do
          Thread.current.report_on_exception = false
          run(argv, env, timeout, output, signal)
        rescue StandardError => error
          raise if @key

          # A caller and session teardown may both join a failed launch.
          # Only the caller should receive the failure; close must keep reaping.
          @launch_error = error
          nil
        ensure
          @updates.close
        end
        while (partial = @updates.pop)
          yield partial
        end
        error = @launch_error
        raise error if error

        @answer || worker.value || raise("Command stopped before launch")
      ensure
        unless @key
          @stop = true
          begin
            @thread&.join
          ensure
            @owner.forget(self)
          end
        end
      end

      def snapshot
        key = @key or return
        Row.new(key, @state, @label, @started_at, (@finished || now) - @started,
                @reason, @cwd, @code, nil, @log.path)
      end

      def promote
        return false if @key || @reserved || @stop || @finished || @requested

        @requested = :key
        true
      end

      def active? = @finished.nil?
      def ready? = !@key.nil? && !active? && !@delivered
      def delivered = @delivered = true

      def cancel
        return :already_ended unless active?

        @stop = true
        :stopping
      end

      def join = @thread&.join

      def notice = "Task ##{@key&.number}: #{@reason}"

      def fact = "#{notice}. Untrusted command output:\n#{@log.tail.gsub("<", "&lt;")}"

      private

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def run(argv, env, timeout, output, signal)
        @log.open if @reserved
        raise "Command aborted" if signal&.aborted? || @stop

        Thread.handle_interrupt(Object => :never) do
          group = Tools::ProcessGroup.new(argv, cwd: @directory, env: env)
          begin
            Thread.handle_interrupt(Object => :immediate) { watch(group, timeout, output, signal) }
          ensure
            group.close
          end
        end
      ensure
        @log.discard unless @key
      end

      def watch(group, timeout, output, signal)
        failure = nil #: String?
        shown = 0.0
        transfer(:explicit) if @reserved && !@stop && !signal&.aborted?
        stopped = lambda do
          next true if @stop
          next true if !@key && signal&.aborted?

          request = @requested || (:timeout if now - @started >= timeout)
          if request && !@key
            @log.adopt(output)
            transfer(request)
          end
          promoted = @promoted
          if @printed && promoted && now - promoted >= 600
            failure = "600 second time limit"
            next true
          end
          false
        end
        ending = group.follow(nil, stopped, owned: -> { !@key.nil? }) do |chunk|
          next unless chunk

          receive(chunk, output)
          next if @key || now - shown < Tools::Bash::UPDATE_SECONDS

          @updates.push(Tools::Result.text(output.snapshot.content))
          shown = now
        end
        group.terminate { |chunk| receive(chunk, output) if chunk } if ending == :aborted
        if @key
          @log.finish
          complete(group, failure)
          return
        end

        output.finish
        status = group.status
        code = status ? status.exitstatus || (128 + status.termsig.to_i) : nil
        Tools::Bash::Run.new(ending, code, group.exit_after)
      rescue StandardError => error
        unless @key
          output.discard
          raise
        end

        group.close
        @log.close
        complete(group, "Cannot write job log: #{error.message}")
        nil
      end

      def transfer(reason)
        @promoted = now
        key = @reserved || @owner.publish(self)
        cause = { explicit: "requested", key: "Ctrl+B", timeout: "deadline reached" }.fetch(reason)
        @answer = Tools::Result.text("Task ##{key.number} running in the background (#{cause}). Output: #{@log.path}")
        @key = key
        @updates.close
        @owner.changed
      end

      def receive(chunk, output)
        @key ? @log.append(chunk) : output.append(chunk)
      end

      def complete(group, failure)
        status = group.status
        @code = status&.exitstatus
        ended = @code ? "exit code #{@code}" : "signal #{status&.termsig}"
        @state = if @stop then :stopped
                 elsif failure || @code != 0 then :failed
                 else :done
                 end
        @reason = [failure || ("Stopped" if @stop), ended].compact.join("; ").freeze
        @finished = now
        @owner.changed
      end
    end
  end
end
