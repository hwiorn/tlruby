# frozen_string_literal: true

require "json"
require "io/wait"
require_relative "errors"

module TLRuby
  module MCP
    # One connection, serialized by its owner. The diagnostic stream is not
    # protocol, and may contain credentials, so it is never collected.
    class Stdio
      LIMIT = 2 * 1024 * 1024

      def initialize(argv, cwd:, env:)
        @lock = Thread::Mutex.new
        @closed = false
        @buffer = String.new(encoding: Encoding::BINARY)
        input, @writer = IO.pipe
        output = nil #: IO?
        begin
          @reader, output = IO.pipe
          program, *args = argv
          @pid = spawn(env, [program.to_s, program.to_s], *args, in: input, out: output, err: File::NULL,
                       unsetenv_others: true, chdir: cwd, pgroup: true, close_others: true)
        rescue SystemCallError, ArgumentError
          @reader&.close
          @writer.close
          raise Failure, "Could not start the command"
        ensure
          input.close
          output&.close
        end
      end

      def exchange(message, timeout:)
        deadline = now + timeout
        write(JSON.generate(message) << "\n", deadline)
        return unless message.key?("id")

        # Ignore unsolicited notifications and stale replies, never forever.
        64.times do
          reply = JSON.parse(line(deadline), allow_duplicate_key: false)
          raise Failure, "Invalid JSON-RPC message" unless reply.is_a?(Hash) && reply["jsonrpc"] == "2.0"
          return reply if reply["id"] == message["id"] && !reply.key?("method")
        end
        raise Failure, "Too many unrelated MCP messages"
      rescue JSON::JSONError, EncodingError
        raise Failure, "Invalid MCP message"
      end

      # Signal the group while its leader is still ours. Once waited for,
      # the leader's pid is no longer a safe group identifier.
      def close
        @lock.synchronize do
          return if @closed

          @closed = true
          @writer.close
          @reader.wait_readable(0.03)
          signal("TERM")
          sleep 0.01
          signal("KILL")
          Process.waitpid(@pid)
          @reader.close
        end
      end

      private

      def signal(name)
        Process.kill(name, -@pid)
      rescue Errno::ESRCH, Errno::EPERM
        # The process group has already ended.
        nil
      end

      def write(payload, deadline)
        raise Failure, "MCP request too large" if payload.bytesize > LIMIT

        until payload.empty?
          written = @writer.write_nonblock(payload, exception: false)
          if written.is_a?(Integer)
            payload = payload.byteslice(written..).to_s
          else
            raise IOError, "MCP write timed out" unless @writer.wait_writable(remaining(deadline))
          end
        end
      end

      def line(deadline)
        loop do
          last = @buffer.index("\n")
          return @buffer.slice!(0, last + 1).to_s if last && last < LIMIT
          raise Failure, "MCP response too large" if @buffer.bytesize >= LIMIT
          raise IOError, "MCP read timed out" unless @reader.wait_readable(remaining(deadline))

          @buffer << @reader.readpartial(16_384)
        end
      end

      def remaining(deadline)
        seconds = deadline - now
        raise IOError, "MCP deadline expired" unless seconds.positive?

        seconds
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
