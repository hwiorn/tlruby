# frozen_string_literal: true

# Adapted from acp-sdk 0.16.0 (https://github.com/bottrall/acp-sdk, commit
# 903214b), lib/acp/transport/stdio.rb, under the MIT License, Copyright (c)
# 2026 Jake Bottrall; see NOTICE. The bounds on lines and on waiting output
# and the threads that keep a slow peer away from the event loop are tlruby's.

module TLRuby
  module ACP
    # One message a line over two pipes. A thread reads and another writes, so
    # an event loop that uses this never blocks on the peer.
    class Stdio
      # The longest line taken.
      LINE_BYTES = 8 * 1024 * 1024
      # How much output may wait for the peer before its senders wait too.
      PENDING_BYTES = 8 * 1024 * 1024

      # Bytes not yet written.
      # @dynamic waiting_bytes
      attr_reader :waiting_bytes

      def initialize(input, output, line_bytes: LINE_BYTES, pending_bytes: PENDING_BYTES)
        @input = input.binmode
        @output = output.binmode
        @output.sync = true
        @line_bytes = line_bytes
        @pending_bytes = pending_bytes
        @lines = Thread::SizedQueue.new(4)
        @waiting = [] #: Array[[String?, String]]
        @waiting_bytes = 0
        @lock = Thread::Mutex.new
        @work = Thread::ConditionVariable.new
        @space = Thread::ConditionVariable.new
        @closed = false
        @writer = Thread.new { write_waiting }
      end

      # Yields each line of the input, or :too_long for one over the bound.
      # Returns when the input ends or after #interrupt.
      def each_line
        reader = Thread.new { read_lines }
        begin
          while (line = @lines.pop)
            yield line
          end
        ensure
          reader.kill.join
        end
      end

      # Ends #each_line, from any thread. What was read and not taken is dropped.
      def interrupt
        @lines.clear
        @lines.close
      end

      # Queues +line+, waiting while too much waits already. A line with a +key+
      # takes the place of a waiting one with the same key, which it outdates.
      # Nothing is queued once the peer stopped reading.
      def write(line, key: nil)
        @lock.synchronize do
          drop(key) if key
          @space.wait(@lock) while !@closed && @waiting_bytes.positive? &&
                                   @waiting_bytes + line.bytesize > @pending_bytes
          next if @closed

          @waiting << [key, line]
          @waiting_bytes += line.bytesize
          @work.signal
        end
      end

      # Gives what waits +seconds+ to be written, then stops writing.
      def close(seconds)
        @lock.synchronize do
          @closed = true
          @work.signal
          @space.broadcast
        end
        @writer.kill.join unless @writer.join(seconds)
      end

      private

      def drop(key)
        @waiting.reject! do |waiting_key, line|
          next false unless waiting_key == key

          @waiting_bytes -= line.bytesize
          true
        end
      end

      def read_lines
        while (line = @input.gets("\n", @line_bytes + 1))
          if line.bytesize > @line_bytes && !line.end_with?("\n")
            skip_line
            @lines << :too_long
          else
            @lines << line
          end
        end
        @lines.close
      rescue IOError, SystemCallError, ClosedQueueError
        # The input broke, or nobody takes lines any more. Either ends it.
        @lines.close
      end

      def skip_line
        while (part = @input.gets("\n", 65_536))
          break if part.end_with?("\n")
        end
      end

      def write_waiting
        while (line = next_line)
          @output.write(line)
          @lock.synchronize do
            @waiting_bytes -= line.bytesize
            @space.broadcast
          end
        end
      rescue IOError, SystemCallError
        # The peer stopped reading, so there is nobody left to serve.
        abandon
      end

      def next_line
        @lock.synchronize do
          @work.wait(@lock) while @waiting.empty? && !@closed
          @waiting.shift&.last
        end
      end

      def abandon
        @lock.synchronize do
          @closed = true
          @waiting.clear
          @waiting_bytes = 0
          @space.broadcast
        end
        interrupt
      end
    end
  end
end
