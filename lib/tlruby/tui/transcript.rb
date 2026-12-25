# frozen_string_literal: true

# The conversation on the screen. What it shows of messages and tool calls
# follows Pi's interactive mode (packages/coding-agent/src/modes/interactive at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require "ratatui"
require_relative "../cli"
require_relative "../llm/message"
require_relative "../modes/print"
require_relative "markdown"
require_relative "scrollback_places"
require_relative "selection"
require_relative "tool_shown"

module TLRuby
  module TUI
    STYLES = {
      text: Ratatui::Style.new,
      # What the user said: filled where the background is known, else bold
      # behind a bar.
      user_dark: Ratatui::Style.new.bg(Ratatui::Color.indexed(238)),
      user_light: Ratatui::Style.new.bg(Ratatui::Color.indexed(254)),
      user: Ratatui::Style.new.add_modifier(:bold),
      user_bar: Ratatui::Style.new.fg(Ratatui::Color.indexed(168)),
      thinking: Ratatui::Style.new.fg(:dark_gray).add_modifier(:italic),
      heading: Ratatui::Style.new.fg(:yellow).add_modifier(:bold),
      bullet: Ratatui::Style.new.fg(:cyan),
      code: Ratatui::Style.new.fg(:green),
      inline: Ratatui::Style.new.fg(:cyan),
      tool: Ratatui::Style.new.add_modifier(:bold),
      output: Ratatui::Style.new.fg(:gray),
      note: Ratatui::Style.new.fg(:yellow),
      dim: Ratatui::Style.new.fg(:dark_gray),
      error: Ratatui::Style.new.fg(:red),
      # In a list: the item chosen, and the letters of it that were typed.
      selected: Ratatui::Style.new.fg(:cyan).add_modifier(:bold),
      match: Ratatui::Style.new.fg(:yellow),
      # What is laid over the conversation.
      marked: Ratatui::Style.new.add_modifier(:reversed),
      found: Ratatui::Style.new.add_modifier(:underlined),
      current: Ratatui::Style.new.add_modifier(:reversed).add_modifier(:bold),
      button: Ratatui::Style.new.fg(:dark_gray),
      copied: Ratatui::Style.new.fg(:green),
      bar: Ratatui::Style.new.add_modifier(:reversed)
    }.freeze

    # Text from the model, tools, file names and errors, with nothing left in it
    # that a terminal obeys.
    def self.clean(text) = Modes::Print.clean(CLI.text(text)).gsub("\t", "   ")

    # Widths as ratatui counts them, and wrapping by them.
    module Cells
      @widths = {} #: Hash[String, Integer]

      # The cells one grapheme cluster takes.
      def self.width(cluster)
        return cluster.length if cluster.ascii_only?

        @widths.clear if @widths.size > 10_000
        @widths[cluster] ||= Ratatui::Span.raw(cluster).width
      end

      def self.sum(clusters) = clusters.sum { |cluster| width(cluster) }

      # +value+, or +floor+ when it is less.
      def self.at_least(value, floor) = value < floor ? floor : value

      # The ranges of +clusters+ that are the rows of a column +wide+ cells
      # across, broken after a space where one is there.
      def self.rows(clusters, wide)
        rows = [] #: Array[Range[Integer]]
        start = used = index = 0
        space = nil #: Integer?
        while index < clusters.size
          cluster = clusters.fetch(index)
          cells = width(cluster)
          if used + cells > wide && index > start
            cut = cluster == " " || !space ? index : space
            rows << (start...cut)
            start = cut
            used = sum(clusters[start...index].to_a)
            space = nil
            next
          end
          used += cells
          index += 1
          space = index if cluster == " "
        end
        rows << (start...clusters.size)
      end

      # The most of +text+ that fits in +wide+ cells, marked when something is
      # left out.
      def self.fit(text, wide)
        clusters = text.grapheme_clusters
        return text if sum(clusters) <= wide

        kept = +""
        left = wide - 1
        clusters.each do |cluster|
          left -= width(cluster)
          break if left.negative?

          kept << cluster
        end
        "#{kept}…"
      end

      # One row of the screen from runs of text and their styles, each by name or
      # as it is.
      def self.line(runs)
        Ratatui::Line.new(runs.map { |text, style| Ratatui::Span.styled(text, self.style(style)) })
      end

      def self.style(value)
        return value if value.is_a?(Ratatui::Style)

        name = value #: Symbol
        STYLES.fetch(name)
      end

      # The rows of one line of the conversation +width+ cells across, on a
      # terminal whose background is +background+.
      def self.layout(line, width, background = nil)
        inner = at_least(width - 2, 1)
        case line.kind
        when :user, :user_more then user_rows(line.runs, inner, background)
        when :title then [title_row(line.runs, width)]
        when :preview
          text, style = line.runs.fetch(0)
          [[["   ", :text], [fit(text, at_least(width - 4, 1)), style]]]
        when :blank then [[]]
        else wrap(line.runs, inner, indent: line.indent).map { |row| [[" ", :text], *row] }
        end
      end

      # A message of the user: a bar beside it, or on a known background a band
      # behind it.
      def self.user_rows(runs, inner, background)
        fill = background && :"user_#{background}"
        wrap(runs, inner).map do |row|
          next [["▌", :user_bar], *row] unless fill

          used = sum(row.sum("") { |text, _| text }.grapheme_clusters)
          filled = row.map do |text, _|
            [text, fill] #: Cells::run
          end
          [[" ", fill], *filled, [" " * at_least(inner - used + 1, 0), fill]]
        end
      end

      # What a tool was called with, cut so that its mark stays on the row.
      def self.title_row(runs, width)
        title, style = runs.fetch(0)
        rest = runs.drop(1)
        room = width - 1 - sum(rest.sum("") { |text, _| text }.grapheme_clusters)
        [[" ", :text], [fit(title, at_least(room, 1)), style], *rest]
      end

      # The part of +runs+ in the columns of +range+. A wide character that lies
      # half outside leaves a space for the half inside.
      def self.cut(runs, range)
        from = range.begin.to_i
        upto = range.end
        column = 0
        runs.filter_map do |text, style|
          part = +""
          text.each_grapheme_cluster do |cluster|
            left = column
            column += width(cluster)
            next if column <= from || (upto && left >= upto)

            whole = left >= from && (!upto || column <= upto)
            part << (whole ? cluster : " " * ((upto && upto < column ? upto : column) - (left > from ? left : from)))
          end
          [part, style] unless part.empty?
        end
      end

      # The rows that +runs+ take in +wide+ cells. What is wrapped is set
      # +indent+ cells in.
      def self.wrap(runs, wide, indent: 0)
        clusters = [] #: Array[String]
        styles = [] #: Array[Scrollback::style]
        runs.each do |text, style|
          text.each_grapheme_cluster do |cluster|
            clusters << cluster
            styles << style
          end
        end
        indent = 0 if indent >= wide / 2
        ranges = rows(clusters, wide - indent)
        ranges.map.with_index do |range, row|
          first = range.begin
          first += 1 while row.positive? && clusters[first] == " " && first < range.end
          made = (first...range.end).chunk_while { |one, two| styles[one] == styles[two] }.map do |chunk|
            [clusters.values_at(*chunk).join, styles.fetch(chunk.fetch(0))] #: run
          end
          made.unshift([" " * indent, :text]) if row.positive? && indent.positive?
          made
        end
      end
    end

    # The conversation: what was said, the tools called and notices, as rows for
    # the screen. The rows are kept in a Scrollback, which compresses what can no
    # longer change; only the rows on the screen are laid out, at every frame.
    class Transcript
      # What the banner is built on: it is no lines of the conversation but a
      # picture, drawn anew for every width and time.
      class Entry
        def initialize = forget

        # Drops what was kept for drawing.
        def forget; end
      end

      # Text being added to one block of the conversation.
      class Said
        # A line longer than this many bytes is cut, so that what has to be
        # wrapped again as it grows stays small.
        LINE_BYTES = 2000

        # The number of its block in the scrollback.
        # @dynamic block, block=, kind
        attr_accessor :block
        attr_reader :kind

        def initialize(kind, page, block)
          @kind = kind
          @page = page
          @block = block
          @tail = +"".b
          @seen = 0
          @text = +""
          # The complete lines written, and whether the last one was cut where
          # it had no end.
          @complete = 0
          @cut = false
          @markdown = Markdown.new
        end

        # Takes the whole text so far, of which only what is new is read, and
        # returns that. It may end anywhere, also inside a character.
        def update(text)
          added = text.byteslice(@seen, text.bytesize).to_s
          @tail << added.b
          @seen = text.bytesize
          @text = text
          write
          added
        end

        # Whether +text+ begins with all that was read, so that the rest of it
        # can be added.
        def continued_by?(text) = !!text && text.byteslice(0, @seen).to_s.b == @text.byteslice(0, @seen).to_s.b

        # Takes all that was written of the block off the screen.
        def clear = @page.write(self, 0, [])

        # The last +count+ rows as they are on the screen.
        def last(_width, count, _at = nil) = @page.rows_of(self, count)

        private

        # Gives the scrollback the lines that are new and the one with no end.
        def write
          # The block starts with an empty line, which sets it apart.
          written = @complete.zero? ? 0 : @complete + 1
          made = complete
          rest = [] #: Array[Scrollback::Line]
          rest << line(TUI.clean(@tail), @markdown.dup) unless @tail.empty?
          return if written.zero? && made.empty? && rest.empty?

          made.unshift(Scrollback::Line.new(kind: :blank)) if written.zero?
          @page.write(self, written, made + rest)
        end

        # The lines that have their end by now.
        def complete
          made = [] #: Array[Scrollback::Line]
          while (cut = line_end)
            piece = @tail.slice!(0, cut).to_s
            made << line(TUI.clean(piece).chomp, @markdown)
            @cut = !piece.end_with?("\n")
            @complete += 1
          end
          made
        end

        # The bytes of the first complete line of the rest.
        def line_end
          newline = @tail.index("\n")
          return newline + 1 if newline && newline < LINE_BYTES
          return unless @tail.bytesize > LINE_BYTES

          space = @tail.rindex(" ", LINE_BYTES - 1)
          return space + 1 if space

          cut = LINE_BYTES
          cut -= 1 while cut > 1 && (@tail.getbyte(cut).to_i & 0xC0) == 0x80
          cut
        end

        # One line of +source+. A piece of a line that was cut says so, so that
        # copied text is not broken there.
        def line(source, markdown)
          return Scrollback::Line.new(runs: [[source, :user]], kind: @cut ? :user_more : :user) if @kind == :user

          plain = [[source, @kind]] #: Array[Cells::run]
          runs, indent = %i[assistant thinking].include?(@kind) ? markdown.line(source) : [plain, 0]
          if @kind == :thinking
            runs = runs.map do |text, _|
              [text, :thinking] #: Cells::run
            end
          end
          Scrollback::Line.new(runs: runs, kind: @cut ? :more : :text, indent: indent)
        end
      end

      # A tool call: what it does, how it stands and a part of what it said.
      class Tool
        SHOWN_LINES = 5
        # What a view of everything keeps of one output, how long a piece of a
        # line is wrapped at once, and the length of a call that a row may cut.
        WHOLE_LINES = 10_000
        PIECE = /.{1,2000}/m
        ROW_CALL = 60

        # @dynamic block, block=
        attr_accessor :block

        # +began+ is when the call was seen to start, nil for one that is read
        # from a saved conversation. With +whole+, all of the output is shown.
        def initialize(name, arguments, page, effects, block, began: nil, whole: false)
          @whole = whole
          @name = name
          @arguments = arguments
          @page = page
          @effects = effects
          @block = block
          @began = began
          @ended = nil #: Float?
          @state = :running
          @output = +""
        end

        # +result+ is what the tool said so far.
        def show(result)
          said = result.content.map { |block| block.is_a?(LLM::Text) ? block.text : "[image]" }.join("\n")
          @output = TUI.clean(said.gsub(/\r\n?/, "\n")).rstrip
          @page.write(self, 0, lines)
        end

        def finish(result, failed, ended: nil)
          @state = failed ? :failed : :done
          @ended = ended
          show(result)
          @page.finished(self, result)
        end

        # What is kept is still; the row that says how the call stands is made
        # anew while it moves.
        def lines
          said = if @whole
                   [*whole_call, *whole_lines(@output.split("\n"), :output)]
                 else
                   preview.map { |line| Scrollback::Line.new(runs: [[line, :output]], kind: :preview) }
                 end
          [Scrollback::Line.new(kind: :blank), header(nil), *said, *plugin_lines]
        end

        # The line that says what is called and how it stands at +at+.
        def header(at)
          marker = @effects.marker(@state, at: at, began: @began, ended: @ended, tool: shown_to_plugins).map do |span|
            [span.content, span.style || STYLES.fetch(:text)] #: Cells::run
          end
          Scrollback::Line.new(runs: [[title, :tool], ["  ", :text], *marker], kind: :title)
        end

        def moving?(at) = @effects.marker_moves?(@state, at: at, began: @began, ended: @ended)

        # Whether nothing about it will change from +at+ on.
        def still?(at) = @state != :running && !moving?(at)

        private

        # The call as plugins are told of it, one for each state, or nil with
        # no plugins to tell.
        def shown_to_plugins
          return unless @effects.plugins

          shown = @shown_to_plugins
          return shown if shown && shown.state == @state

          @shown_to_plugins = ToolShown.new(name: @name, arguments: @arguments, state: @state,
                                            failed: @state == :failed)
        end

        def plugin_lines
          plugins = @effects.plugins
          tool = shown_to_plugins
          return [] unless plugins && tool

          plugins.plugin_rows_under(tool).map { |runs| Scrollback::Line.new(runs: runs, kind: :output) }
        end

        def title
          @title ||= begin
            lines = TUI.clean(call).lines(chomp: true)
            lines.size > 1 ? "#{lines.first} …" : lines.first.to_s
          end
        end

        def call
          given = @arguments
          case @name
          when "bash" then "$ #{given["command"]}"
          when "read", "write", "edit", "ls" then "#{@name} #{given["path"]}"
          when "grep", "find" then "#{@name} #{given["pattern"]} #{given["path"]}".rstrip
          # A saved call may be nested deeper than JSON writes by default.
          else "#{@name} #{JSON.generate(given, max_nesting: false)}"
          end
        end

        # The whole call, when the row over the output may have cut it.
        def whole_call
          text = TUI.clean(call).rstrip
          return [] unless text.include?("\n") || text.length > ROW_CALL

          whole_lines(text.split("\n"), :dim)
        end

        # Every one of +lines+, wrapped on the screen rather than cut. A very
        # long one is taken in pieces, so that no frame has all of it to wrap.
        def whole_lines(lines, style)
          shown = lines.first(WHOLE_LINES).flat_map do |line|
            first, *rest = line.scan(PIECE)
            [Scrollback::Line.new(runs: [["  #{first}", style]], kind: :output, indent: 2),
             *rest.map { |piece| Scrollback::Line.new(runs: [[piece.to_s, style]], kind: :more, indent: 2) }]
          end
          hidden = lines.size - WHOLE_LINES
          return shown unless hidden.positive?

          [*shown, Scrollback::Line.new(runs: [["  ... (#{hidden} more lines)", :dim]], kind: :output)]
        end

        # As Pi, the end of what a command printed and the start of anything
        # else.
        def preview
          lines = @output.split("\n")
          hidden = lines.size - SHOWN_LINES
          return lines unless hidden.positive?

          note = "... (#{hidden} more lines)"
          @name == "bash" ? [note, *lines.last(SHOWN_LINES)] : [*lines.first(SHOWN_LINES), note]
        end
      end

      # The room a banner gets when the view is not at the end, which is all.
      BANNER_ROOM = 1000

      # The rows of the conversation, for what moves over it, selects and
      # searches in it.
      # @dynamic view
      attr_reader :view

      # The source of the last answer of the model, as a block that gives it.
      # @dynamic last_answer
      attr_reader :last_answer

      # With +whole+, the output of every tool call is shown in full, as for a
      # saved session that is read.
      def initialize(effects, whole: false)
        @whole = whole
        @effects = effects
        @view = Scrollback.new(method(:layout))
        # What may still change, in the order it was added.
        @open = [] #: Array[Said | Tool]
        # The tool calls whose mark may move.
        @moving = [] #: Array[Tool]
        @shown = [] #: Array[Scrollback::Shown]
        @height = 24
        @at = nil #: Float?
        @banner = nil #: Logo::Banner?
        # The kind of each block, and the entries read from those that are
        # closed, once entries were asked for.
        @kinds = [] #: Array[Symbol]
        @entries = [] #: Array[entry?]
        @newest = nil #: (Said | Tool)?
        @last_answer = nil #: (^() -> String)?
        @attach = nil #: (^(Integer, Symbol, ^() -> String) -> void)?
      end

      # Gives +block+ the number, the kind and the source of everything added
      # from now on that can be copied as a whole.
      def on_source(&block) = @attach = block

      # Runs +block+ before anything is added or closed, so that what still
      # waits to be shown of an earlier entry is there first.
      def before_next(&block) = @before_next = block

      # What was added last, or nil; also nil while the view is not at the end.
      def newest = (@newest if @view.following?)

      # Where the conversation stands, for #since.
      def mark = @kinds.size

      # What was added after +mark+, as [kind, text].
      def since(mark) = (mark...@kinds.size).filter_map { |block| read(block) }

      # Puts back what #since gave.
      def add(entries)
        entries.each { |kind, text| said(kind, "#{text}\n") }
      end

      # Starts over, for another conversation.
      def clear
        @view.clear
        @open.clear
        @moving.clear
        @shown = []
        @kinds.clear
        @entries.clear
        @banner = @newest = @last_answer = nil
      end

      # Puts +banner+ and the line +hint+ where the first entry was, which
      # named the program for a conversation that has no banner.
      def open_with(banner, hint)
        @banner = banner
        later = [*@open, @newest].compact.uniq
        @newest = nil if @newest&.block == 0
        @view.replace_first([Scrollback::Line.new(kind: :banner)],
                            [Scrollback::Line.new(kind: :blank), Scrollback::Line.new(runs: [[TUI.clean(hint), :dim]])])
        later.each { |entry| entry.block += 1 if entry.block.positive? }
        @kinds.shift
        @kinds.unshift(:banner, :dim)
        @entries.clear
      end

      # Draws everything anew. Colours are chosen as the rows are laid out, so
      # only the picture of the banner is kept from before.
      def repaint = @banner&.forget

      # Adds text of +kind+, to which more may be added when it is empty.
      def said(kind, text = "")
        @before_next&.call
        entry = Said.new(kind, self, @view.append([], open: true))
        @kinds << kind
        @open << entry
        @newest = entry
        return entry if text.empty?

        entry.update(text)
        close(entry)
        attach(entry.block, :user) { text.delete_suffix("\n") } if kind == :user
        entry
      end

      def tool(name, arguments, began: nil)
        @before_next&.call
        block = @view.append([], open: true)
        entry = Tool.new(name, arguments, self, @effects, block, began: began, whole: @whole)
        @kinds << :tool
        @open << entry
        @moving << entry if began
        @newest = entry
        write(entry, 0, entry.lines)
        entry
      end

      # The lines of +entry+ from +from+ on are these now. What was closed stays.
      def write(entry, from, lines)
        @view.update(entry.block, lines, from: from) if @open.include?(entry)
      end

      # +tool+ said its last, +result+.
      def finished(tool, result)
        return unless close(tool)

        attach(tool.block, :tool) { result.content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join("\n") }
      end

      # The answer of the model has ended: its text does not change any more,
      # and +source+ gives it as it was written.
      def finish_reply(&source)
        @before_next&.call
        texts = @open.filter_map { |entry| entry if entry.is_a?(Said) }
        texts.each { |entry| close(entry) }
        answer = texts.find { |entry| entry.kind == :assistant && @view.lines_of(entry.block).positive? }
        return unless answer && source

        @last_answer = source
        attach(answer.block, :assistant, &source)
      end

      # Nothing that is open will change any more, but for +going+, the call that
      # goes on beside the run.
      def settle(going = nil)
        @before_next&.call
        @open.dup.each { |entry| close(entry) unless entry.equal?(going) }
      end

      # What was said, as [kind, text], newest last: the text as it is shown,
      # without the wrapping. Read from the blocks when asked for, and those
      # that are closed only once.
      def entries
        @entries << read(@entries.size) while @entries.size < @kinds.size && !open_block?(@entries.size)
        [*@entries, *(@entries.size...@kinds.size).map { |block| read(block) }].compact
      end

      # The rows on a screen +width+ by +height+ as they look at +at+ seconds.
      def shown(width, height, at: nil)
        @at = at
        @height = height
        @view.resize(width, height)
        @shown = @view.shown
        animate(width, at) if at
        @banner&.forget unless @shown.any? { |row| row.line.zero? }
        @shown
      end

      # The last +count+ rows of +entry+ that are on the screen.
      def rows_of(entry, count)
        first = @view.line_of(entry.block, 0) or return []
        lines = first...(first + @view.lines_of(entry.block))
        @shown.select { |row| lines.cover?(row.line) }.last(count).map { |row| Cells.line(row.runs) }
      end

      private

      def open_block?(block) = @open.any? { |entry| entry.block == block }

      # The entry of +block+, or nil when it has no text.
      def read(block)
        text = +""
        @view.lines_of(block).times do |offset|
          line = @view.line(@view.line_of(block, offset).to_i)
          # A piece of a line that was cut goes on where the last one ended.
          text << "\n" unless text.empty? || Selection::CONTINUED.include?(line.kind)
          text << line.text
        end
        return if text.empty?

        made = [@kinds.fetch(block), text.freeze] #: entry
        made.freeze
      end

      def close(entry)
        return false unless @open.delete(entry)

        @view.close(entry.block)
        true
      end

      def attach(block, kind, &source) = @attach&.call(block, kind, source)

      # Puts the marks that move as they are at +at+ over the ones kept.
      def animate(width, at)
        @moving.each do |tool|
          next unless tool.moving?(at)

          line = @view.line_of(tool.block, 1)
          index = @shown.index { |row| row.line == line && row.row.zero? }
          next unless index

          @shown[index] = @shown.fetch(index).with(runs: Cells.layout(tool.header(at), width).fetch(0))
        end
        @moving.reject! { |tool| tool.still?(at) }
      end

      def layout(line, width)
        return picture(width) if line.kind == :banner

        Cells.layout(line, width, @effects.background)
      end

      # The rows of the banner, in the room that the lines after it leave.
      def picture(width)
        banner = @banner or return []
        room = banner_room
        return [] unless room.positive?

        banner.last(width, room, @at).map do |row|
          row.spans.map do |span|
            [span.content, span.style || STYLES.fetch(:text)] #: Cells::run
          end
        end
      end

      def banner_room
        return BANNER_ROOM unless @view.following?
        # Every line takes a row, so so many lines leave none.
        return 0 if @view.size > @height

        @height - (1...@view.size).sum { |index| @view.height_of(index) }
      end
    end
  end
end
