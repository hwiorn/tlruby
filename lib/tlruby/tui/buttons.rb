# frozen_string_literal: true

require_relative "selection"

module TLRuby
  module TUI
    # The buttons that belong to blocks of the conversation. They are drawn flush
    # right on a row of the block that is on the screen, and never over text.
    class Buttons
      # A kind of button: what it is called in the program and on the screen, and
      # the kinds of block it is on.
      Definition = Data.define(:action, :label, :done, :on)
      Press = Data.define(:block, :action)
      Placement = Data.define(:press, :row, :column, :width, :text, :state)
      Said = Data.define(:text, :state, :over)

      HOLD_SECONDS = 1.5
      GAP = 1
      KINDS = %i[user assistant tool].freeze

      def initialize(scrollback, width:)
        @scrollback = scrollback
        @width = width
        @definitions = {} #: Hash[Symbol, Definition]
        @blocks = {} #: Hash[Integer, [Symbol, ^() -> String?]]
        @said = {} #: Hash[Press, Said]
        @snippets = {} #: Hash[Press, String]
        @placed = [] #: Array[Placement]
        @held = nil
        @hovered = nil #: Press?
        define(:copy, label: "copy", done: "copied")
      end

      # Adds a button, or changes what one says. +done+ is what it says for a
      # while after it did its work.
      def define(action, label:, done: label, on: KINDS)
        @definitions[action] = Definition.new(action: action, label: label, done: done, on: on)
      end

      # Gives +block+ the buttons of its +kind+. The block returns the text its
      # buttons work on, as it was written.
      def attach(block, kind, &source)
        @blocks[block] = [kind, source]
      end

      # Shifts block numbers after +by+ blocks are inserted at the front.
      def shift(by)
        return if by.zero? || @blocks.empty?

        @blocks = @blocks.transform_keys { |block| block.positive? ? block + by : block }
        @said = @said.transform_keys do |press|
          press.block.positive? ? Press.new(block: press.block + by, action: press.action) : press
        end
        @snippets = @snippets.transform_keys do |press|
          press.block.positive? ? Press.new(block: press.block + by, action: press.action) : press
        end
        hovered = @hovered
        @hovered = Press.new(block: hovered.block + by, action: hovered.action) if hovered && hovered.block.positive?
      end

      # Forgets the blocks of a conversation that is gone.
      def clear
        @blocks.clear
        @said.clear
        @snippets.clear
        @placed = []
        @held = nil
        @hovered = nil
      end

      def source(block)
        _, source = @blocks[block]
        text = source&.call
        TUI.plain(text) if text
      end

      def snippet(press) = @snippets[press]

      # Where the buttons of the drawn rows go, +columns+ wide: once for each
      # block on the screen, plus a direct copy button on each code block and
      # table inside a finished block. A block still being written has none.
      def placements(rows, columns)
        @snippets.clear
        @placed = rows.each_index.group_by { |index| rows.fetch(index).block }.flat_map do |block, indices|
          kind, = @blocks[block]
          next [] unless kind && !@scrollback.open?(block)

          buttons = buttons(block, kind)
          row, room = spot(rows, block, indices, buttons, columns)
          empty = [] #: Array[Placement]
          base = row && room ? line_up(buttons, row, room, columns) : empty
          taken = base.map(&:row)
          base + sub_block_buttons(rows, block, indices, columns, taken)
        end
      end

      def at(column, row)
        found = @placed.find { |spot| spot.row == row && column >= spot.column && column < spot.column + spot.width }
        found&.press
      end

      # Whether the pointer went down on a button.
      def press(column, row)
        @held = at(column, row)
        !@held.nil?
      end

      def held? = !@held.nil?

      # The button pressed: the one the pointer went down and came up on.
      def release(column, row)
        held = @held
        @held = nil
        held if held && at(column, row) == held
      end

      # Says on the button how its work went, with +reason+ when it failed.
      def done(press, now, reason: nil)
        @said[press] = Said.new(text: reason, state: reason ? :failed : :done, over: now + HOLD_SECONDS)
      end

      def due = @said.values.map(&:over).min

      # Whether a button went back to its label.
      def expire(now)
        before = @said.size
        @said.delete_if { |_, said| said.over <= now }
        @said.size < before
      end

      # Tracks which button is under the pointer. Returns whether hover changed.
      def hover(column, row)
        press = at(column, row)
        return false if press == @hovered

        @hovered = press
        true
      end

      # Clears the hovered button. Returns whether hover changed.
      def clear_hover
        return false if @hovered.nil?

        @hovered = nil
        true
      end

      private

      # What each button of a block says, and the width kept for it: wide enough
      # for its two labels, so it does not move from one row to another.
      def buttons(block, kind)
        @definitions.values.filter_map do |definition|
          next unless definition.on.include?(kind)

          press = Press.new(block: block, action: definition.action)
          said = @said[press]
          text = said ? said.text || definition.done : definition.label
          slot = [definition.label, definition.done, text].map { |label| display(label) }.max.to_i
          state = if said
                    said.state
                  elsif @hovered == press
                    :hover
                  else
                    :idle
                  end
          [press, text, slot, state]
        end
      end

      # The buttons side by side up to the last column, those that do not fit in
      # +room+ left out from the end.
      def line_up(buttons, row, room, columns)
        total = -GAP
        fitting = buttons.take_while { |_, _, slot, _| (total += slot + GAP) <= room }
        column = columns - fitting.sum { |_, _, slot, _| slot + GAP } + GAP
        fitting.map do |press, text, slot, state|
          width = display(text)
          placement = Placement.new(press: press, row: row, column: column + slot - width,
                                    width: width, text: text, state: state)
          column += slot + GAP
          placement
        end
      end

      # The row the buttons of +block+ go on, of those at +indices+, and the
      # columns free on it. The first row of its text on the screen comes first;
      # where that starts the message, the blank row above is next; then the rows
      # under it, so the button stays in reach when the start has scrolled off.
      # The first with room for all wins, else the first with room for one.
      def spot(rows, block, indices, buttons, columns)
        head = @scrollback.head(block) or return
        text = indices.select { |index| rows.fetch(index).offset >= head }
        first = text.first
        narrowest = buttons.first
        return unless first && narrowest

        start = rows.fetch(first)
        above = separator(rows, first) if start.offset == head && start.shown.row.zero?
        wanted = buttons.sum { |_, _, slot, _| slot + GAP } - GAP
        fallback = nil #: [Integer, Integer]?
        (above ? [first, above, *text.drop(1)] : text).each do |index|
          room = free(rows.fetch(index), columns)
          found = [index, room] #: [Integer, Integer]
          return found if room >= wanted

          fallback ||= found if room >= narrowest[2]
        end
        fallback
      end

      def free(place, columns)
        used = display(place.shown.runs.map(&:first).join.rstrip)
        used.zero? ? columns : columns - used - GAP
      end

      def display(text) = text.each_grapheme_cluster.sum { |cluster| @width.call(cluster) }

      # Direct copy buttons on fenced code blocks and tables inside a block.
      def sub_block_buttons(rows, block, indices, columns, taken)
        definition = @definitions[:copy] or return []
        placed = [] #: Array[Placement]
        pos = 0
        while pos < indices.length
          index = indices.fetch(pos)
          line = plain_row(rows.fetch(index)).lstrip
          if line.start_with?("╭─ ")
            stop = pos + 1
            body = [] #: Array[String]
            while stop < indices.length
              cur = plain_row(rows.fetch(indices.fetch(stop))).lstrip
              break if cur.start_with?("╰─")

              body << cur.delete_prefix("│ ").delete_prefix("│")
              stop += 1
            end
            place_snippet(placed, rows, index, block, :"copy_code_#{rows.fetch(index).offset}", body.join("\n"), definition, columns, taken, overlay_border: true)
            pos = stop + 1
          elsif line.start_with?("┌─") || (line.start_with?("│") && table_next?(rows, indices, pos))
            stop = line.start_with?("┌─") ? pos + 1 : pos
            body = [] #: Array[String]
            while stop < indices.length
              cur = plain_row(rows.fetch(indices.fetch(stop))).lstrip
              break if cur.start_with?("└─")
              break unless cur.start_with?("│") || cur.start_with?("├─")

              body << cur.rstrip unless cur.start_with?("├─")
              stop += 1
            end
            place_snippet(placed, rows, index, block, :"copy_table_#{rows.fetch(index).offset}", body.join("\n"), definition, columns, taken, overlay_border: line.start_with?("┌─")) unless body.empty?
            pos = stop + 1
          else
            pos += 1
          end
        end
        placed
      end

      def table_next?(rows, indices, pos)
        nxt = indices[pos + 1] or return false
        cur = plain_row(rows.fetch(nxt)).lstrip
        cur.start_with?("├─") || cur.start_with?("│")
      end

      def place_snippet(placed, rows, index, block, action, content, definition, columns, taken, overlay_border: false)
        return if content.empty? || taken.include?(index)

        place = rows.fetch(index)
        room = if overlay_border
                 header = plain_row(place).sub(/[ ─…┬┐]+\z/, "")
                 columns - display(header) - GAP
               else
                 free(place, columns)
               end
        press = Press.new(block: block, action: action)
        said = @said[press]
        text = said ? said.text || definition.done : definition.label
        slot = [definition.label, definition.done, text].map { |label| display(label) }.max.to_i
        return if room < slot

        @snippets[press] = content
        width = display(text)
        state = if said
                  said.state
                elsif @hovered == press
                  :hover
                else
                  :idle
                end
        placed << Placement.new(press: press, row: index, column: columns - slot + (slot - width),
                                width: width, text: text, state: state)
        taken << index
      end

      def plain_row(place) = place.shown.runs.map(&:first).join

      # The row of the blank line above, when it is on the screen.
      def separator(rows, index)
        above = rows.fetch(index - 1, nil) if index.positive?
        index - 1 if above && above.block == rows.fetch(index).block && above.offset.zero?
      end
    end
  end
end
