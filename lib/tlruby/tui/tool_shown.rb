# frozen_string_literal: true

require_relative "../hooks"

module TLRuby
  module TUI
    # The tool call a row of the screen stands under, as plugins are told of
    # it: its name, its arguments frozen all the way down, its state
    # (:running, :done or :failed) and whether it failed. The program makes one
    # for each state of a call and keeps it: what plugins drew for it is kept
    # by that object, so that long arguments are not hashed at every frame.
    ToolShown = Data.define(:name, :arguments, :state, :failed)

    # Equal only to itself, and frozen as it is made.
    class ToolShown
      # @dynamic name, arguments, state, failed, eql?
      def initialize(name:, arguments:, state:, failed:)
        name = Hooks.frozen(name)
        arguments = Hooks.frozen(arguments)
        super
      end

      def ==(other) = equal?(other)
      alias eql? ==
      def hash = __id__.hash
    end
  end
end
