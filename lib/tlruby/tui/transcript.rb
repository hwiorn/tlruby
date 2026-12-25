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
      match: Ratatui::Style.new.fg(:yellow)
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

      # One row of the screen from runs of text and the names of their styles.
      def self.line(runs)
        Ratatui::Line.new(runs.map { |text, style| Ratatui::Span.styled(text, STYLES.fetch(style)) })
      end

      # The rows that +runs+ take in +wide+ cells. What is wrapped is set
      # +indent+ cells in.
      def self.wrap(runs, wide, indent: 0)
        clusters = [] #: Array[String]
        styles = [] #: Array[Symbol]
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
            [clusters.values_at(*chunk).join, styles.fetch(chunk.fetch(0))] #: [String, Symbol]
          end
          made.unshift([" " * indent, :text]) if row.positive? && indent.positive?
          made
        end
      end
    end

    # The conversation: what was said, the tools called and notices, as rows for
    # the screen. Only what is visible is wrapped, and what is wrapped is kept
    # until it scrolls away.
    class Transcript
      # One thing in the conversation.
      class Entry
        def initialize
          forget
        end

        def forget
          @width = nil
          @rows = [] #: Array[Ratatui::Line]
        end

        # The last +count+ rows when wrapped to +width+, as they look at +at+
        # seconds, or still when +at+ is nil.
        def last(width, count, _at = nil)
          wrap_for(width) unless width == @width
          @rows.last(count)
        end

        private

        def wrap_for(width)
          @width = width
        end
      end

      # Text of one kind, which may still be coming.
      class Said < Entry
        # A line longer than this many bytes is cut, so that what has to be
        # wrapped again as it grows stays small.
        LINE_BYTES = 2000

        def initialize(kind, effects = nil)
          @kind = kind
          @effects = effects
          @lines = [] #: Array[String]
          @tail = +"".b
          @seen = 0
          super()
        end

        # Takes the whole text so far, of which only what is new is read, and
        # returns that. It may end anywhere, also inside a character.
        def update(text)
          added = text.byteslice(@seen, text.bytesize).to_s
          @tail << added.b
          @seen = text.bytesize
          while (cut = line_end)
            @lines << TUI.clean(@tail.slice!(0, cut).to_s).chomp
          end
          @tail_rows = nil
          added
        end

        def forget
          super
          @done = 0
          @tail_rows = nil #: Array[Ratatui::Line]?
        end

        def last(width, count, _at = nil)
          wrap_for(width) unless width == @width
          while @done < @lines.size
            @rows.concat(render(@lines.fetch(@done), @markdown, width))
            @done += 1
          end
          tail = (@tail_rows ||= rest(width))
          head = @rows.size + tail.size > 1 ? @rows : [] #: Array[Ratatui::Line]
          return tail.last(count) if tail.size >= count

          head.last(count - tail.size) + tail
        end

        private

        # The rows of what has no end yet.
        def rest(width)
          return Array.new if @tail.empty?

          render(TUI.clean(@tail), @markdown.dup, width)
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

        def wrap_for(width)
          super
          @markdown = Markdown.new
          # An empty row sets this apart from what came before.
          @rows = [Ratatui::Line.raw("")]
          @done = 0
          @tail_rows = nil
        end

        def render(source, markdown, width)
          inner = Cells.at_least(width - 2, 1)
          return user_rows(source, inner) if @kind == :user

          plain = [[source, @kind]] #: Array[Cells::run]
          runs, indent = %i[assistant thinking].include?(@kind) ? markdown.line(source) : [plain, 0]
          if @kind == :thinking
            runs = runs.map do |text, _|
              [text, :thinking] #: Cells::run
            end
          end
          Cells.wrap(runs, inner, indent: indent).map { |row| Cells.line([[" ", :text], *row]) }
        end

        def user_rows(source, inner)
          background = @effects&.background
          fill = background && :"user_#{background}"
          Cells.wrap([[source, :user]], inner).map do |row|
            next Cells.line([["▌", :user_bar], *row]) unless fill

            used = Cells.sum(row.sum("") { |text, _| text }.grapheme_clusters)
            filled = row.map do |text, _|
              [text, fill] #: Cells::run
            end
            Cells.line([[" ", fill], *filled, [" " * Cells.at_least(inner - used + 1, 0), fill]])
          end
        end
      end

      # A tool call: what it does, how it stands and a part of what it said.
      class Tool < Entry
        SHOWN_LINES = 5

        # +began+ is when the call was seen to start, nil for one that is read
        # from a saved conversation.
        def initialize(name, arguments, effects, began: nil)
          @name = name
          @arguments = arguments
          @effects = effects
          @began = began
          @ended = nil #: Float?
          @state = :running
          @output = +""
          super()
        end

        # +result+ is what the tool said so far.
        def show(result)
          said = result.content.map { |block| block.is_a?(LLM::Text) ? block.text : "[image]" }.join("\n")
          @output = TUI.clean(said.gsub(/\r\n?/, "\n")).rstrip
          forget
        end

        def finish(result, failed, ended: nil)
          @state = failed ? :failed : :done
          @ended = ended
          show(result)
        end

        # What is kept is still; the row that says how the call stands is made
        # anew while it moves.
        def last(width, count, at = nil)
          rows = super(width, count)
          return rows unless at && @effects.marker_moves?(@state, at: at, began: @began, ended: @ended)

          index = rows.size - @rows.size + 1
          rows[index] = header(width, at) unless index.negative?
          rows
        end

        private

        def wrap_for(width)
          super
          @rows = build(width)
        end

        def build(width)
          [Ratatui::Line.raw(""), header(width, nil),
           *preview.map { |line| Cells.line([["   ", :text], [Cells.fit(line, Cells.at_least(width - 4, 1)), :output]]) }]
        end

        def header(width, at)
          head = Cells.fit(title, Cells.at_least(width - @effects.marker_width(@state) - 3, 1))
          marker = @effects.marker(@state, at: at, began: @began, ended: @ended)
          Ratatui::Line.new([Ratatui::Span.styled(" ", STYLES.fetch(:text)),
                             Ratatui::Span.styled(head, STYLES.fetch(:tool)),
                             Ratatui::Span.styled("  ", STYLES.fetch(:text)), *marker])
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
          else "#{@name} #{JSON.generate(given)}"
          end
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

      def initialize(effects)
        @effects = effects
        @entries = [] #: Array[Entry]
        # The first entry that may hold wrapped rows.
        @oldest = 0
      end

      # What was added last, or nil.
      def newest = @entries.last

      # Where the conversation stands, for #since.
      def mark = @entries.size

      # What was added after +mark+.
      def since(mark) = @entries.drop(mark)

      # Starts over, for another conversation.
      def clear
        @entries = []
        @oldest = 0
      end

      # Puts back what #since gave.
      def add(entries) = @entries.concat(entries)

      # Puts +banner+ and the line +hint+ where the first entry was, which
      # named the program for a conversation that has no banner.
      def open_with(banner, hint)
        said = Said.new(:dim, @effects)
        said.update(hint)
        @entries.shift
        @entries.unshift(banner, said)
      end

      # Wraps and colours everything anew.
      def repaint
        @entries.each(&:forget)
        @oldest = 0
      end

      # Adds text of +kind+, to which more may be added.
      def said(kind, text = "")
        entry = Said.new(kind, @effects)
        entry.update(text)
        @entries << entry
        entry
      end

      def tool(name, arguments, began: nil)
        entry = Tool.new(name, arguments, @effects, began: began)
        @entries << entry
        entry
      end

      # The last +height+ rows when wrapped to +width+, as they look at +at+
      # seconds. Scrolling (task 15) starts here.
      def visible(width, height, at: nil)
        rows = [] #: Array[Ratatui::Line]
        index = @entries.size
        while index.positive? && rows.size < height
          index -= 1
          rows.unshift(*@entries.fetch(index).last(width, height - rows.size, at))
        end
        (@oldest...index).each { |old| @entries.fetch(old).forget }
        @oldest = index
        rows
      end
    end
  end
end
