# frozen_string_literal: true

# The keys of the full screen mode, its search box and its way back to the end
# follow Pi (packages/tui/src/tui-alt-screen.ts and
# packages/coding-agent/src/modes/interactive/tui-renderer.ts at 9d2e941), MIT
# License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "links"
require_relative "mouse"
require_relative "search"
require_relative "transcript"

module TLRuby
  module TUI
    # The part of the screen that shows the conversation, with its scrolling,
    # search, selection and copy buttons. Its contract:
    #
    #   in:  what is said, through +transcript+; keys as the names of their
    #        actions; mouse events; the size of its place and the time
    #   out: rows of runs of text and style; what it wants done, as a Request;
    #        when it wants to be drawn again
    #
    # Esc and Ctrl+C stay with the caller, which decides what they do: while
    # open? is true, closing this is the first thing, by dismiss.
    #
    # It touches no terminal, clipboard or clock of its own, but for the clock
    # that cuts a long search into slices.
    class Conversation
      # +kind+ is :redraw, :copy (value: the text; press: the button, or nil),
      # or one of the mouse's for the input box and lists under it.
      Request = Data.define(:kind, :value, :press)

      class Request
        # @dynamic kind, value, press
        def initialize(kind:, value: nil, press: nil) = super
      end

      REDRAW = Request.new(kind: :redraw)
      # How long one slice of a search may hold up keys and frames.
      SEARCH_SECONDS = 0.004
      # How long one slice of building tool output anew may hold them up, and
      # how long after it the next one is due: at once would leave no turn for
      # the keys to be read.
      REBUILD_SECONDS = 0.008
      REBUILD_PAUSE = 0.001
      SCROLLING = { "tui.altScreen.pageUp" => :page_up, "tui.altScreen.pageDown" => :page_down,
                    "tui.altScreen.top" => :top, "tui.altScreen.bottom" => :bottom }.freeze
      # The actions that are the conversation's alone.
      ACTIONS = [*SCROLLING.keys, "tui.altScreen.search", "tui.altScreen.searchNext", "tui.altScreen.searchPrevious",
                 "tui.altScreen.searchClose", "app.message.copy"].freeze
      BUTTON_STYLES = { idle: :button, hover: :button_hover, done: :copied, failed: :error }.freeze

      # @dynamic transcript
      attr_reader :transcript

      # With +keys+, a view that is not at the newest line marks the way back.
      def initialize(effects, mouse: true, whole: false, keys: nil, auto_fold_tools: true, cwd: nil)
        @keys = keys
        @cwd = cwd
        @transcript = Transcript.new(effects, whole: whole, auto_fold_tools: auto_fold_tools)
        @view = @transcript.view
        @mouse = Mouse.new(@view, width: ->(cluster) { Cells.width(cluster) }, enabled: mouse)
        # A block that ends as it stood has a button now and no line that changed.
        @transcript.on_source do |block, kind, source|
          @cache_epoch += 1
          @mouse.buttons.attach(block, kind, &source)
        end
        @transcript.on_shift { |by| @mouse.buttons.shift(by) }
        # The words looked for, or nil while the search box is closed.
        @query = nil #: String?
        @search = nil #: Search?
        @from = nil #: Integer?
        @place = nil #: Scrollback::Place?
        @revealed = false
        @cache_epoch = 0 #: Integer
        @last_rows_key = nil #: [Integer, Integer, Integer, Scrollback::Anchor?, bool, Integer, Integer]?
        @last_rows = nil #: Array[Array[Cells::run]]?
      end

      # Forgets the rows made in the colours of another theme.
      def restyle = @cache_epoch += 1

      # The rows of its place, +width+ by +height+, as they look at +at+
      # seconds, or as they stand when +at+ is nil.
      def rows(width, height, at: nil, cacheable: false)
        if cacheable && standing?
          cached = @last_rows
          return cached if cached && @last_rows_key == rows_key(width, height)
        end
        shown = @transcript.shown(width, height, at: at)
        frame = @mouse.draw(shown, Mouse::Areas.new(conversation: height, columns: width))
        rows = shown.map(&:runs)
        frame.marks.each { |mark| paint(rows, mark.row, mark.from...mark.upto, :marked) }
        found(rows, shown)
        frame.buttons.each do |button|
          put(rows, button.row, button.column, [[button.text, BUTTON_STYLES.fetch(button.state)]])
        end
        mark_bottom(rows, width, frame.buttons)
        search_box(rows, width)
        if cacheable && standing?
          @last_rows_key = rows_key(width, height)
          @last_rows = rows.freeze
        else
          @last_rows_key = nil
          @last_rows = nil
        end
        rows
      end

      # What a part that replaces this one in its place is given: the size,
      # what was said, the rows as this one shows them, the first line looked
      # at and whether something new arrived below.
      def given(width, height, at: nil)
        rows = rows(width, height, at: at)
        { width: width, height: height, entries: @transcript.entries, rows: rows,
          top_line: @view.top_line, unseen: @view.unseen? }
      end

      # A key, as the actions bound to it and the text it types. Returns nil
      # when the key is not for the conversation.
      def key(actions, typed)
        taken = @query ? find_key(actions, typed) : (own_key(actions) unless typed)
        # A key that is for the input box changes nothing here.
        @cache_epoch += 1 if taken
        taken
      end

      def searching? = !@query.nil?

      # Starts over, for another conversation: nothing of the last one can be
      # scrolled to, found, selected or copied.
      def clear
        @cache_epoch += 1
        @last_rows_key = nil
        @last_rows = nil
        @transcript.clear
        @mouse.clear
        close_search
      end

      # Whether something is open over the conversation: the search box or a
      # selection.
      def open? = searching? || @mouse.selection.active?

      # Currently drag-selected text, if any.
      def selection_text = (@mouse.selection.text if @mouse.selection.active?)

      # Closes what is open, the search box first.
      def dismiss
        @cache_epoch += 1
        searching? ? close_search : (REDRAW if @mouse.selection.clear)
      end

      # Pasted text goes into the search box while it is open.
      def paste(text)
        query = @query or return

        @cache_epoch += 1
        look_for(query + text.tr("\r\n", "  "))
      end

      def mouse(event, now)
        result = @mouse.handle(event, now) or return
        @cache_epoch += 1
        if result.kind == :toggle
          block_val = result.value
          toggled = case block_val
                    when Array
                      b, l = block_val
                      b.is_a?(Integer) && @transcript.toggle_block(b, line: l)
                    when Integer
                      @transcript.toggle_block(block_val)
                    else
                      false
                    end
          return REDRAW if toggled

          row = event[:row]
          col = event[:column]
          if row.is_a?(Integer) && col.is_a?(Integer) && (text = @mouse.row_text(row))
            target = Links.at(text, col, cwd: @cwd)
            return Request.new(kind: :open_link, value: target) if target
          end
          return nil
        end

        value = result.value
        case value
        when Buttons::Press
          text = value.action == :copy ? @mouse.buttons.source(value.block) : @mouse.buttons.snippet(value)
          Request.new(kind: :copy, value: text, press: value)
        else
          Request.new(kind: result.kind, value: value)
        end
      end

      # The button of +press+ was copied from, or not for +reason+.
      def copied(press, now, reason: nil)
        @cache_epoch += 1
        @mouse.buttons.done(press, now, reason: reason)
      end

      def open_search
        @cache_epoch += 1
        @query = +""
        @search = nil
        # The place read, by its block: line numbers may still move.
        @from = nil
        @place = @view.places(@view.shown.first(1)).first
        REDRAW
      end

      # Does what has come due before a frame: scrolling by the wheel or at an
      # edge, a slice of building tool output anew or of a search. Whether
      # anything changed.
      def tick(now)
        changed = @mouse.settle(now)
        if changed || !@view.settled?
          @cache_epoch += 1
        end
        return rebuild unless @view.settled?

        search = @search
        return changed if !search || search.done?

        deadline = monotonic + SEARCH_SECONDS
        search.step
        search.step until search.done? || monotonic > deadline
        # The box tells how far it is.
        @cache_epoch += 1
        reveal_first(search)
        true
      end

      # When tick has something to do without an event, or nil.
      def due(now)
        return now + REBUILD_PAUSE unless @view.settled?
        return now + Transcript::STEP_SECONDS if @transcript.absorbing?

        search = @search
        search && !search.done? ? now : @mouse.due
      end

      private

      # Whether the rows look the same until something is done or said.
      def standing? = @view.settled? && !@transcript.absorbing? && !@mouse.due

      # What the rows are made of, told without laying out any of them.
      def rows_key(width, height)
        [width, height, @view.revision, @view.anchor, @view.unseen?, @view.size, @cache_epoch]
      end

      def own_key(actions)
        scrolled = scroll(actions)
        return scrolled if scrolled
        return open_search if actions.include?("tui.altScreen.search")
        return toggle_tools if actions.include?("app.tools.expand")

        copy_answer if actions.include?("app.message.copy")
      end

      # What is selected stands on rows that move.
      def toggle_tools
        @mouse.selection.clear
        @transcript.toggle_expanded
        REDRAW
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def scroll(actions)
        action = actions.find { |name| SCROLLING.key?(name) } or return
        @view.public_send(SCROLLING.fetch(action))
        REDRAW
      end

      def copy_answer
        if (selected = selection_text)
          return Request.new(kind: :copy, value: selected)
        end

        source = @transcript.last_answer
        return Request.new(kind: :copy, value: TUI.plain(source.call)) if source

        @transcript.said(:error, "Nothing to copy yet.\n")
        REDRAW
      end

      # A key while the search box is open: all are its, but Esc, Ctrl+C and
      # the one that stops the program's job.
      def find_key(actions, typed)
        return if %w[app.interrupt app.clear app.suspend].any? { |action| actions.include?(action) }

        query = @query.to_s
        return look_for(query + typed) if typed
        return step_to(:previous_match) if actions.include?("tui.altScreen.searchPrevious")
        return step_to(:next_match) if actions.include?("tui.altScreen.searchNext")
        return close_search if closing?(actions)
        return look_for(query.grapheme_clusters[0...-1].to_a.join) if actions.include?("tui.editor.deleteCharBackward")
        scroll(actions) || REDRAW
      end

      def closing?(actions)
        %w[tui.altScreen.searchClose tui.altScreen.search].any? { |action| actions.include?(action) }
      end

      def close_search
        @query = @search = nil
        REDRAW
      end

      def look_for(query)
        @query = query
        @from = @search&.current&.line || @from
        @search = nil
        # A search counts lines by their global numbers: it waits until no
        # block is left to build.
        find if @view.settled?
        REDRAW
      end

      def find
        query = @query
        return if !query || query.strip.empty?

        place = @place
        from = @from ||= (place && @view.line_of(place.block, place.offset)) || 0
        @search = Search.new(@view, query, width: ->(cluster) { Cells.width(cluster) }, from: from)
        @revealed = false
      end

      def rebuild
        @view.catch_up(REBUILD_SECONDS)
        find if @view.settled?
        true
      end

      def step_to(direction)
        search = @search
        match = direction == :next_match ? search&.next_match : search&.previous_match
        @view.reveal(match.line, match.at) if match
        REDRAW
      end

      def reveal_first(search)
        return if @revealed

        match = search.current or return
        @view.reveal(match.line, match.at)
        @revealed = true
      end

      # Draws the way back to the newest line in the middle of the last row, or
      # left of a copy button that is there, and lets the pointer find it.
      def mark_bottom(rows, width, buttons)
        keys = @keys
        return unless keys && !rows.empty? && @view.below?

        row = rows.size - 1
        room = buttons.find { |button| button.row == row }&.column || width
        text = bottom_texts(keys).find { |said| Cells.sum(said.grapheme_clusters) <= room } or return
        columns = Cells.sum(text.grapheme_clusters)
        middle = (width - columns) / 2
        left = middle + columns > room ? room - columns : middle
        put(rows, row, left, [[text, bottom_wine_role]])
        @mouse.indicate(row, left...(left + columns))
      end

      def bottom_wine_role
        last_shown = @view.shown.last&.line || (@view.size - 1)
        lines_below = [@view.size - 1 - last_shown, 0].max
        level = case lines_below
                when 0..15 then 1
                when 16..50 then 2
                when 51..140 then 3
                when 141..320 then 4
                else 5
                end
        level = 4 if @view.unseen? && level < 4
        :"bottom_wine_#{level}"
      end

      # What the mark may say, the fullest first. Without the mouse it is a hint,
      # and keeps the key longest.
      def bottom_texts(keys)
        count = @view.unseen_count
        words = count.positive? ? "#{count} New" : (@view.unseen? ? "New" : "Latest")
        key = keys.name_of("tui.altScreen.bottom")
        return [" ↓ #{words} ", " ↓ "] unless key

        [" ↓ #{words} · #{key} ", " ↓ #{@mouse.enabled? ? words : key} ", " ↓ "]
      end

      def found(rows, shown)
        search = @search or return

        search.marks(shown).each do |mark|
          paint(rows, mark.row, mark.from...mark.upto, mark.current ? :current : :found)
        end
      end

      # The box of the search, at the right of the first row.
      def search_box(rows, width)
        query = @query or return

        status = @search&.status.to_s
        text = " Find: #{query}▏ #{"#{status} " unless status.empty?}"
        clusters = text.grapheme_clusters
        # A long query shows its end, where it is typed.
        clusters.shift while clusters.size > 1 && Cells.sum(clusters) > width
        rows << [] if rows.empty?
        put(rows, 0, Cells.at_least(width - Cells.sum(clusters), 0), [[clusters.join, :bar]])
      end

      # Lays the style +over+ on the columns +range+ of row +index+.
      def paint(rows, index, range, over)
        runs = rows[index] or return
        inside = Cells.cut(runs, range).map do |text, style|
          [text, Cells.style(style).patch(STYLES.fetch(over))] #: Cells::run
        end
        rows[index] = Cells.cut(runs, 0...range.begin) + inside + Cells.cut(runs, range.end...)
      end

      # Puts the runs +over+ on row +index+ from +column+ on, over what is there.
      def put(rows, index, column, over)
        runs = rows[index] or return
        before = Cells.cut(runs, 0...column)
        gap = column - before.sum { |text, _| Cells.sum(text.grapheme_clusters) }
        before << [" " * gap, :text] if gap.positive?
        upto = column + over.sum { |text, _| Cells.sum(text.grapheme_clusters) }
        rows[index] = before + over + Cells.cut(runs, upto...)
      end
    end
  end
end
