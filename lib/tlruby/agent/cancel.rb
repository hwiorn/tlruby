# frozen_string_literal: true

module TLRuby
  module Agent
    # A request to stop a run, from outside it. The loop and the tools poll
    # #aborted?, and whoever waits for something it should end, such as a model
    # request or a question, listens with #on_abort.
    class Cancel
      def initialize
        @aborted = false
        @listeners = [] #: Array[^() -> void]
      end

      def aborted? = @aborted

      def abort!
        return if @aborted

        @aborted = true
        @listeners.shift&.call until @listeners.empty?
      end

      # Calls the block on #abort!, or now if that happened. Returns what stops
      # waiting for it.
      def on_abort(&block)
        listener = -> { block.call }
        @aborted ? listener.call : @listeners << listener
        -> { @listeners.delete(listener) }
      end
    end
  end
end
