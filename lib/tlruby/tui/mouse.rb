# frozen_string_literal: true

require_relative "buttons"
require_relative "selection"
require_relative "wheel"

module TLRuby
  module TUI
    # What the pointer does: the one place mouse events go to. An event that
    # changes nothing on the screen comes to nil, so a moving pointer draws
    # nothing.
    class Mouse
      Areas = Data.define(:conversation, :columns, :indicator, :input, :list)

      class Areas
        # @dynamic conversation, columns, indicator, input, list, with
        def initialize(conversation:, columns:, indicator: nil, input: nil, list: nil) = super
      end

      Result = Data.define(:kind, :value)

      class Result
        # @dynamic kind, value
        def initialize(kind:, value: nil) = super
      end

      Frame = Data.define(:marks, :buttons)

      # Alt turns the wheel this many times as far.
      ALT_LINES = 5
      REDRAW = Result.new(kind: :redraw)

      # @dynamic selection, buttons
      attr_reader :selection, :buttons

      def initialize(scrollback, width:, wheel: Wheel.new, enabled: true)
        @scrollback = scrollback
        @wheel = wheel
        @enabled = enabled
        @selection = Selection.new(scrollback, width: width)
        @buttons = Buttons.new(scrollback, width: width)
        @rows = [] #: Array[Scrollback::Place]
        @areas = nil
        @lines = 0
        @on_indicator = false
        @click_at = nil #: [Integer, Integer]?
        @click_block = nil #: Integer?
        @click_line = nil #: Integer?
      end

      def enabled? = @enabled

      # Forgets what belongs to a conversation that is gone.
      def clear
        @selection.clear
        @buttons.clear
        @rows = []
        @lines = 0
        @on_indicator = false
        @click_at = nil
        @click_block = nil
        @click_line = nil
      end

      # What to draw over the +shown+ rows. They are remembered: the pointer is
      # over what was drawn, not over what has arrived since.
      def draw(shown, areas)
        @areas = areas
        @rows = @scrollback.places(shown)
        return Frame.new(marks: [], buttons: []) unless @enabled

        @selection.drawn(@rows)
        Frame.new(marks: @selection.marks(@rows), buttons: @buttons.placements(@rows, areas.columns))
      end

      # The way back to the newest line was drawn on +row+, over +columns+.
      def indicate(row, columns)
        @areas = @areas&.with(indicator: [row, columns])
      end

      def handle(event, now)
        areas = @areas
        return unless @enabled && areas && event[:type] == :mouse
        # Shift is how a terminal is asked for its own selection.
        return if event.fetch(:modifiers).include?(:shift)

        action = event.fetch(:action)
        return (REDRAW if @buttons.hover(event.fetch(:column), event.fetch(:row))) if action == :moved
        return turn(-1, event, now, areas) if action == :scroll_up
        return turn(1, event, now, areas) if action == :scroll_down
        unless event[:button] == :left ||
               (%i[drag up].include?(action) && (@selection.pressed? || @buttons.held?)) ||
               (action == :up && (@on_indicator || @click_block))
          return
        end

        column = event.fetch(:column)
        row = event.fetch(:row)
        case action
        when :down then down(column, row, now, areas)
        when :drag then (REDRAW if @selection.drag(column, row, now))
        when :up then up(column, row, areas)
        end
      end

      # Whether anything changed.
      def clear_hover = @buttons.clear_hover

      # Plain text of the drawn screen row at +row+, or nil when out of bounds.
      def row_text(row)
        place = @rows[row]
        place&.shown&.runs&.map(&:first)&.join
      end

      # Does what has come due, before a frame: the wheel turns since the last
      # one as one move, a step of scrolling at an edge, a button's label going
      # back. Whether anything changed.
      def settle(now)
        changed = @buttons.expire(now)
        lines = @lines
        @lines = 0
        unless lines.zero?
          lines.negative? ? @scrollback.page_up(-lines) : @scrollback.page_down(lines)
          @selection.scrolled(@scrollback.places(@scrollback.shown)) if @selection.pressed?
          changed = true
        end
        @selection.tick(now) || changed
      end

      # When settle has something to do without an event, or nil.
      def due = [@selection.due, @buttons.due].compact.min

      private

      def turn(way, event, now, areas)
        return Result.new(kind: :list_scroll, value: way) if areas.list&.cover?(event.fetch(:row))
        return unless event.fetch(:row) < areas.conversation

        lines = @wheel.turn(way, now)
        lines *= ALT_LINES if event.fetch(:modifiers).include?(:alt)
        @lines += way * lines
        REDRAW
      end

      def down(column, row, now, areas)
        @click_at = nil
        @click_block = nil
        @click_line = nil
        @on_indicator = indicator?(column, row, areas)
        return if @on_indicator

        list = areas.list
        return Result.new(kind: :list_click, value: row - list.begin) if list&.cover?(row)

        input = areas.input
        return Result.new(kind: :input_click, value: [column, row - input.begin]) if input&.cover?(row)
        return (REDRAW if @selection.clear) if @buttons.press(column, row)
        return unless row < areas.conversation

        place = @rows[row]
        if place
          @click_at = [column, row]
          @click_block = place.block
          @click_line = place.shown.line
        end
        REDRAW if @selection.press(column, row, now, @rows, areas.conversation)
      end

      def up(column, row, areas)
        clicked_at = @click_at
        clicked_block = @click_block
        clicked_line = @click_line
        @click_at = nil
        @click_block = nil
        @click_line = nil
        if @on_indicator
          @on_indicator = false
          return unless indicator?(column, row, areas)

          @scrollback.bottom
          return REDRAW
        end
        if @buttons.held?
          press = @buttons.release(column, row)
          return press && Result.new(kind: :press, value: press)
        end
        text = @selection.release
        return Result.new(kind: :copy, value: text) if text
        if clicked_block && clicked_at == [column, row]
          payload = clicked_line ? [clicked_block, clicked_line] : clicked_block #: ([Integer, Integer] | Integer)
          return Result.new(kind: :toggle, value: payload)
        end

        nil
      end

      def indicator?(column, row, areas)
        line, columns = areas.indicator
        line == row && !columns.nil? && columns.cover?(column)
      end
    end
  end
end
