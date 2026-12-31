# frozen_string_literal: true

require_relative "app"
require_relative "conversation"
require_relative "editor"
require_relative "keybindings"
require_relative "picker"
require_relative "scrollbar"
require_relative "transcript"

module TLRuby
  module TUI
    # A window over the conversation: a title, rows that scroll, and below them
    # the keys that work. Its rows are a conversation of its own, so that they
    # scroll, are searched and are copied as that one is.
    class Popup
      MAX_WIDTH = 100
      # A screen under this width or height is all window.
      NARROW = 60
      LOW = 16
      # The rows of a window that hold no content: its borders, the rule and the
      # keys.
      CHROME = 4
      CLOSING = %w[app.interrupt app.clear tui.select.cancel].freeze
      # What of the view a key of a list or of the input box moves.
      MOVES = { "tui.select.up" => [:page_up, 1], "tui.select.down" => [:page_down, 1],
                "tui.select.pageUp" => [:page_up], "tui.select.pageDown" => [:page_down],
                "tui.editor.cursorLineStart" => [:top], "tui.editor.cursorLineEnd" => [:bottom] }.freeze
      # The keys of the conversation that mean the same in a window.
      CONTENT = [*Conversation::SCROLLING.keys, "tui.altScreen.search"].freeze

      # +text+ as the rows of a window.
      def self.text(text) = text.split("\n", -1).map { |line| [[line, :text]] }

      # +value+, or +limit+ when it is more.
      def self.at_most(value, limit) = value < limit ? value : limit

      # Nothing of +title+ and +rows+ is obeyed by the terminal.
      def initialize(title, rows, keys:, effects:, mouse: true)
        @title = Picker.line(title)
        @keys = keys
        @conversation = Conversation.new(effects, mouse: mouse)
        @view = @conversation.transcript.view.keep_rows
        lines = lines_of(rows)
        @block = @view.append(lines, open: changes?)
        @widest = widest(lines)
        @size = nil
        # The rows the content takes, once counted.
        @needed = nil
        @drawn = false
        @body = [0, 0, 0, 0]
        @foot_top = 0
        @foot_height = 0
        @top = nil
        @tall = nil
        @scrollbar_col = nil #: Integer?
        @dragging_scrollbar = false
      end

      def covers?(row)
        top = @top
        tall = @tall
        !top.nil? && !tall.nil? && row >= top && row < top + tall
      end

      def body_scrollable?
        return false unless @body[3].positive?

        first = @view.shown.first
        (!first.nil? && (first.line.positive? || first.row.positive?)) || !@view.following?
      end

      # Returns [total_rows, visible_rows, top_offset] when the popup body
      # overflows its visible height, or nil when all content fits.
      def body_scroll_metrics
        visible = @body[3]
        return nil unless visible.positive?

        total = 0
        offset = 0
        first = @view.shown.first
        @view.size.times do |idx|
          h = @view.height_of(idx)
          if first && idx < first.line
            offset += h
          elsif first && idx == first.line
            offset += first.row
          end
          total += h
        end
        return nil if total <= visible

        [total, visible, offset.clamp(0, total - visible)]
      end

      def scroll_body_to(offset)
        @view.top
        @view.page_down(offset) if offset.positive?
      end

      # How many rows the docked window takes within +width+ by +height+.
      def height_for(width, height)
        return 0 if width.zero? || height.zero?

        lay(width, height)[3]
      end

      # Draws the window over what is on +frame+, within its first +height+ rows.
      def draw(frame, height)
        width = frame.area.width
        return if width.zero? || height.zero?

        x, y, wide, tall, rows = lay(width, height)
        (y...(y + tall)).each { |row| clear_edges(frame, x, row, wide) }
        frame.render_widget(Ratatui::Widgets::Clear.new, Ratatui::Rect.new(x, y, wide, tall))
        rows.each_with_index do |runs, row|
          frame.render_widget(Cells.line(runs), Ratatui::Rect.new(x, y + row, wide, 1))
        end
        @drawn = true
      end

      # What a key does: :close to close the window.
      def key(name, modifiers, typed)
        found = @keys.actions(name, modifiers, @conversation.searching? ? :search : :list)
        return close if found.intersect?(CLOSING)

        searching = @conversation.searching?
        move = found.filter_map { |action| MOVES[action] }.first
        if move && !(searching && typed)
          @view.public_send(*move)
        else
          @conversation.key(searching ? found : found & CONTENT, (typed if searching))
        end
        :handled
      end

      # The pointer selects in the content and turns the wheel; a button that goes
      # down beside it does nothing.
      def mouse(event, now)
        column, row, width, height = @body
        ev_col = event.fetch(:column)
        ev_row = event.fetch(:row)
        action = event.fetch(:action)
        if @dragging_scrollbar
          if action == :up
            @dragging_scrollbar = false
            return Conversation::REDRAW
          elsif action == :drag && (metrics = body_scroll_metrics)
            target = Scrollbar.offset_for_row(row: ev_row - row, total: metrics[0], visible: metrics[1])
            scroll_body_to(target)
            return Conversation::REDRAW
          end
        end
        if action == :down && event[:button] == :left && @scrollbar_col && ev_col == @scrollbar_col &&
           (row...(row + height)).cover?(ev_row) && (metrics = body_scroll_metrics)
          @dragging_scrollbar = true
          target = Scrollbar.offset_for_row(row: ev_row - row, total: metrics[0], visible: metrics[1])
          scroll_body_to(target)
          return Conversation::REDRAW
        end

        at = event.merge(column: ev_col - column, row: ev_row - row)
        inside = (0...width).cover?(at.fetch(:column)) && (0...height).cover?(at.fetch(:row))
        return if %i[down scroll_up scroll_down].include?(action) && !inside
        return if %i[scroll_up scroll_down].include?(action) && !body_scrollable?

        @conversation.mouse(at, now)
      end

      # Pasted text goes into the find box while it is open.
      def paste(text)
        @conversation.paste(text)
      end

      def tick(now) = @conversation.tick(now)

      def due(now) = @conversation.due(now)

      # What is done once the window is gone.
      def closed = nil

      private

      # Whether its rows may be others at a later frame.
      def changes? = false

      def lines_of(rows)
        rows.map do |runs|
          clean = runs.map do |text, style|
            [Picker.line(text), style] #: Cells::run
          end
          Scrollback::Line.new(runs: clean, kind: clean.all? { |text, _| text.empty? } ? :blank : :text)
        end
      end

      # The cells of the widest of +lines+, counted no further than a window goes.
      def widest(lines)
        lines.reduce(0) { |most, line| most >= MAX_WIDTH ? most : Cells.at_least(cells(line.runs), most) }
      end

      # The find box closes before the window does.
      def close
        return :close unless @conversation.searching?

        @conversation.dismiss
        :handled
      end

      # Where the window stands on a screen of this size, and its rows:
      # docked at the bottom so the conversation above stays visible.
      def lay(width, height)
        full = width < NARROW || height < LOW
        wide = width
        inner = Cells.at_least(wide - 2, 0)
        limit = height < CHROME + 4 ? height : CHROME + 4
        most = full ? height : Cells.at_least(height * 4 / 5, limit)
        chrome = most > CHROME ? CHROME : CHROME - 1
        foot = below_rule(inner, Cells.at_least(most - chrome, 0))
        room = Cells.at_least(most - chrome - foot.size, 0)
        across = Cells.at_least(inner, 3)
        fit(across, room)
        body = full ? room : (@needed ||= needed(room))
        tall = Popup.at_most(chrome + body + foot.size, height)
        x = 0
        y = height - tall
        content = body.zero? ? Array.new : @conversation.rows(across, body)
        @top = y
        @tall = tall
        @body = [x + 1, y + 1, inner, body]
        @foot_top = y + 1 + body + (chrome == CHROME ? 1 : 0)
        @foot_height = foot.size
        @scrollbar_col = x + wide - 1
        bar = (metrics = body_scroll_metrics) && Scrollbar.glyphs(total: metrics[0], visible: metrics[1], offset: metrics[2])
        first = @view.shown.first
        above = !body.zero? && first && (first.line.positive? || first.row.positive?)
        below = !body.zero? && !@view.following?
        rows = [
          ruled("╭╮", wide, @title, (" ↑ more " if above)),
          *Array.new(body) { |row| side(content[row] || [], inner, border_right: bar&.fetch(row)) },
          (ruled("├┤", wide, "", (" ↓ more " if below)) if chrome == CHROME),
          *foot.map { |runs| side(runs, inner) },
          side(footer(inner), inner),
          ruled("╰╯", wide)
        ].compact
        [x, y, wide, tall, rows.first(tall)]
      end

      # The width that shows the content, the title and the keys, with the
      # borders.
      def wanted
        title = Cells.sum(@title.grapheme_clusters) + 14
        keys = Cells.sum(hints.fetch(0, "").grapheme_clusters) + 2
        [@widest + 2, title, keys, choices_width].max.to_i + 2
      end

      # Gives the view this size. One that showed its first row goes on doing so.
      def fit(width, height)
        return if @size == [width, height]

        first = @view.shown.first if @size
        top = !@size || (first && first.line.zero? && first.row.zero?)
        @view.resize(width, height)
        @view.top if top
        @size = [width, height]
        @needed = nil
      end

      # The rows the content takes, at most +most+; no more of it is laid out.
      def needed(most)
        rows = 0
        index = 0
        while rows < most && index < @view.size
          rows += @view.height_of(index)
          index += 1
        end
        Popup.at_most(rows, most)
      end

      # What stands between the rule and the keys, in at most +room+ rows.
      def below_rule(_inner, _room) = [] #: Array[Array[Cells::run]]

      def choices_width = 0

      # The keys that work, the fullest way of saying them first.
      def hints
        lines = key_names("tui.select.up", "tui.select.down")
        pages = key_names("tui.altScreen.pageUp", "tui.altScreen.pageDown", joined: "/")
        both = [lines, pages].compact.join(" ")
        close = hint("close", key_names("tui.select.cancel"))
        forms([hint("scroll", (both unless both.empty?)), hint("find", key_names("tui.altScreen.search")), close],
              [hint("scroll", lines), close], [close])
      end

      # The first key of each of +actions+, nil when none has one.
      def key_names(*actions, joined: "")
        names = actions.filter_map { |action| @keys.name_of(action) }
        names.join(joined) unless names.empty?
      end

      def hint(what, names) = ("#{names} #{what}" if names)

      def forms(*forms) = forms.map { |parts| parts.compact.join(" · ") }

      # The row of the keys, in the fullest form that fits.
      def footer(inner)
        room = Cells.at_least(inner - 2, 0)
        all = hints
        text = all.find { |form| Cells.sum(form.grapheme_clusters) <= room } || Cells.fit(all.last.to_s, room)
        [[" ", :text], [text, :dim]]
      end

      # A border row between the two characters of +ends+, with a title on the
      # left and a mark on the right where there is room.
      def ruled(ends, width, title = "", mark = nil)
        room = Cells.at_least(width - 2, 0)
        note = mark && cells([[mark, :note]]) <= room ? mark : ""
        free = room - cells([[note, :note]])
        runs = [[ends[0].to_s, :accent]] #: Array[Cells::run]
        if !title.empty? && free > 4
          shown = Cells.fit(title, free - 4)
          runs.push(["─ ", :accent], [shown, :ruby_strong], [" ", :accent])
          free -= Cells.sum(shown.grapheme_clusters) + 3
        end
        runs.push(["━" * free, :accent], [note, :note], [ends[1].to_s, :accent])
      end

      # A row of the window between its sides, filled so that nothing of what is
      # under it is left.
      def side(runs, inner, border_right: nil)
        fitted = Cells.fit_runs(runs, inner)
        rest = Cells.at_least(inner - cells(fitted), 0)
        right = border_right || ["│", :accent] #: Cells::run
        [["│", :accent], *fitted, [" " * rest, :text], right]
      end

      def cells(runs) = runs.sum { |text, _| Cells.of(text) }

      # A character of two columns that a side of the window would cut in half is
      # blanked or given up whole, so that the cells beside it stay where they
      # are.
      def clear_edges(frame, x, y, wide)
        if x.positive? && two_columns?(frame.cell(x - 1, y))
          frame.render_widget(Ratatui::Span.raw(" "), Ratatui::Rect.new(x - 1, y, 1, 1))
        end
        last = x + wide - 1
        cell = frame.cell(last, y)
        # Its other half, beside the window, keeps the colour of what was there.
        frame.set_cell_style(last + 1, y, cell.style) if cell && two_columns?(cell) && last + 1 < frame.area.width
      end

      def two_columns?(cell) = !cell.nil? && Cells.width(cell.symbol) > 1

      # A window whose text is asked for anew at each frame, so that it says how
      # things stand. It keeps its place when the text changes.
      class Live < Popup
        def initialize(title, source, keys:, effects:, mouse: true)
          @source = source
          @text = source.call
          super(title, Popup.text(@text), keys: keys, effects: effects, mouse: mouse)
        end

        def draw(frame, height)
          text = @source.call
          if text != @text
            @text = text
            show(lines_of(Popup.text(text)))
          end
          super
        end

        private

        def changes? = true

        # Puts +lines+ in place of the rows. A window that showed its first row
        # goes on doing so.
        def show(lines)
          first = @view.shown.first
          top = !first || (first.line.zero? && first.row.zero?)
          @view.update(@block, lines)
          @view.top if top
          @widest = widest(lines)
          @needed = nil
        end
      end

      # A window of what a card says: read a piece at a time while it is busy,
      # and anew when its file changed. It is as wide as a window gets, so that
      # it does not widen as its rows come.
      class Card < Live
        # How long one frame reads.
        SLICE = 0.008
        # The next piece waits this long, so that the keys are looked at.
        PAUSE = 0.001

        def initialize(card, keys:, effects:, mouse: true)
          @card = card
          @read = nil #: Float?
          super(card.title, -> { card.text }, keys: keys, effects: effects, mouse: mouse)
        end

        def tick(now)
          changed = super
          return changed unless @card.busy?

          stop = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SLICE
          Fiber.blocking do
            @card.step
            @card.step while @card.busy? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop
          end
          @read = now
          true
        end

        def due(now)
          return super unless @card.busy?

          read = @read
          read ? read + PAUSE : now
        end

        private

        def wanted = MAX_WIDTH
      end

      # A window that asks for one line, filled with what is there now. Enter
      # saves what is typed, unless nothing is; Esc leaves it.
      class Field < Live
        MARK = "> "
        WIDTH = 60
        # What moves between lines, which one line has none of.
        BETWEEN_LINES = %w[tui.editor.cursorUp tui.editor.cursorDown tui.editor.pageUp tui.editor.pageDown
                           tui.editor.historyPrevious tui.editor.historyNext].freeze

        # Where the cursor was put, once the window is drawn.
        # @dynamic cursor
        attr_reader :cursor

        # The block gets the line that was saved.
        def initialize(title, value, keys:, effects:, mouse: true, &saved)
          @editor = Editor.new(Picker.safe(value))
          @saved = saved
          @value = nil
          @cursor = nil
          @before = ""
          @shown = MARK
          super(title, -> { @shown }, keys: keys, effects: effects, mouse: mouse, &nil)
        end

        def draw(frame, height)
          fit_line(frame.area.width, height)
          super
          place_cursor(frame)
        end

        def key(name, modifiers, typed)
          return :handled unless @drawn

          found = @keys.actions(name, modifiers, :list)
          return :close if found.intersect?(CLOSING)
          return save if found.include?("tui.select.confirm")

          action = found.find do |one|
            one.start_with?("tui.editor.") && Editor::ACTIONS.key?(one) && !BETWEEN_LINES.include?(one)
          end
          if action then @editor.perform(action)
          elsif typed then typed.each_grapheme_cluster { |character| @editor.type(character) }
          end
          :handled
        end

        def mouse(_event, _now) = nil

        def paste(text)
          @editor.insert_paste(Picker.safe(text))
        end

        def closed
          value = @value
          @saved.call(value) if value
        end

        private

        def save
          line = @editor.text.strip
          return :handled if line.empty?

          @value = line
          :close
        end

        # What of the line a window of this width shows: it reaches back from
        # the cursor as far as there is room, and then on.
        def fit_line(width, _height)
          room = Cells.at_least(width - 4 - MARK.size, 1)
          text = @editor.text
          column = @editor.cursor.fetch(1)
          before = text[0, column].to_s.grapheme_clusters
          before.shift while before.any? && Cells.sum(before) >= room
          after = text[column..].to_s.grapheme_clusters
          after.pop while after.any? && Cells.sum(before) + Cells.sum(after) > room
          @before = before.join
          @shown = "#{MARK}#{@before}#{after.join}"
        end

        def place_cursor(frame)
          x, y, _, height = @body
          return if height.zero?

          column = x + 1 + Cells.sum("#{MARK}#{@before}".grapheme_clusters)
          @cursor = [column, y]
          Inline.cursor(frame, column, y)
        end

        def wanted = WIDTH

        def hints
          save = hint("save", key_names("tui.select.confirm"))
          cancel = hint("cancel", key_names("tui.select.cancel"))
          forms([save, cancel], [cancel])
        end
      end

      # A question with a few answers, the safe one chosen at first. Only a key of
      # the user answers it, one pressed once it is on the screen, and it waits
      # without limit.
      class Question < Popup
        # +choices+ are Picker items, +safe+ the value of the one that is chosen
        # at first. The block gets the value of the one taken, or nil when the
        # question was left. With +quits+, the keys that leave the program do so
        # from it.
        def initialize(title, text, choices, safe:, keys:, effects:, mouse: true, quits: false, &answered)
          rows = text.is_a?(Array) ? text : Popup.text(text)
          super(title, rows, keys: keys, effects: effects, mouse: mouse, &nil)
          @quits = quits
          @choices = Picker.question("", choices)
          @choices.select(safe)
          @answered = answered
          @value = nil
        end

        def key(name, modifiers, typed)
          found = @keys.actions(name, modifiers, @conversation.searching? ? :search : :list)
          return :quit if @quits && found.intersect?(%w[app.clear app.exit])
          return :handled unless @drawn
          return super if @conversation.searching?

          if (action = found.find { |one| %w[tui.select.up tui.select.down].include?(one) })
            @choices.perform(action)
          elsif found.include?("tui.select.confirm")
            chosen = @choices.selected or return :handled
            @value = chosen.value
            return :close
          elsif typed && modifiers.empty? && typed.match?(/\A[1-9]\z/) && @choices.type(typed) == :chosen
            @value = @choices.selected&.value
            return :close
          elsif found.intersect?(Conversation::SCROLLING.keys) && !body_scrollable?
            return :scroll_parent
          else
            return super
          end
          :handled
        end

        def mouse(event, now)
          row = event[:row]
          action = event[:action]
          if row && @foot_top && @foot_height&.positive? && row >= @foot_top && row < @foot_top + @foot_height
            if action == :scroll_up
              @choices.perform("tui.select.up")
              return Conversation::REDRAW
            elsif action == :scroll_down
              @choices.perform("tui.select.down")
              return Conversation::REDRAW
            elsif action == :down && event[:button] == :left
              if @choices.click_row(row - @foot_top) == :chosen
                @value = @choices.selected&.value
                return :close
              end
            end
            return nil
          end

          super
        end

        def closed = @answered.call(@value)

        private

        def below_rule(inner, room)
          @choices.resize(Cells.at_least(inner - 1, 1), Popup.at_most(@choices.items.size + 1, room))
          @choices.rows.map do |runs|
            [[" ", :text], *runs] #: Array[Cells::run]
          end
        end

        def choices_width
          @choices.items.map { |item| cells([[item.title, :text], [item.description, :dim]]) + 16 }.max.to_i
        end

        def hints
          move = hint("choose", key_names("tui.select.up", "tui.select.down"))
          confirm = hint("confirm", key_names("tui.select.confirm"))
          cancel = hint("cancel", key_names("tui.select.cancel"))
          forms([move, confirm, cancel], [confirm, cancel], [cancel])
        end
      end
    end

    class App
      # Shows +text+ in a window over the conversation; it adds nothing to it.
      # What gives the text is asked again at each frame.
      def open_popup(title, text)
        return push_popup(Popup::Live.new(title, text, **popup_parts)) if text.is_a?(Proc)

        push_popup(Popup.new(title, Popup.text(text), **popup_parts))
      end

      # Shows what +card+ says in a window, read as it goes.
      def open_card(card) = push_popup(Popup::Card.new(card, **popup_parts))

      # Asks in a window on top of what is open. The block gets the value of the
      # choice taken, or nil when the question was left.
      def ask_popup(title, text, choices, safe:, quits: false, &answered)
        push_popup(Popup::Question.new(title, text, choices, safe: safe, quits: quits, **popup_parts, &answered))
      end

      # Asks for one line in a window, filled with +value+. The block gets the
      # line that was saved.
      def ask_line(title, value, &saved)
        push_popup(Popup::Field.new(title, value, **popup_parts, &saved))
      end

      private

      # The window that gets the keys: the one on top.
      def popup = @popups.last

      def push_popup(window)
        @completion.close
        @popups << window
        changed
      end

      def popup_parts = { keys: @keys, effects: @effects, mouse: @pointer }

      # Every key is the window's while one is open, but the one that suspends.
      def popup_key(name, modifiers)
        @escape.forget
        return suspend_screen if @keys.actions(name, modifiers, :list).include?("app.suspend")

        window = popup or return
        case window.key(name, modifiers, typed_text(name, modifiers))
        when :close
          @popups.pop
          attempt { window.closed }
          popup&.shown_anew
        when :box then typed_below(name, modifiers)
        when :scroll_parent then scroll_parent_conversation(name, modifiers)
        when :quit
          @popups.clear
          quit_from_window
        end
      end

      def scroll_parent_conversation(name, modifiers)
        actions = @keys.actions(name, modifiers, :list) & Conversation::SCROLLING.keys
        return if actions.empty?

        request = (session_view || @conversation).key(actions, nil)
        take(request, nil) if request.is_a?(Conversation::Request)
        changed(typed: true)
      end

      def draw_popups(frame)
        return if @popups.empty?

        # Dock popups in the reserved band above the input box so they push the
        # conversation up instead of overlaying it.
        height = @box_top || frame.area.height
        @popups.each { |window| window.draw(frame, height) }
      end
    end
  end
end

# A window of its own kind: it needs the classes above.
require_relative "approval"
