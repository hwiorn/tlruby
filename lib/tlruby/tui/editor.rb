# frozen_string_literal: true

# The input box's editing, adapted from Pi's editor
# (packages/tui/src/components/editor.ts, word-navigation.ts, kill-ring.ts and
# undo-stack.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See
# NOTICE.

require_relative "history"
require_relative "paste"
require_relative "transcript"

module TLRuby
  module TUI
    # The text being written and the cursor in it. It knows nothing of the
    # screen: it moves by Pi's action names and is told how wide its box is.
    # A place is a line and a character of it, never inside a grapheme.
    class Editor
      ACTIONS = {
        "tui.editor.cursorUp" => :cursor_up, "tui.editor.cursorDown" => :cursor_down,
        "tui.editor.cursorLeft" => :cursor_left, "tui.editor.cursorRight" => :cursor_right,
        "tui.editor.cursorWordLeft" => :cursor_word_left, "tui.editor.cursorWordRight" => :cursor_word_right,
        "tui.editor.cursorLineStart" => :cursor_line_start, "tui.editor.cursorLineEnd" => :cursor_line_end,
        "tui.editor.jumpForward" => :jump_forward, "tui.editor.jumpBackward" => :jump_backward,
        "tui.editor.pageUp" => :page_up, "tui.editor.pageDown" => :page_down,
        "tui.editor.historyPrevious" => :history_previous, "tui.editor.historyNext" => :history_next,
        "tui.editor.deleteCharBackward" => :delete_char_backward,
        "tui.editor.deleteCharForward" => :delete_char_forward,
        "tui.editor.deleteWordBackward" => :delete_word_backward,
        "tui.editor.deleteWordForward" => :delete_word_forward,
        "tui.editor.deleteToLineStart" => :delete_to_line_start,
        "tui.editor.deleteToLineEnd" => :delete_to_line_end,
        "tui.editor.yank" => :yank, "tui.editor.yankPop" => :yank_pop, "tui.editor.undo" => :undo,
        "tui.input.newLine" => :new_line
      }.freeze
      UNDO_LIMIT = 1000
      SPACE = /\A[[:space:]]/
      # Where a line may wrap without a space, U+3000 to U+303F being the
      # punctuation these scripts share.
      CJK = /[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Bopomofo}\u3000-\u303F]/
      # What stands in the text for something pasted: one private-use character
      # each, so that the cursor, deletion, undo, the kill ring and the history
      # take it as one, and nothing typed can be mistaken for it.
      MARKS = /[\u{100000}-\u{10FFFD}]/
      FIRST_MARK = 0x100000

      # Where words start and end in a line. Ruby has no dictionary for words of
      # Han characters, so a run of them is one word.
      module Words
        def self.backward(line, col)
          clusters = line[0, col].to_s.grapheme_clusters
          clusters.pop while clusters.last&.match?(SPACE)
          last = clusters.last
          if last
            run = kind(last)
            clusters.pop
            # Each marker is a word of its own.
            clusters.pop while run != :mark && (before = clusters.last) && kind(before) == run
          end
          clusters.sum(&:length)
        end

        def self.forward(line, col)
          clusters = line[col..].to_s.grapheme_clusters
          at = clusters.index { |cluster| !cluster.match?(SPACE) } || clusters.size
          first = clusters[at]
          if first
            run = kind(first)
            at += 1
            at += 1 while run != :mark && (cluster = clusters[at]) && kind(cluster) == run
          end
          col + clusters.take(at).sum(&:length)
        end

        def self.kind(cluster)
          case cluster
          when SPACE then :space
          when /\A#{MARKS}/o then :mark
          when /\A\p{Han}/ then :han
          when /\A\p{Hiragana}/ then :hiragana
          when /\A\p{Katakana}/ then :katakana
          when /\A[\p{L}\p{M}\p{N}_]/ then :word
          else :other
          end
        end
      end

      # Text from outside as the editor keeps it: one kind of line break, no tab,
      # nothing a terminal obeys and no character that marks a paste.
      def self.normalize(text)
        TUI.safe(CLI.text(text).gsub(/\r\n?/, "\n").gsub("\t", "    ").gsub(MARKS, ""))
      end

      def initialize(text = "", history: History.new)
        @history = history
        @lines = [""]
        @row = @col = 0
        # What each mark stands for. A mark is never given out twice, so undo,
        # the kill ring and the history bring the same content back.
        @held = {} #: Hash[String, held]
        @pictures = [] #: Array[Paste::Picture]
        @files = [] #: Array[Paste::FileRef]
        @undo = [] #: Array[[Array[String], Integer, Integer]]
        @kills = [] #: Array[String]
        # What the last edit was, for what is undone and killed together.
        @last = nil #: Symbol?
        @yanked = nil #: [place, place]?
        @jump = nil #: Symbol?
        # The column vertical moves keep, and where the cursor would be had it
        # not been moved off the middle of a grapheme.
        @preferred = @snapped = nil #: Integer?
        # The place in the history shown, -1 for none, and what was there before.
        @browsing = -1
        @draft = nil #: [Array[String], Integer, Integer]?
        # Pi's sizes before it has drawn.
        @width = 79
        @page = 7
        @scroll_top = nil #: Integer?
        @last_window = 1
        @drag_anchor = nil #: place?
        @drag_head = nil #: place?
        @dragging = false
        @wrap_cache_width = -1 #: Integer
        @wrap_cache = {} #: Hash[String, Array[Range[Integer]]]
        @counted_lines = [] #: Array[String]
        @counted_width = -1 #: Integer
        @row_counts = [] #: Array[Integer]
        @last_window_key = nil #: [String, Integer, Integer, Integer]?
        @last_window_value = nil #: [Array[String], place?]?
        @last_window_slice = nil #: Array[place]?
        splice(Editor.normalize(text))
      end

      def text = @lines.join("\n")

      def empty? = @lines.size == 1 && line.empty?

      def browsing? = @browsing >= 0

      # Returns [current_1_based, total] while browsing history, or nil otherwise.
      def history_position
        total = @history.size
        return nil if @browsing.negative? || total.zero?

        [@browsing.clamp(0, total - 1) + 1, total]
      end

      # Leaves history browsing and restores the draft the user was typing before.
      def cancel_history
        return false unless browsing?

        draft = @draft
        @browsing = -1
        @draft = nil
        @last = nil
        if draft
          restore(draft)
        else
          @lines = [""]
          @row = @col = 0
        end
        true
      end

      def at_bottom? = step(visual, 1).nil?

      def cursor = [@row, @col]

      def jumping? = !@jump.nil?

      def cancel_jump
        @jump = nil
      end

      def after_backslash? = @col.positive? && line[@col - 1] == "\\"

      def perform(action)
        @scroll_top = nil
        name = ACTIONS.fetch(action)
        jump = name == :jump_forward || name == :jump_backward
        waiting = @jump
        @jump = nil
        # Either jump key ends the wait for a character.
        send(name) unless waiting && jump
      end

      # One typed character, which may be what a jump waits for.
      def type(character)
        return jump(character) if @jump
        return if character.match?(MARKS)

        @scroll_top = nil
        leave_history
        save if character.match?(SPACE) || @last != :type
        @last = :type
        splice(character)
      end

      # Pasted text, put in at the cursor as one step.
      def insert_paste(text) = put([text])

      # Pastes +joined+, which is +raw+ without the breaks a screen's width put
      # into it, and keeps the paste as it was copied one undo away.
      def insert_joined(raw, joined)
        insert_paste(raw)
        copied = snapshot
        lines, row, col = @undo.fetch(-1)
        restore([lines.dup, row, col])
        insert_paste(joined)
        @undo[-1] = copied
      end

      # The first line that holds more than space, which says whether the box
      # holds a shell line, without joining the whole text.
      def head = @lines.find { |line| !line.strip.empty? }.to_s

      # Puts in pasted texts and pasted things, a space between them, as one
      # step.
      def put(pieces)
        @scroll_top = nil
        @jump = nil
        change
        pieces.each_with_index do |piece, index|
          splice(" ") if index.positive?
          splice(piece.is_a?(String) ? pasted(piece) : hold(piece))
        end
      end

      # The mark that stands for +held+ from now on, not yet in the text.
      def hold(held)
        mark = (FIRST_MARK + @held.size).chr(Encoding::UTF_8)
        @held[mark] = held
        mark
      end

      # What +marked+ holds, by mark, in the order it was pasted, each with its
      # number among those of its kind, as Pi numbers its pastes.
      def numbered(marked = text)
        counts = {} #: Hash[Symbol, Integer]
        found = {} #: Hash[String, [held, Integer]]
        marked.scan(MARKS).map(&:to_s).uniq.sort.each do |mark|
          held = @held[mark] or next
          number = counts.fetch(held.series, 0) + 1
          counts[held.series] = number
          found[mark] = [held, number]
        end
        found
      end

      # +marked+ as the user reads it, each mark by its name.
      def shown(marked = text)
        names = labels(marked)
        marked.gsub(MARKS) { |mark| names.fetch(mark, mark) }
      end

      # +marked+ with every mark replaced by what it stands for.
      def expanded(marked = text)
        found = numbered(marked)
        marked.gsub(MARKS) do |mark|
          held, number = found[mark]
          held && number ? held.expansion(number) : mark
        end
      end

      # The text for an external editor: pasted texts in full, images by name.
      def exported(marked = text) = written(marked, numbered(marked))

      # Takes up what an external editor made of #exported: each image's name,
      # where it was written, is its mark again.
      def import(returned)
        marked = text
        places = [] #: Array[[String, String, Integer]]
        found = numbered(marked)
        found.each do |mark, (held, number)|
          next unless held.series == :image

          name = held.label(number)
          before = marked[0, marked.index(mark).to_i].to_s
          # The user may have typed the same name earlier in the text.
          places << [mark, name, written(before, found).scan(name).size]
        end
        edited = Editor.normalize(returned)
        places.each { |mark, name, nth| edited = put_mark(edited, mark, name, nth) }
        replace(edited)
      end

      # All of the text, with the cursor at its end.
      def replace(text)
        @scroll_top = nil
        text = own(text)
        leave_history
        @last = nil
        save if text != self.text
        @lines = [""]
        @row = @col = 0
        splice(text)
      end

      # The text to send, after which the editor is empty; nil when a backslash
      # before the cursor made a new line instead.
      def submit
        if after_backslash?
          delete_char_backward
          new_line
          return
        end

        sent = History.trim(text)
        @scroll_top = nil
        @lines = [""]
        move_to(0, 0)
        @undo.clear
        @last = @jump = nil
        leave_history
        sent
      end

      # +width+ is that of the box, whose last cell is the cursor's.
      def resize(width, rows = 24)
        @width = Cells.at_least(width - 1, 1)
        @page = Cells.at_least((rows * 0.3).floor, 5)
      end

      # The actual pictures and dropped file references in the current window.
      # @dynamic pictures, files
      attr_reader :pictures, :files

      def dragging? = @dragging

      def clear_selection
        @drag_anchor = @drag_head = nil
        @dragging = false
      end

      def drag_start(column, visual_row)
        moved = click(column, visual_row)
        @drag_anchor = [@row, @col]
        @drag_head = [@row, @col]
        @dragging = true
        moved
      end

      def drag_move(column, visual_row)
        return false unless @dragging

        pos = position_at(column, visual_row) or return false
        return false if pos == @drag_head

        @drag_head = pos
        @row, @col = pos
        true
      end

      def drag_end
        return nil unless @dragging

        @dragging = false
        selected = selected_text
        clear_selection if selected.nil? || selected.empty?
        selected
      end

      def selected_text
        range = ordered_selection or return nil
        from, to = range
        r0, c0 = from
        r1, c1 = to
        return nil if r0 == r1 && c0 == c1

        names = @held.empty? ? {} : labels(text) #: Hash[String, String]
        if r0 == r1
          drawn(@lines.fetch(r0)[c0...c1].to_s, names)
        else
          parts = [drawn(@lines.fetch(r0)[c0..].to_s, names)]
          ((r0 + 1)...r1).each { |r| parts << drawn(@lines.fetch(r), names) }
          parts << drawn(@lines.fetch(r1)[0...c1].to_s, names)
          parts.join("\n")
        end
      end

      # Returns [from_cell, upto_cell] on rendered visual row +visual_idx+, or nil.
      def selected_cells(visual_idx)
        range = ordered_selection or return nil
        slice = @last_slice or return nil
        place = slice[visual_idx] or return nil
        from, to = range
        r0, c0 = from
        r1, c1 = to
        return nil if r0 == r1 && c0 == c1

        row_idx, wrap_idx = place
        return nil if row_idx < r0 || row_idx > r1

        row_text = @lines.fetch(row_idx)
        span = wrap(row_text).fetch(wrap_idx)
        sel_start = (row_idx == r0 ? [c0, span.begin].max : span.begin).to_i
        sel_end = (row_idx == r1 ? [c1, span.end].min : span.end).to_i
        return nil unless sel_start < sel_end

        names = @held.empty? ? {} : labels(text) #: Hash[String, String]
        left = row_text[span.begin...sel_start].to_s.grapheme_clusters.sum { |c| cells(c, names) }
        wide = row_text[sel_start...sel_end].to_s.grapheme_clusters.sum { |c| cells(c, names) }
        [left, left + wide]
      end

      # Scrolls the prompt input viewport independently of the conversation
      # scrollback. Returns true when the visible range changed.
      def scroll_view(delta)
        most = @last_window
        max_top = total_rows - most
        return false unless max_top.positive?

        current = @scroll_top || default_top(most)
        next_top = (current + delta).clamp(0, max_top)
        return false if !@scroll_top.nil? && next_top == current

        @scroll_top = next_top
        true
      end

      # Returns [total_rows, visible_rows, top_offset] when the prompt overflows
      # the input box, or nil when it fits.
      def scroll_metrics(most = @last_window)
        total = total_rows
        return nil if most <= 0 || total <= most

        offset = (@scroll_top || default_top(most)).clamp(0, total - most)
        [total, most, offset]
      end

      # Jumps the prompt viewport directly to +offset+ (used by scrollbar drag).
      def scroll_to(offset, most = @last_window)
        max_top = total_rows - most
        return false unless max_top.positive?

        next_top = offset.clamp(0, max_top)
        return false if @scroll_top == next_top

        @scroll_top = next_top
        true
      end

      # Returns [first_row, last_row, total_rows] (1-based) when the prompt has
      # more visual lines than fit in the input box, or nil otherwise.
      def scroll_indicator(most = @last_window)
        scroll_top = @scroll_top
        if scroll_top
          total = total_rows
          return if total <= most

          top = scroll_top.clamp(0, total - most)
          return [top + 1, top + most, total]
        end

        if @lines.size > most
          last = (@row + 1).clamp(most, @lines.size)
          first = Cells.at_least(last - most + 1, 1)
          return [first, last, @lines.size]
        end

        total = total_rows
        return if total <= most

        top = default_top(most).clamp(0, total - most)
        [top + 1, top + most, total]
      end

      # At most +most+ rows that end at the cursor's, or start the text, and the
      # cursor's cell and row in them.
      def window(most)
        @last_window = most
        return scrolled_window(most) if @scroll_top

        if @held.empty? && @lines.size == 1
          single_line = @lines.fetch(0)
          key = [single_line, @width, @col, most] #: [String, Integer, Integer, Integer]
          cached_val = @last_window_value
          cached_slice = @last_window_slice
          if cached_val && cached_slice && @last_window_key == key
            @last_slice = cached_slice
            return cached_val
          end
        end

        cursor = visual
        # Keep one context row visible below the cursor when content continues
        # beneath it, so tall prompts always reveal whether more lines follow.
        scrolloff = most >= 3 ? 1 : 0
        below = 0
        look = cursor
        while below < scrolloff && (lower = step(look, 1))
          look = lower
          below += 1
        end
        above_limit = most - 1 - below
        first = cursor
        above = 0
        while above < above_limit && (higher = step(first, -1))
          first = higher
          above += 1
        end
        rows = [] #: Array[String]
        slice = [] #: Array[place]
        @last_slice = slice
        @pictures.clear
        @files.clear
        # Without a paste there is no mark to name, and the text is not joined.
        names = @held.empty? ? {} : labels(text) #: Hash[String, String]
        # @type var at: place?
        at = first
        while at && rows.size < most
          slice << at
          raw = @lines.fetch(at[0])[wrap(@lines.fetch(at[0])).fetch(at[1])].to_s
          unless names.empty?
            raw.scan(MARKS).each do |mark|
              held = @held[mark.to_s]
              @pictures << held if held.is_a?(Paste::Picture)
              @files << held if held.is_a?(Paste::FileRef)
            end
          end
          rows << drawn(raw, names)
          at = step(at, 1)
        end
        start = wrap(line).fetch(cursor[1]).begin
        before = line[start...@col].to_s
        cursor_x = names.empty? ? Cells.of(before) : before.grapheme_clusters.sum { |cluster| cells(cluster, names) }
        result = [rows, [cursor_x, above]] #: [Array[String], place?]
        if @held.empty? && @lines.size == 1
          @last_window_key = [@lines.fetch(0), @width, @col, most]
          @last_window_value = result
          @last_window_slice = slice
        end
        result
      end

      # Places the cursor at the cell (+column+, +visual_row+) inside the last
      # rendered input window.
      def click(column, visual_row)
        pos = position_at(column, visual_row) or return false
        @row, @col = pos
        @scroll_top = nil
        clear_selection
        leave_history
        true
      end

      private

      def position_at(column, visual_row)
        slice = @last_slice
        return nil unless slice && !slice.empty?

        idx = visual_row.clamp(0, slice.size - 1)
        row_idx, wrap_idx = slice.fetch(idx)
        row_text = @lines.fetch(row_idx)
        span = wrap(row_text).fetch(wrap_idx)
        names = @held.empty? ? {} : labels(text) #: Hash[String, String]
        target = Cells.at_least(column.to_i, 0)
        used = 0
        offset = span.begin
        row_text[span].to_s.each_grapheme_cluster do |cluster|
          w = cells(cluster, names)
          break if used + w > target

          used += w
          offset += cluster.length
        end
        [row_idx, offset.clamp(0, row_text.length)]
      end

      def ordered_selection
        a = @drag_anchor
        b = @drag_head
        return nil unless a && b

        (a <=> b).to_i <= 0 ? [a, b] : [b, a]
      end

      # How many rows each line takes. No line is ever changed in place, so the
      # lines that are the same objects as at the last count keep their number;
      # comparing them all costs next to nothing beside wrapping them.
      def row_counts
        return @row_counts if @counted_width == @width && @counted_lines == @lines

        # The name of a mark, and so its width, depends on the marks before it.
        fresh = @counted_width != @width || !@held.empty?
        before = @counted_lines
        shared = before.size < @lines.size ? before.size : @lines.size
        shared = 0 if fresh
        head = 0
        head += 1 while head < shared && before[head].equal?(@lines[head])
        tail = 0
        tail += 1 while tail < shared - head && before[-1 - tail].equal?(@lines[-1 - tail])
        changed = @lines[head, @lines.size - head - tail].to_a.map { |row_text| wrap(row_text).size }
        @row_counts = @row_counts.first(head) + changed + @row_counts.last(tail)
        @counted_lines = @lines.dup
        @counted_width = @width
        @row_counts
      end

      def total_rows = row_counts.sum

      def default_top(most)
        row, part = visual
        Cells.at_least(row_counts.first(row).sum + part - (most - 1), 0)
      end

      # The places of at most +most+ rows from the row +top+ on.
      def places_from(top, most)
        row = 0
        row_counts.each do |count|
          break if top < count

          top -= count
          row += 1
        end
        return [] if row >= @lines.size || most <= 0

        at = [row, top] #: place
        places = [at]
        while places.size < most && (following = step(at, 1))
          places << (at = following)
        end
        places
      end

      def scrolled_window(most)
        max_top = Cells.at_least(total_rows - most, 0)
        top = (@scroll_top || 0).clamp(0, max_top)
        @scroll_top = top
        slice = places_from(top, most)
        @last_slice = slice
        rows = [] #: Array[String]
        @pictures.clear
        @files.clear
        names = @held.empty? ? {} : labels(text) #: Hash[String, String]
        slice.each do |row_idx, wrap_idx|
          raw = @lines.fetch(row_idx)[wrap(@lines.fetch(row_idx)).fetch(wrap_idx)].to_s
          unless names.empty?
            raw.scan(MARKS).each do |mark|
              held = @held[mark.to_s]
              @pictures << held if held.is_a?(Paste::Picture)
              @files << held if held.is_a?(Paste::FileRef)
            end
          end
          rows << drawn(raw, names)
        end
        cursor = visual
        cursor_row = slice.index(cursor)
        pos = if cursor_row
                start = wrap(line).fetch(cursor[1]).begin
                [line[start...@col].to_s.grapheme_clusters.sum { |cluster| cells(cluster, names) }, cursor_row] #: place
              end
        [rows, pos]
      end

      def line = @lines.fetch(@row)

      def snapshot = [@lines.dup, @row, @col]

      def save
        @undo.shift if @undo.size >= UNDO_LIMIT
        @undo << snapshot
      end

      # The start of an edit that is a step of its own.
      def change
        clear_selection
        leave_history
        @last = nil
        save
      end

      def restore(state)
        lines, row, col = state
        @lines = lines
        move_to(row, col)
      end

      def move_to(row, col)
        @row = row
        @col = boundary(line, col)
        @preferred = @snapped = nil
      end

      # The first grapheme boundary at or after +col+.
      def boundary(text, col)
        return col if text.ascii_only?

        at = 0
        text.each_grapheme_cluster do |cluster|
          break if at >= col

          at += cluster.length
        end
        at
      end

      # Puts +text+ in at the cursor and returns where it ends.
      def splice(text)
        pieces = text.split("\n", -1)
        pieces = [""] if pieces.empty?
        pieces[0] = line[0, @col].to_s + pieces.fetch(0)
        col = pieces.fetch(-1).length
        pieces[-1] = pieces.fetch(-1) + line[@col..].to_s
        row = @row + pieces.size - 1
        @lines.delete_at(@row)
        @lines.insert(@row, *pieces)
        move_to(row, col)
        [row, col]
      end

      # Takes out what lies between two places and returns it.
      def cut(from, to)
        first, start = from
        last, stop = to
        head = @lines.fetch(first)
        tail = @lines.fetch(last)
        removed = if first == last then head[start...stop].to_s
                  else [head[start..], *@lines[(first + 1)...last], tail[0, stop]].join("\n")
                  end
        @lines.slice!(first, last - first + 1)
        @lines.insert(first, head[0, start].to_s + tail[stop..].to_s)
        move_to(first, start)
        removed
      end

      def here = [@row, @col]

      # The end of the line above and the start of the one below.
      def above
        [@row - 1, @lines.fetch(@row - 1).length] if @row.positive?
      end

      def below
        [@row + 1, 0] if @row < @lines.size - 1
      end

      # The column a grapheme back or on in the line, which has one there.
      def previous_column = @col - line[0, @col].to_s.grapheme_clusters.fetch(-1).length

      def next_column = @col + line[@col..].to_s.grapheme_clusters.fetch(0).length

      def delete_char_backward
        remove(@col.positive? ? [@row, previous_column] : above, here)
      end

      def delete_char_forward
        remove(here, @col < line.length ? [@row, next_column] : below)
      end

      def remove(from, to)
        leave_history
        @last = nil
        return unless from && to

        save
        cut(from, to)
      end

      def delete_word_backward
        kill(@col.positive? ? [@row, Words.backward(line, @col)] : above, here, prepend: true)
      end

      def delete_word_forward
        kill(here, @col < line.length ? [@row, Words.forward(line, @col)] : below, prepend: false)
      end

      def delete_to_line_start
        kill(@col.positive? ? [@row, 0] : above, here, prepend: true)
      end

      def delete_to_line_end
        kill(here, @col < line.length ? [@row, line.length] : below, prepend: false)
      end

      # Deletes into the kill ring, where kills in a row make one entry.
      def kill(from, to, prepend:)
        leave_history
        return unless from && to

        save
        removed = cut(from, to)
        if @last == :kill && (latest = @kills.pop)
          removed = prepend ? removed + latest : latest + removed
        end
        @kills << removed
        @last = :kill
      end

      def yank
        text = @kills.last or return
        leave_history
        save
        put_back(text)
      end

      # Puts the entry before the yanked one in its place.
      def yank_pop
        yanked = @yanked
        return unless @last == :yank && yanked && @kills.size > 1

        leave_history
        save
        cut(yanked[0], yanked[1])
        @kills.unshift(@kills.fetch(-1))
        @kills.pop
        put_back(@kills.fetch(-1))
      end

      def put_back(text)
        from = here
        @yanked = [from, splice(text)]
        @last = :yank
      end

      def undo
        leave_history
        state = @undo.pop or return
        restore(state)
        @last = nil
      end

      def new_line
        change
        splice("\n")
      end

      def cursor_left
        @last = nil
        if @col.positive? then move_to(@row, previous_column)
        elsif (place = above) then move_to(place[0], place[1])
        end
      end

      def cursor_right
        @last = nil
        if @col < line.length then move_to(@row, next_column)
        elsif (place = below) then move_to(place[0], place[1])
        else
          # At the very end the column is kept for the moves up from there.
          @preferred = @col - wrap(line).fetch(visual[1]).begin
        end
      end

      def cursor_word_left
        @last = nil
        if @col.positive? then move_to(@row, Words.backward(line, @col))
        elsif (place = above) then move_to(place[0], place[1])
        end
      end

      def cursor_word_right
        @last = nil
        if @col < line.length then move_to(@row, Words.forward(line, @col))
        elsif (place = below) then move_to(place[0], place[1])
        end
      end

      def cursor_line_start
        @last = nil
        move_to(@row, 0)
      end

      def cursor_line_end
        @last = nil
        move_to(@row, line.length)
      end

      # On the first row Up goes through the history once the text is empty, the
      # history is shown or the cursor is at the line's start.
      def cursor_up
        if step(visual, -1) then move_rows(-1)
        elsif empty? || @browsing > -1 || @col.zero? then browse(-1)
        else cursor_line_start
        end
      end

      def cursor_down
        if step(visual, 1) then move_rows(1)
        elsif @browsing > -1 then browse(1)
        else cursor_line_end
        end
      end

      def page_up = move_rows(-@page)

      def page_down = move_rows(@page)

      def jump_forward = start_jump(:forward)

      def jump_backward = start_jump(:backward)

      def start_jump(direction)
        @jump = direction
      end

      # To the next +character+ that way, staying when there is none.
      def jump(character)
        direction = @jump or return
        @jump = @last = nil
        forward = direction == :forward
        rows = forward ? @row.upto(@lines.size - 1) : @row.downto(0)
        rows.each do |row|
          # As in Pi, a jump back from a line's start still looks at its first character.
          from = (forward ? @col + 1 : Cells.at_least(@col - 1, 0) if row == @row)
          col = found(@lines.fetch(row), character, from, direction)
          return move_to(row, col) if col
        end
      end

      # Where +character+ starts a grapheme of +text+, at or past +from+.
      def found(text, character, from, direction)
        # @type var at: Integer?
        at = direction == :forward ? text.index(character, from || 0) : text.rindex(character, from || -1)
        while at && boundary(text, at) != at
          at = if direction == :forward then text.index(character, at + 1)
               elsif at.positive? then text.rindex(character, at - 1)
               end
        end
        at
      end

      def history_previous = browse(-1)

      def history_next = browse(1)

      # -1 goes to older input and 1 to newer, and past the newest is what was
      # being written.
      def browse(direction)
        @last = nil
        place = @browsing - direction
        return if place < -1 || place >= @history.size

        if @browsing == -1
          save
          @draft = snapshot
        end
        @browsing = place
        if place == -1
          draft = @draft or return
          @draft = nil
          restore(draft)
        else
          @lines = [""]
          @row = @col = 0
          splice(own(@history[place].to_s))
          # Going up the text is read from its start, going down from its end.
          move_to(0, 0) if direction == -1
        end
      end

      def leave_history
        @browsing = -1
        @draft = nil
      end

      # +part+ of a text as an external editor gets it, its marks numbered as
      # +found+ has them for the whole.
      def written(part, found)
        part.gsub(MARKS) do |mark|
          held, number = found[mark]
          next mark unless held && number

          held.series == :image ? held.label(number) : held.expansion(number)
        end
      end

      # A text of this editor's own, normalized with its marks kept.
      def own(text)
        parts = CLI.text(text).split(/(#{MARKS})/o)
        parts.map { |part| @held.key?(part) ? part : Editor.normalize(part) }.join
      end

      # A paste as it goes into the text: cleaned, apart from a word it would
      # run into when it is a path, and folded when it is long.
      def pasted(text)
        text = Paste.clean(text)
        text = " #{text}" if text.match?(%r{\A[/~.]}) && line[0, @col].to_s.match?(/\w\z/)
        folded = Paste.fold(text)
        folded ? hold(folded) : text
      end

      # +edited+ with the +nth+ place of +name+, or the last there is, made
      # +mark+. An image whose name was removed is removed.
      def put_mark(edited, mark, name, nth)
        places = [] #: Array[Integer]
        # @type var at: Integer?
        at = edited.index(name)
        while at
          places << at
          at = edited.index(name, at + name.length)
        end
        at = places[nth] || places.last or return edited

        "#{edited[0, at]}#{mark}#{edited[at + name.length..]}"
      end

      def labels(marked)
        numbered(marked).to_h { |mark, (held, number)| [mark, held.label(number)] }
      end

      # +row+ as drawn: each mark by its name, cut to the width of the box.
      def drawn(row, names)
        row.gsub(MARKS) do |mark|
          name = names.fetch(mark, mark)
          name.length > @width ? "#{name[0, @width - 1]}]" : name
        end
      end

      def cells(cluster, names)
        return Cells.width(cluster) unless cluster.match?(MARKS)

        Cells.sum(drawn(cluster, names).grapheme_clusters)
      end

      MAX_WRAP_CACHE = 128

      # The characters of each row +text+ takes, wrapped as Pi wraps.
      def wrap(text)
        marked = text.match?(MARKS)
        # No grapheme takes more than two cells for each of its characters.
        return [0...text.length] if !marked && text.length * 2 <= @width

        unless marked
          if @wrap_cache_width != @width
            @wrap_cache_width = @width
            @wrap_cache.clear
          end
          cached = @wrap_cache[text]
          return cached if cached
        end

        names = marked ? labels(self.text) : {} #: Hash[String, String]

        rows = [] #: Array[Range[Integer]]
        start = used = at = 0
        break_at = nil #: Integer?
        break_used = 0
        clusters = text.grapheme_clusters
        clusters.each_with_index do |cluster, index|
          cells = cells(cluster, names)
          if used + cells > @width
            if break_at && used - break_used + cells <= @width
              rows << (start...break_at)
              start = break_at
              used -= break_used
            elsif start < at
              rows << (start...at)
              start = at
              used = 0
            end
            break_at = nil
          end
          used += cells
          at += cluster.length
          following = clusters[index + 1]
          next unless following && !following.match?(SPACE)
          next unless cluster.match?(SPACE) || cluster.match?(CJK) || following.match?(CJK)

          break_at = at
          break_used = used
        end
        rows << (start...text.length)
        unless marked
          @wrap_cache.clear if @wrap_cache.size >= MAX_WRAP_CACHE
          @wrap_cache[text] = rows.freeze
        end
        rows
      end

      # The row that holds +col+: the last one that starts at or before it.
      def row_of(rows, col) = (rows.bsearch_index { |row| row.begin > col } || rows.size) - 1

      # The line of the cursor and its row within that line.
      def visual = [@row, row_of(wrap(line), @col)]

      # The row above or below +at+, or nil past an end of the text.
      def step(at, direction)
        row, part = at
        part += direction
        return [row, part] if part >= 0 && part < wrap(@lines.fetch(row)).size

        row += direction
        return if row.negative? || row >= @lines.size

        [row, direction.negative? ? wrap(@lines.fetch(row)).size - 1 : 0]
      end

      def move_rows(count)
        @last = nil
        from = visual
        to = from #: place
        count.abs.times { to = step(to, count <=> 0) || break }
        land(from, to)
      end

      # Puts the cursor on the row +to+, in the column it had on the row +from+.
      def land(from, to)
        sources = wrap(@lines.fetch(from[0]))
        source = sources.fetch(from[1])
        snapped = @snapped
        current = snapped ? snapped - sources.fetch(row_of(sources, snapped)).begin : @col - source.begin
        targets = wrap(@lines.fetch(to[0]))
        target = targets.fetch(to[1])
        # Past a row that wraps, the next one starts where this one would end.
        most = ->(rows, row, index) { index == rows.size - 1 ? row.size : Cells.at_least(row.size - 1, 0) }
        moved = column(current, most.call(sources, source, from[1]), most.call(targets, target, to[1]))
        @row = to[0]
        wanted = target.begin + moved
        wanted = line.length if wanted > line.length
        start = boundary(line, wanted)
        start -= line[0, start].to_s.grapheme_clusters.fetch(-1).length if start != wanted
        @snapped = (wanted if start != wanted)
        @col = start
      end

      # Pi's rule for the column that vertical moves keep.
      def column(current, source, target)
        preferred = @preferred
        if !preferred || current < source
          @preferred = (current if target < current)
          target < current ? target : current
        elsif target < current || target < preferred
          target
        else
          @preferred = nil
          preferred
        end
      end
    end
  end
end
