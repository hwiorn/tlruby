# frozen_string_literal: true

# Word and line selection, the joining of slashes and dots into a word, the
# scrolling at the edges and its pace follow packages/tui/src/tui-alt-screen.ts
# at 9d2e941, MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "scrollback_places"

module TLRuby
  module TUI
    # +text+ without escape sequences and control characters, its line breaks
    # and tabs kept.
    def self.plain(text)
      text.scrub
          .gsub(/\e(?:\[[0-?]*[ -\/]*[@-~]|\][^\a\e]*(?:\a|\e\\)|[@-_])/, "")
          .gsub(/\r\n?/, "\n")
          .gsub(/[^\P{Cc}\n\t]/, "")
    end

    # Text selected with the pointer in the conversation. It is held by block,
    # line and character, so it stays on its text while the view scrolls, the
    # conversation grows and the width changes.
    class Selection
      # The columns of a drawn row that are selected.
      Mark = Data.define(:row, :from, :upto)

      MULTI_CLICK_SECONDS = 0.5
      SCROLL_SECONDS = 0.05
      # Lines that go on where the one before was cut, not where its author ended
      # it.
      CONTINUED = %i[more user_more].freeze
      WORD = %r{(?:[\p{L}\p{M}\p{N}_/\-+\\~.]|(?<=\p{L})['’](?=\p{L}))+}

      def initialize(scrollback, width:)
        @scrollback = scrollback
        @width = width
        @anchor = @focus = @clicked = @way = nil
        @unit = :character
        @dragged = @pressed = false
        @clicks = 0
        @pointer = [0, 0]
        @rows = [] #: Array[Scrollback::Place]
        @height = 0
        @scroll_at = 0.0
      end

      # The button went down on +row+ of the +height+ rows of the conversation,
      # of which +rows+ are drawn. Whether what is marked changed.
      def press(column, row, now, rows, height)
        had = active?
        @rows = rows
        @height = height
        point = point(column, row) or return clear
        word = word(point)
        clicked = @clicked
        @clicks = word && clicked && clicked[0] == word && now - clicked[1] <= MULTI_CLICK_SECONDS ? (@clicks % 3) + 1 : 1
        @clicked = word && [word, now]
        @unit = %i[character word line].fetch(@clicks - 1)
        @anchor = @focus = unit_at(point) || point
        @dragged = false
        @pressed = true
        @pointer = [column, row]
        pin
        had || active?
      end

      # The pointer moved with the button down. Whether what is marked changed.
      def drag(column, row, now)
        return false unless @pressed
        return false if @pointer == [column, row]

        before = chosen
        @dragged = true
        @clicked = nil
        @pointer = [column, row]
        edge(now)
        focus_on(column, row)
        chosen != before
      end

      # The button came up. Returns the text to copy, if any is selected, and
      # lets the view follow the end again when it is still there.
      def release
        return unless @pressed

        @pressed = false
        @way = nil
        last = @rows.last
        @scrollback.bottom if last && !@scrollback.unseen? && !@scrollback.more_below?(last)
        text
      end

      def pressed? = @pressed

      def active? = !@anchor.nil? && (@unit != :character || @dragged)

      # Whether there was a selection to clear.
      def clear
        had = active?
        @anchor = @focus = @way = nil
        @pressed = false
        had
      end

      # When the next line is to be scrolled to, or nil.
      def due = (@scroll_at if @way && @pressed)

      # Scrolls a line towards the edge the pointer is at. Whether it did.
      def tick(now)
        at = due
        return false unless at && now >= at

        before = @rows.first
        last = @rows.last
        if @way == -1
          @scrollback.page_up(1)
        elsif last && @scrollback.more_below?(last)
          @scrollback.page_down(1)
        end
        rows = @scrollback.places(@scrollback.shown)
        first = rows.first
        return stop unless before && first
        return stop if [first.block, first.offset, first.shown.row] == [before.block, before.offset, before.shown.row]

        @scroll_at = now + SCROLL_SECONDS
        scrolled(rows)
        true
      end

      # The rows drawn now, for what the pointer does next.
      def drawn(rows)
        @rows = rows if @pressed
      end

      # The view moved under a pointer that is down.
      def scrolled(rows)
        return unless @pressed

        @rows = rows
        pin
        @dragged = true
        column, row = @pointer
        focus_on(column, row)
      end

      def marks(rows)
        from, upto = chosen
        return [] unless from && upto

        top = [from[0], from[1]]
        bottom = [upto[0], upto[1]]
        rows.filter_map.with_index do |place, row|
          here = [place.block, place.offset]
          next if (here <=> top).to_i.negative? || (here <=> bottom).to_i.positive?

          shown = place.shown
          stop = shown.at + shown.length
          first = (here == top ? from[2] : shown.at).clamp(shown.at, stop)
          last = (here == bottom ? upto[2] : stop).clamp(shown.at, stop)
          Mark.new(row: row, from: column(shown, first), upto: column(shown, last)) if first < last
        end
      end

      # The selected text as it was written: the breaks and margins that wrapping
      # and drawing made are not in it.
      def text
        from, upto = chosen
        return unless from && upto

        # The blocks between may not have been on the screen since they changed.
        @scrollback.renew(from[0], upto[0])
        first = @scrollback.line_of(from[0], from[1])
        last = @scrollback.line_of(upto[0], upto[1])
        return unless first && last

        pieces = (first..last).map do |index|
          line = @scrollback.line(index)
          whole = line.text
          start = index == first ? from[2] : 0
          piece = whole[start...(index == last ? upto[2] : whole.length)].to_s
          index == first || CONTINUED.include?(line.kind) ? piece : "\n#{piece}"
        end
        selected = TUI.plain(pieces.join)
        selected unless selected.empty?
      end

      private

      # From the first of what was pressed on and what is pointed at to the last.
      def range
        anchor = @anchor
        focus = @focus
        return unless anchor && focus

        [(anchor[0] <=> focus[0]).to_i <= 0 ? anchor[0] : focus[0],
         (anchor[1] <=> focus[1]).to_i >= 0 ? anchor[1] : focus[1]]
      end

      def chosen = (range if active?)

      # The character under the pointer. A pointer below the rows is at the end.
      def point(column, row)
        place = @rows.fetch(row.clamp(0, @rows.size - 1), nil) if @rows.size.positive?
        return unless place

        column = 1 << 30 if row >= @rows.size
        shown = place.shown
        before, length = character(shown, row.negative? ? 0 : column)
        length = 0 if before < shown.lead
        at = (before - shown.lead).clamp(0, shown.length)
        upto = (at + length).clamp(0, shown.length)
        [[place.block, place.offset, shown.at + at], [place.block, place.offset, shown.at + upto]]
      end

      # How many characters of the row are left of +column+, and how many the one
      # under it has.
      def character(shown, column)
        before = cells = 0
        shown.runs.map(&:first).join.each_grapheme_cluster do |cluster|
          cells += @width.call(cluster)
          return [before, cluster.length] if column < cells

          before += cluster.length
        end
        [before, 0]
      end

      def unit_at(point)
        case @unit
        when :word then word(point)
        when :line then paragraph(point)
        else point
        end
      end

      # The word the point is on, whole though the rows may break inside it.
      def word(point)
        block, offset, at = point[0]
        return if point[0] == point[1]

        index = @scrollback.line_of(block, offset) or return
        @scrollback.line(index).text.scan(WORD) do
          found = Regexp.last_match or next
          from = found.begin(0).to_i
          upto = found.end(0).to_i
          return [[block, offset, from], [block, offset, upto]] if at >= from && at < upto
        end
        nil
      end

      # The line the point is on, with the pieces it was cut into.
      def paragraph(point)
        block, offset, = point[0]
        head = @scrollback.line_of(block, 0) or return
        lines = @scrollback.lines_of(block)
        first = last = offset.clamp(0, lines - 1)
        first -= 1 while first.positive? && CONTINUED.include?(@scrollback.line(head + first).kind)
        last += 1 while last + 1 < lines && CONTINUED.include?(@scrollback.line(head + last + 1).kind)
        [[block, first, 0], [block, last, @scrollback.line(head + last).text.length]]
      end

      def focus_on(column, row)
        point = point(column, row) or return false
        before = @focus
        @focus = unit_at(point) || point
        before != @focus
      end

      # A pointer on the first row scrolls up, one on the last row or below it
      # down.
      def edge(now)
        row = @pointer[1]
        way = if row <= 0 then -1
              elsif row >= @height - 1 then 1
              end
        @scroll_at = now + SCROLL_SECONDS if way && way != @way
        @way = way
      end

      # A full screen that follows the end is held while the button is down, so
      # new lines do not move what is under the pointer.
      def pin
        first = @rows.first
        @scrollback.pin(first) if first && @rows.size >= @height && @scrollback.following?
      end

      def stop
        @way = nil
        false
      end

      def column(shown, at)
        text = shown.runs.map(&:first).join
        text[0, shown.lead + at - shown.at].to_s.each_grapheme_cluster.sum { |cluster| @width.call(cluster) }
      end
    end
  end
end
