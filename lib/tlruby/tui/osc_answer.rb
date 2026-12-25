# frozen_string_literal: true

require_relative "background_query"

module TLRuby
  module TUI
    # A background answer that arrives as key presses: one that came after its
    # time, or one to a question asked while keys are being read. The terminal
    # library makes its "ESC ]" into Alt+], and the BEL or ST at its end into
    # Ctrl+G or Alt+\. Nothing of an answer is a key press, whatever it holds.
    class OscAnswer
      # Asks while keys are being read. The device attributes go first: the
      # library holds a report of the terminal that it does not know, and every
      # key after it, until an answer of this kind.
      QUESTION = "\e[c\e]11;?\a"
      HEAD = "11;"
      # A colour is shorter than this; what is longer is given up.
      LIMIT = 64
      # The parts of one answer come together.
      SECONDS = 0.5

      # The end of an answer: its ground, :dark, :light or nil for no colour.
      Answered = Data.define(:ground)
      # Keys that turned out to be no answer and are to be taken as pressed.
      Typed = Data.define(:keys)

      def initialize(clock)
        @clock = clock
        @owed = false
        @held = nil #: Array[[untyped, Array[Symbol]]]? # untyped: a key as the gem names it
        @said = +""
        @at = 0.0
        @escaped = false
      end

      # An answer is on its way.
      def owe
        @owed = true
      end

      # nil for a key like any other, :taken for a part of an answer, else an
      # Answered or a Typed.
      def take(name, modifiers)
        return opened(name, modifiers) unless @held

        late = @clock.call - @at > SECONDS
        return given_up(name, modifiers) if late
        return ended if ending?(name, modifiers)

        collect(name, modifiers)
      end

      private

      def opened(name, modifiers)
        return unless @owed && name == "]" && modifiers == [:alt]

        @held = [[name, modifiers]]
        @said = +""
        @escaped = false
        @at = @clock.call
        :taken
      end

      def ending?(name, modifiers)
        return false unless sure?

        return name == "g" if modifiers == [:ctrl]

        name == "\\" && (modifiers == [:alt] || (@escaped && modifiers.empty?))
      end

      def ended
        ground = BackgroundQuery.shade(@said)
        @owed = false
        @held = nil
        Answered.new(ground: ground)
      end

      def collect(name, modifiers)
        @at = @clock.call
        text = name if name.is_a?(String) && (modifiers - [:shift]).empty?
        unless sure?
          return released(name, modifiers) unless text && HEAD.start_with?("#{@said}#{text}")
        end

        @held&.push([name, modifiers])
        @escaped = name == :esc
        @said << text.to_s
        @held = nil if @said.length > LIMIT
        :taken
      end

      # Whether what came is an answer for certain.
      def sure? = @said.start_with?(HEAD)

      # The keys held were no answer: they and this one are pressed.
      def released(name, modifiers)
        keys = [*@held, [name, modifiers]] #: Array[key]
        @held = nil
        Typed.new(keys: keys)
      end

      # Too long since the last part: what was an answer is dropped, and this key
      # is an ordinary one.
      def given_up(name, modifiers)
        return released(name, modifiers) unless sure?

        @held = nil
        opened(name, modifiers)
      end
    end
  end
end
