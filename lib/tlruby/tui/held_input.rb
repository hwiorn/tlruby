# frozen_string_literal: true

require_relative "transcript"

module TLRuby
  module TUI
    # Holds follow-up user prompts while the agent is streaming, running tools,
    # or retrying. Supports FIFO delivery, immediate steering, recall-to-editor,
    # abort preservation, and O(1) badge formatting.
    class HeldInput
      MAX_BADGE_CHARS = 48

      def initialize
        @queue = [] #: Array[String]
      end

      def empty? = @queue.empty?

      def size = @queue.size

      def items = @queue.dup

      def enqueue(text)
        cleaned = text.to_s
        return false if cleaned.strip.empty?

        @queue << cleaned
        true
      end

      # FIFO delivery on normal turn completion.
      def dequeue = @queue.shift

      # Pops the most recently held prompt for immediate steering interrupt.
      def steer_latest = @queue.pop

      # Pops the most recently held prompt back into the editor for editing.
      def recall_last = @queue.pop

      # Esc clears the held queue without executing commands.
      def clear!
        @queue.clear
      end

      # On aborted turns, preserve held input so the user can review or edit it.
      def on_abort = @queue.dup

      def badge
        return nil if @queue.empty?

        head = TUI.clean(@queue.first.to_s).gsub(/\s+/, " ").strip
        snippet = head.length > MAX_BADGE_CHARS ? "#{head[0, MAX_BADGE_CHARS - 1]}…" : head
        "Held(#{@queue.size}): #{snippet}"
      end
    end
  end
end
