# frozen_string_literal: true

# The conversation on the screen. What it shows of messages and tool calls
# follows Pi's interactive mode (packages/coding-agent/src/modes/interactive at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require "ratatui"
require_relative "../cli"
require_relative "../llm/message"
require_relative "../key_mask"
require_relative "../modes/print"
require_relative "../skill_call"
require_relative "../claude_markup"
require_relative "diff_view"
require_relative "markdown"
require_relative "scrollback_places"
require_relative "selection"
require_relative "theme"
require_relative "tool_shown"

module TLRuby
  module TUI
    # Whatever Modes::Print.clean removes starts with one of these, and most
    # text has none: looking for them costs far less than cleaning it.
    CONTROLS = "\u0000-\u0008\u000B-\u001F\u007F-\u009F"
    private_constant :CONTROLS

    # What turns the reading direction of the text around it.
    TURNS = /[\u202A-\u202E\u2066-\u2069]/
    # What a terminal draws as nothing, and what turns the direction. The tags
    # of a flag belong to it, and a joiner between two letters or two emoji of
    # beyond ASCII joins them.
    UNSEEN = Regexp.union(
      /\u{1F3F4}[\u{E0020}-\u{E007F}]+/,
      /[\u00AD\u061C\u115F\u1160\u180E\u200B\u200E\u200F\u2028-\u202E\u2060-\u2064\u2066-\u206F]/,
      /[\u3164\uFEFF\uFFA0\uFFF9-\uFFFB\u{E0000}-\u{E007F}]/,
      /(?<![^\p{ASCII}\p{Space}])[\u200C\u200D]/,
      /[\u200C\u200D](?![^\p{ASCII}\p{Space}])/
    )
    # Every match of UNSEEN has one of these. Most text has none, and looking
    # for them alone costs a third of a search that looks around as well.
    UNSEEN_MARKS = /[\u00AD\u061C\u115F\u1160\u180E\u200B-\u200F\u2028-\u202E\u2060-\u2064\u2066-\u206F\u3164\uFEFF\uFFA0\uFFF9-\uFFFB\u{E0000}-\u{E007F}]/
    # What .prose takes out or makes a space.
    TURN_MARKS = "\u2028-\u202E\u2066-\u2069"
    private_constant :UNSEEN_MARKS, :TURN_MARKS

    # Text from the model, tools, file names and errors, with nothing left in it
    # that a terminal obeys. For what is kept or sent: nothing else changes.
    def self.safe(text)
      text = CLI.text(text)
      text = Modes::Print.clean(text) unless text.count(CONTROLS).zero?
      text.gsub("\t", "   ")
    end

    # As .safe, for the screen, where a name or a command must not look like
    # another: what would not be seen is shown by its number, such as <U+202E>.
    def self.clean(text)
      said = safe(text)
      return said if said.ascii_only? || !said.match?(UNSEEN_MARKS)

      said.gsub(UNSEEN) { |found| found.start_with?("\u{1F3F4}") ? found : format("<U+%04X>", found.ord) }
    end

    # As .safe, for the words of an answer and of the user on the screen: they
    # keep their direction.
    def self.prose(text)
      said = safe(text)
      return said if said.ascii_only? || said.count(TURN_MARKS).zero?

      said.gsub(TURNS, "").tr("\u2028\u2029", "  ")
    end

    # +text+ with each control character but a line break and a tab shown by its
    # number: what such a character starts could hide what stands after it.
    def self.numbered(text)
      text.gsub("\r\n", "\n").gsub(/[[:cntrl:]&&[^\n\t]]/) { |found| format("<U+%04X>", found.ord) }
    end

    # For a row that has to stay short: what .safe would leave out without a
    # word, a whole terminal sequence or one character, leaves the number of its
    # first character, with "…" where more went with it.
    def self.marked(text)
      text.gsub("\r\n", "\n").gsub(Modes::Print::CONTROL) do |found|
        format(found.size > 1 ? "<U+%04X…>" : "<U+%04X>", found.ord)
      end
    end

    # Widths as ratatui counts them, and wrapping by them.
    module Cells
      # Standalone variation selectors (U+FE0E/U+FE0F) outside ZWJ or keycap
      # sequences make Ratatui's unicode-width (2) disagree with terminal
      # emulators (1) on symbols like ⚙️/🛠️/⚠️, leaving un-erased ghost cells.
      UNSAFE_VS = /[\uFE0E\uFE0F](?![\u200D\u20E3])/

      # Symbols that are a grapheme cluster of their own beside any other
      # character this table or .simple_codepoint_width knows, by their cells.
      SYMBOL_WIDTHS = {
        1 => [0xA0..0xAC, 0xAE..0x2FF, 0x2010..0x2027, 0x2190..0x2319, 0x2500..0x25FC, 0x25FF..0x2613,
              0x2701..0x2704, 0x2706..0x2709, 0x270C..0x2727, 0x2729..0x274B, 0x2758..0x2794, 0x2798..0x27AF],
        2 => [0x26A1..0x26A1, 0x2705..0x2705, 0x2728..0x2728, 0x274C..0x274C, 0x274E..0x274E, 0x2753..0x2755,
              0x2757..0x2757, 0x2B50..0x2B50, 0x3000..0x3029, 0x3041..0x3096, 0x309B..0x30FF, 0xFF01..0xFF60,
              0x1F300..0x1F320, 0x1F400..0x1F43E, 0x1F442..0x1F4FC, 0x1F4FF..0x1F53D, 0x1F5FB..0x1F64F,
              0x1F680..0x1F6C5, 0x1F90C..0x1F93A, 0x1F947..0x1F9FF, 0x1FA70..0x1FA7C]
      }.flat_map { |cells, ranges| ranges.flat_map { |range| range.map { |cp| [cp, cells] } } }.to_h.freeze

      # Anything but printable ASCII and the characters of three bytes in UTF-8
      # that .simple_codepoint_width gives two cells: Hangul, ideographs, kana.
      NOT_ASCII_OR_WIDE = /[^\x20-\x7E\uAC00-\uD7A3\u3131-\u3163\u3165-\u318E\u4E00-\u9FFF\u3000-\u3029\u3041-\u3096\u309B-\u30FF]/

      @widths = {} #: Hash[String, Integer]
      @text_widths = {} #: Hash[String, Integer]

      def self.terminal_text(text)
        return text if text.ascii_only? || !text.match?(UNSAFE_VS)

        text.gsub(UNSAFE_VS, "")
      end

      # The cells one grapheme cluster takes.
      def self.width(cluster)
        return 1 if cluster.bytesize == 1
        return cluster.length if cluster.ascii_only?

        if cluster.length == 1
          ord = cluster.ord
          return 2 if (ord >= 0xAC00 && ord <= 0xD7A3) || (ord >= 0x4E00 && ord <= 0x9FFF)
          return 1 if ord >= 0x2500 && ord <= 0x257F
        end

        normalized = terminal_text(cluster)
        if normalized.length == 1
          ord = normalized.ord
          return 2 if (ord >= 0xAC00 && ord <= 0xD7A3) || (ord >= 0x4E00 && ord <= 0x9FFF)
        end

        @widths.clear if @widths.size > 10_000
        @widths[normalized] ||= Ratatui::Span.raw(normalized).width
      end

      def self.sum(clusters) = clusters.sum { |cluster| width(cluster) }

      # The cells +text+ takes. Plain ASCII takes one a character, and simple
      # standalone text (Hangul/CJK/ASCII/symbols) is counted via codepoints without
      # allocating per-character strings.
      def self.of(text)
        return text.length if text.ascii_only?

        cached = @text_widths[text]
        return cached if cached

        @text_widths.clear if @text_widths.size > 10_000
        fast = simple_width(text)
        @text_widths[text] = fast || sum(text.grapheme_clusters)
      end

      def self.simple_width(text)
        # One cell for one byte and two for three bytes: no need to look at each.
        return text.length + ((text.bytesize - text.length) / 2) unless text.match?(NOT_ASCII_OR_WIDE)

        total = 0
        text.each_codepoint do |cp|
          w = simple_codepoint_width(cp)
          return nil unless w

          total += w
        end
        total
      end

      # +value+, or +floor+ when it is less.
      def self.at_least(value, floor) = value < floor ? floor : value

      # The ranges of +clusters+, which take +widths+, that are the rows of a
      # column +wide+ cells across, broken after a +blank+ where one is there.
      def self.rows(clusters, widths, wide, blank)
        rows = [] #: Array[Range[Integer]]
        start = used = index = 0
        space = nil #: Integer?
        used_at_space = 0
        size = clusters.size
        while index < size
          cells = widths.fetch(index)
          if used + cells > wide && index > start
            if clusters[index] == blank || !space
              rows << (start...index)
              start = index
              used = 0
            else
              rows << (start...space)
              start = space
              used -= used_at_space
            end
            space = nil
            next
          end
          used += cells
          index += 1
          if clusters[index - 1] == blank
            space = index
            used_at_space = used
          end
        end
        rows << (start...size)
      end

      # Returns the cell width of a single standalone codepoint that cannot
      # form a grapheme cluster with the previous character, or nil to fall back.
      def self.simple_codepoint_width(cp)
        return 1 if cp >= 0x20 && cp <= 0x7E
        return 2 if cp >= 0xAC00 && cp <= 0xD7A3 # Hangul syllables
        return 2 if cp >= 0x3131 && cp <= 0x318E && cp != 0x3164 # Hangul compatibility jamo but the filler
        return 2 if cp >= 0x4E00 && cp <= 0x9FFF # CJK Unified Ideographs

        SYMBOL_WIDTHS[cp]
      end

      # The bytes +cp+ takes in UTF-8.
      def self.codepoint_bytes(cp)
        return 1 if cp <= 0x7F
        return 2 if cp <= 0x7FF

        cp <= 0xFFFF ? 3 : 4
      end

      # Slices +text+ to at most +max_width+ cells without allocating per-character
      # strings when all encountered codepoints are simple standalone chars.
      # Returns [sliced_string, used_width] or nil if grapheme fallback is needed.
      def self.slice_by_width(text, max_width)
        return ["", 0] if max_width <= 0 || text.empty?

        used = 0
        bytes = 0
        cut_bytes = 0
        cut_used = 0
        stopped = false
        text.each_codepoint do |cp|
          w = simple_codepoint_width(cp)
          return nil unless w

          if !stopped && used + w > max_width
            cut_bytes = bytes
            cut_used = used
            stopped = true
            next
          end
          unless stopped
            used += w
            bytes += codepoint_bytes(cp)
          end
        end
        return [text, used] unless stopped

        [text.byteslice(0, cut_bytes).to_s, cut_used]
      end

      # The most of +text+ that fits in +wide+ cells, marked when something is
      # left out.
      def self.fit(text, wide)
        return text if text.bytesize <= wide
        if text.ascii_only?
          return wide.positive? ? "#{text.byteslice(0, wide - 1)}…" : "…"
        end
        return text if of(text) <= wide

        fast = slice_by_width(text, wide - 1)
        return "#{fast.first}…" if fast

        kept = +""
        left = wide - 1
        text.each_grapheme_cluster do |cluster|
          left -= width(cluster)
          break if left.negative?

          kept << cluster
        end
        "#{kept}…"
      end

      # The same of +runs+, each part in its style and the mark in that of the
      # part it follows.
      def self.fit_runs(runs, wide)
        return runs if runs.sum { |text, _| text.bytesize } <= wide
        return runs if runs.sum { |text, _| of(text) } <= wide

        left = wide - 1
        kept = [] #: Array[run]
        last_style = runs.fetch(0).last
        runs.each do |text, style|
          last_style = style
          break if left <= 0

          if text.ascii_only?
            if text.length <= left
              kept << [text, style] unless text.empty?
              left -= text.length
            else
              kept << [text.byteslice(0, left).to_s, style]
              left = 0
              break
            end
          elsif (fast = slice_by_width(text, left))
            part, used = fast
            kept << [part, style] unless part.empty?
            left -= used
            break unless part.equal?(text)
          else
            buf = +""
            text.each_grapheme_cluster do |cluster|
              w = width(cluster)
              if w > left
                left = 0
                break
              end
              buf << cluster
              left -= w
            end
            kept << [buf, style] unless buf.empty?
          end
        end
        tail = kept.last
        kept << ["…", tail ? tail.last : last_style]
      end

      # A line of a diff: what follows its sign and number, the first run, is
      # wrapped so that it goes on under its own start.
      def self.hanging(runs, wide)
        # Clean UTF-8 takes at most one cell per byte. Measure uncertain fits below.
        return [runs] if runs.sum { |text, _| text.bytesize } <= wide

        sign, style = runs.fetch(0)
        across = sum(sign.grapheme_clusters)
        return wrap(runs, wide) if across * 2 >= wide

        wrap(runs.drop(1), wide - across).map.with_index do |row, at|
          [at.zero? ? [sign, style] : [" " * across, :text], *row]
        end
      end

      # One row of the screen from runs of text and their styles, each by name or
      # as it is.
      def self.line(runs)
        Ratatui::Line.new(runs.map { |text, style| Ratatui::Span.styled(terminal_text(text), self.style(style)) })
      end

      def self.style(value)
        return value if value.is_a?(Ratatui::Style)

        name = value #: Symbol
        STYLES.fetch(name)
      end

      GUTTER = (
        [" ", :text] #: run
      ).freeze
      PREVIEW_GUTTER = (
        ["   ", :text] #: run
      ).freeze
      BLANK_ROW = (
        [] #: Array[run]
      ).freeze
      BLANK_ROWS = [BLANK_ROW].freeze #: Array[Array[run]]
      SURFACE_KINDS = %i[code_bg_1 code_bg_2 code_bg_3 code_bg_4 table_head table_even table_odd].freeze #: Array[Symbol]
      TOOL_BG_KINDS = %i[title preview diff output more].freeze #: Array[Symbol]

      # The rows of one line of the conversation +width+ cells across, on a
      # terminal whose background is +background+.
      def self.layout(line, width, background = nil, at: nil)
        inner = at_least(width - 2, 1)
        rows = case line.kind
               when :user, :user_more then return user_rows(line.runs, inner, background, active: false, at: at)
               when :user_active then return user_rows(line.runs, inner, background, active: true, badge: true, at: at)
               when :user_active_more then return user_rows(line.runs, inner, background, active: true, badge: false, at: at)
               when :title then [title_row(line.runs, width)]
               when :preview then [[PREVIEW_GUTTER, *fit_runs(line.runs, at_least(width - 4, 1))]]
               when :diff then hanging(line.runs, inner).map { |row| [GUTTER, *row] }
               when :blank then return BLANK_ROWS
               when :code_bg_1, :code_bg_2, :code_bg_3, :code_bg_4
                 wrap(line.runs, inner, indent: line.indent).map { |row| [GUTTER, *row] }
               when :table_head, :table_even, :table_odd
                 [[GUTTER, *fit_runs(line.runs, inner)]]
               when :table_hint
                 [[GUTTER, *fit_runs(line.runs, inner)]]
               else
                 if table_or_border_row?(line.runs)
                   fitted = fit_runs(line.runs, inner)
                   if line.runs.first&.first.to_s.start_with?("└─") && !fitted.equal?(line.runs) && inner >= 24
                     cue = " ▸ click to expand"
                     head = fit_runs(line.runs, at_least(inner - of(cue), 4))
                     [[GUTTER, *head, [cue, :dim]]]
                   else
                     [[GUTTER, *fitted]]
                   end
                 else
                   wrap(line.runs, inner, indent: line.indent).map { |row| [GUTTER, *row] }
                 end
               end #: Array[Array[Cells::run]]
        if SURFACE_KINDS.include?(line.kind)
          surface = STYLES.key?(line.kind) ? STYLES.fetch(line.kind) : nil
          return rows unless surface&.bg

          return rows.map { |row| fill_inside_bg(row, surface) }
        end
        return rows unless background && TOOL_BG_KINDS.include?(line.kind)

        role = :"tool_#{background}"
        surface = STYLES.key?(role) ? STYLES.fetch(role) : nil
        return rows unless surface&.bg

        rows.map { |row| fill_bg(row, width, surface) }
      end

      def self.table_or_border_row?(runs)
        return false if runs.empty?

        first = runs.first&.first.to_s
        last = runs.last&.first.to_s
        return true if first.start_with?("┌─", "├─", "└─", "╭─", "╰─")
        return true if first.start_with?("│ ") && last.end_with?(" │")

        false
      end

      def self.fill_bg(row, width, surface)
        bg = surface.bg or return row
        fg = surface.fg
        used = sum(row.sum("") { |text, _| text }.grapheme_clusters)
        styled = row.map do |text, role|
          cell = style(role)
          cell = cell.fg(fg) if cell.fg.nil? && fg
          cell = cell.bg(bg) if cell.bg.nil?
          [text, cell] #: Cells::run
        end
        pad = at_least(width - used, 0)
        pad.positive? ? [*styled, [" " * pad, Ratatui::Style.new.bg(bg)]] : styled
      end

      def self.fill_inside_bg(row, surface)
        bg = surface.bg or return row
        fg = surface.fg
        return row if row.empty?

        first_text, first_role = row.fetch(0)
        if first_text == " " && first_role == :text
          lead = [row.fetch(0)] #: Array[Cells::run]
          empty_runs = [] #: Array[Cells::run]
          body = (row[1..] || empty_runs).dup
        else
          lead = [] #: Array[Cells::run]
          body = row.dup
        end
        tail = [] #: Array[Cells::run]

        # Keep outer box-drawing vertical borders ("│") unshaded so stripe
        # backgrounds stay strictly inside the border without half-cell overhang.
        if !body.empty?
          head_text, head_role = body.fetch(0)
          if head_text.start_with?("│")
            lead << ["│", style(head_role)]
            rest = head_text.delete_prefix("│")
            if rest.empty?
              body.shift
            else
              body[0] = [rest, head_role]
            end
          end
        end
        if !body.empty?
          last_text, last_role = body.fetch(-1)
          if last_text.end_with?("│")
            tail << ["│", style(last_role)]
            rest = last_text.delete_suffix("│")
            if rest.empty?
              body.pop
            else
              body[-1] = [rest, last_role]
            end
          end
        end

        styled = body.map do |text, role|
          cell = style(role)
          cell = cell.fg(fg) if cell.fg.nil? && fg
          cell = cell.bg(bg) if cell.bg.nil?
          [text, cell] #: Cells::run
        end
        [*lead, *styled, *tail]
      end

      # A message of the user: a bar beside it, or on a known background a band
      # behind it. Active (processing) user messages get a warm ruby highlight,
      # an orange rail, and a gently blinking gem bullet until the reply ends.
      def self.user_rows(runs, inner, background, active: false, badge: active, at: nil)
        show_gem = active && badge
        fill = background && (active ? :"user_active_#{background}" : :"user_#{background}")
        clock = at || (show_gem ? Process.clock_gettime(Process::CLOCK_MONOTONIC) : 0.0)
        pulse_on = ((clock / 0.7).floor % 2).zero?
        gem_glyph = pulse_on ? "◈" : "◇"
        wrapped = wrap(runs, inner)
        wrapped.each_with_index.map do |row, idx|
          empty_badge = [] #: Array[Cells::run]
          unless fill
            lead = active ? [["▌", :warning]] : [[" ", :text]] #: Array[Cells::run]
            bold_row = row.map { |text, _| [text, :user] } #: Array[Cells::run]
            next [*lead, *bold_row, *(show_gem && idx.zero? ? [["  #{gem_glyph}", :ruby_strong]] : empty_badge)]
          end

          surface = style(fill)
          text_style = surface.add_modifier(:bold)
          bg_color = surface.bg
          lead = if active
                   bar_style = style(:warning)
                   bar_style = bar_style.bg(bg_color) if bg_color
                   [["▌", bar_style]] #: Array[Cells::run]
                 else
                   [[" ", fill]] #: Array[Cells::run]
                 end
          badge_runs = if show_gem && idx.zero?
                         badge_style = style(pulse_on ? :ruby_strong : :ruby)
                         badge_style = badge_style.bg(bg_color) if bg_color
                         [["  #{gem_glyph}", badge_style]] #: Array[Cells::run]
                       else
                         empty_badge
                       end
          used = sum(row.sum("") { |text, _| text }.grapheme_clusters) +
                 badge_runs.sum { |text, _| sum(text.grapheme_clusters) }
          filled = row.map do |text, _|
            [text, text_style] #: Cells::run
          end
          [*lead, [" ", fill], *filled, *badge_runs, [" " * at_least(inner - used, 0), fill]]
        end
      end

      # Narrow/mobile screens place tool status at the end of the row; wide
      # screens move it to the left margin beside the tool name.
      WIDE_TITLE = 80

      # What a tool was called with, placing its status marker on the right on
      # narrow screens and on the left on wide screens.
      def self.title_row(runs, width)
        title, style = runs.fetch(0)
        rest = runs.drop(1)
        if width < WIDE_TITLE || rest.empty?
          room = width - 1 - sum(rest.sum("") { |text, _| text }.grapheme_clusters)
          return [[" ", :text], [fit(title, at_least(room, 1)), style], *rest]
        end

        removed = rest.index { |_, role| role == :removed }
        if removed
          counted = rest[1..removed] || [] #: Array[Cells::run]
          marker = rest[(removed + 2)..] || [] #: Array[Cells::run]
        else
          counted = [] #: Array[Cells::run]
          marker = rest.drop(1) #: Array[Cells::run]
        end
        assembled = marker.empty? ? [[title, style]] : [*marker, [" ", :text], [title, style]] #: Array[Cells::run]
        assembled.push(["  ", :text], *counted) unless counted.empty?
        [[" ", :text], *fit_runs(assembled, at_least(width - 1, 1))]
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
        indent = 0 if indent >= wide / 2
        if runs.size == 1
          single, single_style = runs.fetch(0)
          # What .codepoint_wrap takes has no character of no width, so more
          # characters than cells need no measuring first.
          long = single.length > wide
          return ascii_wrap(single, single_style, wide, indent) if long && single.ascii_only?

          fast = codepoint_wrap(single, single_style, wide, indent) if long || of(single) > wide
          return fast if fast
        end
        return [runs] if !runs.empty? && runs.sum { |text, _| of(text) } <= wide

        styles = [] #: Array[Scrollback::style]
        widths = [] #: Array[Integer]
        # A single run that gets here has a cluster of several characters.
        if runs.size > 1 && (codes = simple_codes(runs, styles, widths))
          return styled_rows(rows(codes, widths, wide - indent, 0x20), codes, styles, 0x20, indent) { |part| part.pack("U*") }
        end

        clusters = [] #: Array[String]
        styles.clear
        runs.each do |text, style|
          text.each_grapheme_cluster do |cluster|
            clusters << cluster
            styles << style
          end
        end
        widths = clusters.map { |cluster| width(cluster) }
        styled_rows(rows(clusters, widths, wide - indent, " "), clusters, styles, " ", indent, &:join)
      end

      # The codepoints of +runs+, with the style and the cells of each put in
      # +styles+ and +widths+; nil when one is not a grapheme cluster by itself.
      def self.simple_codes(runs, styles, widths)
        codes = [] #: Array[Integer]
        runs.each do |text, style|
          text.each_codepoint do |cp|
            cells = simple_codepoint_width(cp) or return
            codes << cp
            styles << style
            widths << cells
          end
        end
        codes
      end

      # The runs of each of +ranges+ of +clusters+, whose text the block makes.
      def self.styled_rows(ranges, clusters, styles, blank, indent)
        ranges.map.with_index do |range, row|
          first = range.begin
          first += 1 while row.positive? && clusters[first] == blank && first < range.end
          made = [] #: Array[run]
          made << [" " * indent, :text] if row.positive? && indent.positive?
          while first < range.end
            style = styles.fetch(first)
            upto = first + 1
            upto += 1 while upto < range.end && styles[upto] == style
            made << [yield(clusters[first...upto].to_a), style]
            first = upto
          end
          made
        end
      end

      def self.ascii_wrap(text, style, wide, indent)
        limit = wide - indent
        len = text.length
        pad = indent.positive? ? " " * indent : nil
        result = [] #: Array[Array[run]]
        start = 0
        row_idx = 0
        while start < len
          start += 1 while row_idx.positive? && start < len && text.getbyte(start) == 32
          break if start >= len

          stop = start + limit
          if stop >= len
            slice = text.byteslice(start, len - start).to_s
            row = row_idx.positive? && pad ? [[pad, :text], [slice, style]] : [[slice, style]] #: Array[run]
            result << row
            break
          end
          space = text.rindex(" ", stop)
          if space && space > start
            cut = space
            next_start = space + 1
          else
            cut = stop
            next_start = stop
          end
          slice = text.byteslice(start, cut - start).to_s
          row = row_idx.positive? && pad ? [[pad, :text], [slice, style]] : [[slice, style]] #: Array[run]
          result << row
          start = next_start
          row_idx += 1
        end
        result.empty? ? [[["", style]]] : result
      end

      def self.codepoint_wrap(text, style, wide, indent)
        limit = wide - indent
        return nil if limit <= 0

        pad = indent.positive? ? " " * indent : nil
        result = [] #: Array[Array[run]]
        start_bytes = 0
        used = 0
        bytes = 0
        space_bytes = nil #: Integer?
        space_after_bytes = 0
        space_used = 0
        row_idx = 0
        text.each_codepoint do |cp|
          w = simple_codepoint_width(cp)
          return nil unless w

          cp_bytes = codepoint_bytes(cp)
          if used + w > limit && bytes > start_bytes
            if cp == 0x20 || !space_bytes
              cut_bytes = bytes
              next_bytes = bytes
              next_used = 0
            else
              cut_bytes = space_bytes
              next_bytes = space_after_bytes
              next_used = used - space_used
            end
            slice = text.byteslice(start_bytes, cut_bytes - start_bytes).to_s
            row = row_idx.positive? && pad ? [[pad, :text], [slice, style]] : [[slice, style]] #: Array[run]
            result << row
            row_idx += 1
            start_bytes = next_bytes
            used = next_used
            space_bytes = nil
            if cp == 0x20
              bytes += cp_bytes
              start_bytes = bytes
              next
            end
          elsif cp == 0x20 && row_idx.positive? && bytes == start_bytes
            bytes += cp_bytes
            start_bytes = bytes
            next
          end
          used += w
          bytes += cp_bytes
          if cp == 0x20 && bytes - cp_bytes > start_bytes
            space_bytes = bytes - cp_bytes
            space_after_bytes = bytes
            space_used = used
          end
        end
        if start_bytes < text.bytesize
          slice = text.byteslice(start_bytes, text.bytesize - start_bytes).to_s
          row = row_idx.positive? && pad ? [[pad, :text], [slice, style]] : [[slice, style]] #: Array[run]
          result << row
        end
        result.empty? ? [[["", style]]] : result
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

        AUTO_FOLD_LINES = 20
        PREVIEW_LINES = 4

        def initialize(kind, page, block, processing: false, began: nil)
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
          @folded = false
          @processing = processing
          @began = began
          @ended = nil #: Float?
          @override = nil #: bool?
          @markdown = Markdown.new
          @table_expanded = false
          @table_width = nil #: Integer?
          @has_table = false
        end

        # @dynamic began, ended
        attr_reader :began, :ended

        def has_table? = @has_table
        def table_expanded? = @table_expanded

        def truncated_table?(width)
          return false unless @has_table && @kind == :assistant

          inner = Cells.at_least(width - 2, 1)
          lines.any? do |line|
            next false unless %i[table_head table_odd table_even].include?(line.kind) ||
                              Cells.table_or_border_row?(line.runs)

            line.runs.sum { |text, _| Cells.of(text) } > inner
          end
        end

        def toggle_table(width)
          return false unless @has_table && @kind == :assistant
          return false unless @table_expanded || truncated_table?(width)

          @table_expanded = !@table_expanded
          @table_width = @table_expanded ? [width - 2, 20].max : nil
          true
        end

        def finish_at(at)
          @ended ||= at if at && @began
        end

        def processing? = @processing

        def settle_processing!
          return false unless @processing

          @processing = false
          true
        end

        def toggle_fold
          @override = folded?
        end

        def clear_override
          @override = nil
        end

        def foldable?
          @kind == :thinking
        end

        def folded?
          return false unless @kind == :thinking

          @override.nil? ? !@page.expanded? : !@override
        end

        # Full or folded lines of this entry, used when toggling Ctrl+O,
        # clicking a foldable block, or replacing a completed stream in-place.
        def lines
          return [] if @text.empty?
          return [Scrollback::Line.new(kind: :blank), folded_thinking] if @kind == :thinking && folded?

          raw = cleaned(@text)
          all = raw.split("\n", -1)
          made = render_document(all, streaming: false)
          if @kind == :thinking && (label = thinking_heading)
            made.unshift(Scrollback::Line.new(runs: [[label, :thinking]], kind: :text))
          end
          [Scrollback::Line.new(kind: :blank), *made]
        end

        # Takes the whole text so far, of which only what is new is read, and
        # returns that. It may end anywhere, also inside a character.
        def update(text)
          added = text.byteslice(@seen, text.bytesize).to_s
          @tail << added.b
          # The end of the message may have drawn all of it as it stays.
          finished = added.empty? && @seen == text.bytesize && @tail.empty? && @complete.zero?
          @seen = text.bytesize
          @text = text
          write unless finished
          added
        end

        # Replaces the streamed block in-place with the finalized full message
        # once the response completes, cleanly aligning tables and fences.
        def finalize(text, ended: nil)
          @ended = ended if ended && @began
          @text = text.to_s
          @seen = @text.bytesize
          @tail.clear
          @complete = 0
          @cut = false
          @markdown = Markdown.new
          return @page.write(self, 0, []) if @text.empty?

          if @kind == :thinking && folded?
            @folded = true
            return if @text.strip.empty?

            @page.write(self, 0, [Scrollback::Line.new(kind: :blank), folded_thinking])
            return
          end

          @folded = false
          @page.write(self, 0, lines)
        end

        # Whether +text+ begins with all that was read, so that the rest of it
        # can be added.
        def continued_by?(text) = !!text && text.byteslice(0, @seen).to_s.b == @text.byteslice(0, @seen).to_s.b

        # Takes all that was written of the block off the screen.
        def clear = @page.write(self, 0, [])

        # How many rows of it are on the screen, at most +count+.
        def showing(count) = @page.showing(self, count)

        private

        # Gives the scrollback the lines that are new and the one with no end.
        def write
          if @kind == :thinking && !@page.expanded?
            @folded = true
            return if @text.strip.empty?

            @page.write(self, 0, [Scrollback::Line.new(kind: :blank), folded_thinking])
            return
          end
          if @folded
            @folded = false
            @page.write(self, 0, lines)
            return
          end

          if @kind == :assistant && streaming_table?
            raw = cleaned(@text)
            all = raw.split("\n", -1)
            made = render_document(all, streaming: true)
            @page.write(self, 0, [Scrollback::Line.new(kind: :blank), *made])
            return
          end

          # The block starts with an empty line, which sets it apart.
          written = @complete.zero? ? 0 : @complete + 1
          made = complete
          rest = [] #: Array[Scrollback::Line]
          rest << line(cleaned(@tail), @markdown.dup) unless @tail.empty?
          return if written.zero? && made.empty? && rest.empty?

          made.unshift(Scrollback::Line.new(kind: :blank)) if written.zero?
          @page.write(self, written, made + rest)
        end

        def thinking_heading
          began = @began
          return nil unless began

          if (ended = @ended)
            duration = Effects.format_duration(ended - began, precise: true)
            "◇Thought for #{duration}"
          elsif (now = @page.at)
            duration = Effects.format_duration(now - began, precise: false)
            "◇Thinking #{duration}…"
          end
        end

        def folded_thinking
          rows = cleaned(@text).split("\n").map(&:strip).reject(&:empty?)
          count = [rows.size, 1].max
          unit = count == 1 ? "line" : "lines"
          snippet = rows.first.to_s
          preview = snippet.empty? ? "" : " · #{Cells.fit(snippet, 48)}"
          hint = @page.expand_hint ? " · #{@page.expand_hint}" : ""
          heading = thinking_heading || "◇Thought"
          Scrollback::Line.new(
            runs: [[heading, :thinking], [" (#{count} #{unit}#{hint})#{preview}", :dim]],
            kind: :text
          )
        end

        # The lines that have their end by now.
        def complete
          made = [] #: Array[Scrollback::Line]
          while (cut = line_end)
            piece = @tail.slice!(0, cut).to_s
            made << line(cleaned(piece).chomp, @markdown)
            @cut = !piece.end_with?("\n")
            @complete += 1
          end
          made
        end

        # What someone says keeps its direction; a note of tlruby's names files
        # and commands, which must read as they are.
        def cleaned(source)
          %i[assistant thinking user].include?(@kind) ? TUI.prose(source) : TUI.clean(source)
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

        def streaming_table?
          @text.include?("|") && @text.match?(/^\s*\|/)
        end

        def render_document(source_lines, streaming:)
          if @kind == :user
            joined_user = ClaudeMarkup.strip(source_lines.join("\n"))
            joined_user = source_lines.join("\n") if joined_user.strip.empty? && source_lines.any? { |l| !l.strip.empty? }
            cleaned_lines = joined_user.strip.split("\n", -1).map(&:rstrip)
            return cleaned_lines.map.with_index do |piece, idx|
              line_kind = @processing ? (idx.zero? ? :user_active : :user_active_more) : :user
              Scrollback::Line.new(runs: [[piece, :user]], kind: line_kind)
            end
          end

          if @kind == :assistant
            joined = ClaudeMarkup.strip(source_lines.join("\n"))
            source_lines = joined.split("\n", -1) unless joined == source_lines.join("\n")
          end

          if %i[assistant thinking].include?(@kind)
            in_fence = false
            blanks = 0
            normalized = [] #: Array[String]
            source_lines.each do |raw|
              line = raw.rstrip
              if line.lstrip.start_with?("```", "~~~")
                in_fence = !in_fence
                blanks = 0
                normalized << line
              elsif !in_fence && line.empty?
                blanks += 1
                normalized << "" if blanks <= 1
              else
                blanks = 0
                normalized << line
              end
            end
            normalized.pop while normalized.last == ""
            source_lines = normalized

            in_code = false
            code_idx = 0
            in_table = false
            table_data_idx = 0
            max_w = @kind == :assistant && @table_expanded && !streaming ? (@table_width || [@page.width - 2, 20].max) : nil
            Markdown.render_lines(source_lines, streaming: streaming, table_max_width: max_w).map do |runs, indent|
              styled = if @kind == :thinking
                         runs.map { |t, _| [t, :thinking] } #: Array[Cells::run]
                       else
                         runs
                       end
              first = runs.first&.first.to_s
              last = runs.last&.first.to_s
              line_kind = :text
              if @kind == :assistant
                if first.start_with?("  ▾ expanded table")
                  line_kind = :table_hint
                  @has_table = true
                elsif first.start_with?("╭─")
                  in_code = true
                  code_idx = 0
                elsif in_code && first.start_with?("╰─")
                  in_code = false
                elsif in_code
                  line_kind = :"code_bg_#{(code_idx % 4) + 1}"
                  code_idx += 1
                elsif first.start_with?("┌─")
                  in_table = true
                  @has_table = true
                  table_data_idx = 0
                elsif in_table && first.start_with?("└─")
                  in_table = false
                elsif in_table && first.start_with?("├─")
                  line_kind = :text
                elsif in_table && first.start_with?("│ ") && last.end_with?(" │")
                  line_kind = if table_data_idx.zero?
                                :table_head
                              else
                                table_data_idx.odd? ? :table_odd : :table_even
                              end
                  table_data_idx += 1
                end
              end
              Scrollback::Line.new(runs: styled, kind: line_kind, indent: indent)
            end
          else
            source_lines.map { |piece| Scrollback::Line.new(runs: [[piece, @kind]], kind: :text) }
          end
        end

        # One line of +source+. A piece of a line that was cut says so, so that
        # copied text is not broken there.
        def line(source, markdown)
          if @kind == :user
            line_kind = if @processing
                          @complete.zero? && !@cut ? :user_active : :user_active_more
                        else
                          @cut ? :user_more : :user
                        end
            return Scrollback::Line.new(runs: [[source, :user]], kind: line_kind)
          end

          plain = [[source, @kind]] #: Array[Cells::run]
          runs, indent = if %i[assistant thinking].include?(@kind)
                           markdown.line(source, continued: @cut)
                         else
                           [plain, 0]
                         end
          if @kind == :thinking
            runs = runs.map do |text, _|
              [text, :thinking] #: Cells::run
            end
          end
          Scrollback::Line.new(runs: runs, kind: @cut ? :more : :text, indent: indent)
        end
      end

      # A skill that was called: one line, or all of its text while tool output
      # is shown in full.
      class Called < Said
        # @dynamic call, override
        attr_reader :call, :override

        def initialize(call, page, block)
          super(:user, page, block)
          @call = call
          @override = nil #: bool?
        end

        def name = @call.name
        def rest = @call.rest
        def foldable? = true

        def toggle_fold
          @override = !opened?
        end

        def clear_override
          @override = nil
        end

        def opened? = @override.nil? ? @page.expanded? : @override == true

        def lines
          [Scrollback::Line.new(kind: :blank), *(opened? ? opened : [folded])]
        end

        private

        def label_runs(chevron)
          runs = [[chevron, :dim], ["[skill] ", :accent_strong], [TUI.clean(@call.name), :text]] #: Array[Cells::run]
          if (rest = @call.rest) && !rest.empty?
            runs << [" #{TUI.clean(rest)}", :user]
          end
          runs
        end

        def folded
          hint = @page.expand_hint
          runs = label_runs("▸ ")
          runs << [" (#{hint})", :dim] if hint
          Scrollback::Line.new(runs: runs, kind: :output)
        end

        def opened
          markdown = Markdown.new
          source = @call.content.split("\n")
          said = source.first(Tool::WHOLE_LINES).flat_map { |line| read(TUI.clean(line), markdown) }
          hidden = source.size - Tool::WHOLE_LINES
          said << Scrollback::Line.new(runs: [["  ... (#{hidden} more lines)", :dim]], kind: :output) if hidden.positive?
          [Scrollback::Line.new(runs: label_runs("▾ "), kind: :output), *said]
        end

        # One line of the skill's text, a very long one in pieces.
        def read(line, markdown)
          pieces = line.scan(Tool::PIECE)
          pieces = [""] if pieces.empty?
          pieces.map.with_index do |piece, at|
            runs, indent = markdown.line(piece.to_s, continued: at.positive?)
            Scrollback::Line.new(runs: [["  ", :text], *runs], kind: at.zero? ? :output : :more, indent: indent + 2)
          end
        end
      end

      # A tool call: what it does, how it stands and a part of what it said.
      class Tool
        SHOWN_LINES = 5
        SHOWN_DIFF_LINES = 10
        # The tools whose result tells what they changed in a file.
        CHANGING = %w[edit write].freeze
        # What a view of everything keeps of one output, how long a piece of a
        # line is wrapped at once, and the length of a call that a row may cut.
        WHOLE_LINES = 10_000
        PIECE = /.{1,2000}/m
        PIECE_LENGTH = 2000
        ROW_CALL = 60

        # @dynamic block, block=, name, override
        attr_accessor :block
        attr_reader :name, :override

        # +began+ is when the call was seen to start, nil for one that is read
        # from a saved conversation. With +whole+, all of the output is shown.
        def initialize(name, arguments, page, effects, block, began: nil, whole: false, depth: 0)
          @whole = whole
          @name = name
          @arguments = arguments
          @page = page
          @effects = effects
          @block = block
          @began = began
          @ended = nil #: Float?
          @depth = depth.to_i
          @override = nil #: bool?
          @state = :running
          # What the tool said, and how many lines its diff adds and removes.
          @result = nil #: Tools::Result?
          @counts = nil #: [Integer, Integer]?
          # The output as it was last shown in full, and its lines: more of it
          # comes many times a second, after what is there already.
          @whole_output = nil #: [Array[Cells::run], Array[Scrollback::Line]]?
        end

        # +result+ is what the tool said so far.
        def show(result)
          @result = result
          @page.write(self, 0, lines)
        end

        def finish(result, failed, ended: nil)
          @state = failed ? :failed : :done
          @ended = ended
          show(result)
          @page.finished(self, result)
        end

        def toggle_fold
          @override = !all?
        end

        def clear_override
          @override = nil
        end

        def foldable? = true

        # What is kept is still; the row that says how the call stands is made
        # anew while it moves.
        def lines
          rows = change
          # The row over the output counts the lines, so they are counted first.
          @counts = rows && DiffView.counts(rows)
          if collapsed?
            return [Scrollback::Line.new(kind: :blank), header(nil), *plugin_lines]
          end

          said = rows ? diff_lines(rows) : output_lines
          call = all? ? whole_call : [] #: Array[Scrollback::Line]
          [Scrollback::Line.new(kind: :blank), header(nil), *call, *said, *plugin_lines]
        end

        # The line that says what is called and how it stands at +at+.
        def header(at)
          theme = Theme.current
          # A mark of the theme is kept by its role, to change with it; a
          # plugin's own colour is kept as it is.
          roles = { theme.fetch(:bullet_done) => :bullet_done, theme.fetch(:"word_#{@state}") => :"word_#{@state}",
                    theme.fetch(:"mark_#{@state}") => :"mark_#{@state}" }
          marker = @effects.marker(@state, at: at, began: @began, ended: @ended, tool: shown_to_plugins).map do |span|
            style = span.style || STYLES.fetch(:text)
            [span.content, roles.fetch(style, style)] #: Cells::run
          end
          elapsed = elapsed_run(at)
          if %w[edit write ptc].include?(@name)
            display_name = @name == "ptc" ? "code" : @name
            label_text = case @name
                         when "edit", "write" then @arguments["path"].to_s
                         when "ptc" then @arguments["code"].to_s.lines.first.to_s.strip
                         else title
                         end
            chevron = collapsed? ? "▸ " : (@override == true ? "▾ " : "")
            badge_role = @state == :failed ? :word_failed : :word_running
            badge_runs = if @state == :running
                           marker
                         else
                           bullet = @state == :failed ? :bullet_failed : :bullet_edited
                           [["◆", bullet], [" ", badge_role], [display_name, badge_role]] #: Array[Cells::run]
                         end
            label = "#{chevron}#{label_text}"
            runs = [[label, @state == :failed ? :error : :text], ["  ", :text], *counted, *badge_runs, *elapsed] #: Array[Cells::run]
            return Scrollback::Line.new(runs: runs, kind: :title)
          end
          if @name == "bash"
            chevron = collapsed? ? "▸ " : (@override == true ? "▾ " : "")
            indent = @depth.positive? ? "#{"  " * (@depth - 1)}└─ " : ""
            label = "#{indent}#{chevron}#{title}"
            runs = [[label, @state == :failed ? :error : :text], ["  ", :text], *counted, *marker, *elapsed] #: Array[Cells::run]
            return Scrollback::Line.new(runs: runs, kind: :title)
          end
          title_role = case @state
                       when :running then :warning
                       when :failed then :error
                       else :dim
                       end
          chevron = if @state == :running then ""
                    elsif collapsed? then "▸ "
                    elsif @override == true then "▾ "
                    else ""
                    end
          indent = @depth.positive? ? "  " * (@depth - 1) : ""
          label = "#{indent}  └─ #{chevron}#{title}"
          runs = if @state == :done && collapsed?
                   [[label, :dim], *counted, *elapsed] #: Array[Cells::run]
                 else
                   [[label, title_role], ["  ", :text], *counted, *marker, *elapsed] #: Array[Cells::run]
                 end
          Scrollback::Line.new(runs: runs, kind: :title)
        end

        def elapsed_run(at)
          began = @began
          return [] unless began

          span = if @state == :running
                   at ? at - began : nil
                 elsif (ended = @ended)
                   ended - began
                 end
          return [] unless span
          return [] if @state == :running && span < 1.0
          return [] if @state != :running && span < 0.1

          text = Effects.format_duration(span, precise: @state != :running)
          text ? [[" #{text}", :dim]] : []
        end

        def moving?(at)
          (@effects.moves? && @state == :running && !@began.nil?) || @effects.marker_moves?(@state, at: at, began: @began, ended: @ended)
        end

        # Whether nothing about it will change from +at+ on.
        def still?(at) = @state != :running && !moving?(at)

        def collapsed?
          return false if @override == true || @whole || @page.expanded? || @state == :running
          return true if @override == false
          return false unless @page.auto_fold_tools?
          return false if %w[edit write].include?(@name)

          @page.crowded? && !@page.newest?(self)
        end

        private

        def all? = @override.nil? ? (@whole || @page.expanded?) : (@override == true)

        def counted
          added, removed = @counts
          return [] unless added

          [["+#{added}", :added], [" ", :text], ["-#{removed}", :removed], ["  ", :text]] #: Array[Cells::run]
        end

        # What the screen keeps of the tool's own words: of the screen's and the
        # session's details, not sent to the model. The names are Symbols as the
        # tool gave them and Strings as the session's file holds them.
        def detail(name)
          details = @result&.details
          return unless details.is_a?(Hash)

          found = details[name] || details[name.name]
          found if found.is_a?(String)
        end

        # The rows of the diff of a change that was made, nil when there is none
        # to show.
        def change
          return unless @state == :done && CHANGING.include?(@name)

          diff = detail(:diff)
          return unless diff && !diff.empty?

          # A line at a time: what one line holds must not take the next one away.
          DiffView.numbered(diff.split("\n").map { |line| TUI.clean(line) }.join("\n"))
        end

        def diff_lines(rows)
          shown = rows.first(all? ? WHOLE_LINES : SHOWN_DIFF_LINES)
          lines = shown.flat_map { |row| all? ? whole_row(row) : [cut_row(row)] }
          hidden = rows.size - shown.size
          hidden.positive? ? [*lines, note(hidden)] : lines
        end

        def cut_row(row)
          runs = row.map { |text, role| [text[PIECE].to_s, role] } #: Array[Cells::run]
          Scrollback::Line.new(runs: runs, kind: :preview)
        end

        # One row of a diff in full; a very long one is taken in pieces, without
        # the marks on its words.
        def whole_row(row)
          sign, role = row.fetch(0)
          first = ["  #{sign}", role] #: Cells::run
          said = row.drop(1)
          text = said.map(&:first).join
          return [Scrollback::Line.new(runs: [first, *said], kind: :diff)] if text.length <= PIECE_LENGTH

          head, *rest = text.scan(PIECE)
          [Scrollback::Line.new(runs: [first, [head.to_s, role]], kind: :diff),
           *rest.map { |piece| Scrollback::Line.new(runs: [[piece.to_s, role]], kind: :more, indent: 2) }]
        end

        def note(hidden)
          kind = all? ? :output : :preview
          text = all? ? "  ... (#{hidden} more lines)" : "▸ ... (#{hidden} more lines · click to expand)"
          Scrollback::Line.new(runs: [[text, all? ? :dim : :output]], kind: kind)
        end

        # What the tool said, as lines and the role of each: a diff that a
        # command printed keeps its colours.
        def output_lines
          said = (@result&.content || []).map { |block| block.is_a?(LLM::Text) ? block.text : "[image]" }.join("\n")
          lines = TUI.clean(said.gsub(/\r\n?/, "\n")).rstrip.split("\n")
          roles = @name == "bash" ? DiffView.unified(lines) : [] #: Array[Symbol?]
          why = detail(:noDiff)
          shown = if all?
                    styled = lines.map.with_index { |line, at| [line, roles[at] || :output] } #: Array[Cells::run]
                    grown_lines(styled)
                  else
                    preview(lines, roles)
                  end
          why ? [Scrollback::Line.new(runs: [["  No diff: #{why}", :dim]], kind: :output), *shown] : shown
        end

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
            lines = TUI.clean(TUI.marked(CLI.text(call))).lines(chomp: true)
            lines.size > 1 ? "#{lines.first} …" : lines.first.to_s
          end
        end

        def call
          given = @arguments
          case @name
          when "bash" then "$ #{KeyMask::SHARED.conceal(given["command"].to_s)}"
          when "subagent" then "subagent #{KeyMask::SHARED.conceal(given["assignment"].to_s)}".rstrip
          when "timer" then "timer #{KeyMask::SHARED.conceal(JSON.generate(given, max_nesting: false))}"
          when "read", "write", "edit", "ls" then "#{@name} #{given["path"]}"
          when "grep", "find" then "#{@name} #{given["pattern"]} #{given["path"]}".rstrip
          # A saved call may be nested deeper than JSON writes by default.
          else "#{@name} #{JSON.generate(given, max_nesting: false)}"
          end
        end

        # The whole call, when the row over the output may have cut it or left
        # something of it out. Every control character is there by its number.
        def whole_call
          text = TUI.clean(TUI.numbered(CLI.text(call))).rstrip
          width = @page.view.respond_to?(:width) ? 120 : 120
          fits_header = text == title && !text.include?("\n") && Cells.of(title) + 14 <= [width, ROW_CALL].max.to_i
          return [] if fits_header

          whole_lines(text.split("\n").map { |line| [line, :dim] })
        end

        # #whole_lines of the output, made only from where it differs from the
        # last time while the call runs.
        def grown_lines(styled)
          kept = [] #: Array[Scrollback::Line]
          before, made = @whole_output
          if before && made && made.size == before.size && styled.size <= WHOLE_LINES
            kept = made.first(before.zip(styled).index { |one, other| one != other } || before.size)
          end
          made = kept + whole_lines(styled.drop(kept.size))
          @whole_output = @state == :running ? [styled, made] : nil
          made
        end

        # Every one of +lines+, wrapped on the screen rather than cut. A very
        # long one is taken in pieces, so that no frame has all of it to wrap.
        def whole_lines(lines)
          shown = lines.first(WHOLE_LINES).flat_map do |line, style|
            # Almost every line is one piece, and is not searched for more.
            next first_piece(line, style) if line.length <= PIECE_LENGTH

            first, *rest = line.scan(PIECE)
            [first_piece(first.to_s, style),
             *rest.map { |piece| Scrollback::Line.new(runs: [[piece.to_s, style]], kind: :more, indent: 2) }]
          end
          hidden = lines.size - WHOLE_LINES
          hidden.positive? ? [*shown, note(hidden)] : shown
        end

        def first_piece(text, style) = Scrollback::Line.new(runs: [["  #{text}", style]], kind: :output, indent: 2)

        # As Pi, the end of what a command printed and the start of anything
        # else.
        def preview(lines, roles)
          bash = @name == "bash"
          hidden = lines.size - SHOWN_LINES
          from = bash && hidden.positive? ? hidden : 0
          shown = lines[from, SHOWN_LINES].to_a.map.with_index(from) do |line, at|
            role = roles[at]
            runs = role ? [[line, role]] : highlight_tool_line(line) #: Array[Cells::run]
            Scrollback::Line.new(runs: runs, kind: :preview)
          end
          return shown unless hidden.positive?

          bash ? [note(hidden), *shown] : [*shown, note(hidden)]
        end

        def highlight_tool_line(line)
          case @name
          when "ptc"
            Markdown.highlight_line(line, "ruby")
          when "bash"
            Markdown.highlight_line(line, "bash")
          when "read"
            ext = File.extname(@arguments["path"].to_s).delete_prefix(".")
            if (m = line.match(/\A(\s*\d+[\t:])(.*)\z/))
              [[m[1].to_s, :dim], *Markdown.highlight_line(m[2].to_s, ext)] #: Array[Cells::run]
            else
              Markdown.highlight_line(line, ext)
            end
          when "grep"
            if (m = line.match(/\A([^:\s]+):(\d+):(.*)\z/))
              [[m[1].to_s, :accent], [":", :dim], [m[2].to_s, :warning], [":", :dim],
               *Markdown.highlight_line(m[3].to_s, File.extname(m[1].to_s).delete_prefix("."))] #: Array[Cells::run]
            else
              [[line, :output]]
            end
          when "find", "ls"
            trimmed = line.strip
            if trimmed.end_with?("/")
              [[line, :accent]]
            elsif File.basename(trimmed).start_with?(".")
              [[line, :dim]]
            elsif %w[.rb .py .js .ts .tsx .jsx .rs .go .c .h .json .yml .yaml .toml .sql .sh .md].include?(File.extname(trimmed).downcase)
              [[line, :inline]]
            else
              [[line, :output]]
            end
          else
            [[line, :output]]
          end
        end
      end

      # The room a banner gets when the view is not at the end, which is all.
      BANNER_ROOM = 1000
      CROWDED_BLOCKS = 8
      CROWDED_FOLDABLES = 4
      # Tool names that stay standalone (with dedicated badge & patch rendering)
      # rather than collapsing into the generic "N tools called" summary row.
      STANDALONE_TOOLS = %w[edit write bash ptc].freeze

      TOOL_RUN_COLLAPSE = 2
      SKILL_RUN_COLLAPSE = 2
      ABSORB_HOLD = 0.14
      # The time between two steps of blocks that fold or unfold.
      STEP_SECONDS = 0.03
      # The most blocks that unfold at once, more than a screen shows.
      UNFOLDING = 24
      ABSORB_SECONDS = 0.44
      EXPAND_SECONDS = 0.34

      # The rows of the conversation, for what moves over it, selects and
      # searches in it.
      # @dynamic view
      attr_reader :view

      # The source of the last answer of the model, as a block that gives it.
      # @dynamic last_answer
      attr_reader :last_answer

      # The clock time passed to the most recent #shown call, if any.
      # @dynamic at
      attr_reader :at
      # @dynamic width
      attr_reader :width

      # Whether all of each tool output and called skill is shown.
      def expanded? = @whole || @expanded

      def auto_fold_tools? = @auto_fold_tools

      # Whether the conversation is long enough to auto-fold older tool outputs
      # and lengthy assistant messages by default.
      def crowded? = !@whole && !@expanded && (@kinds.size >= CROWDED_BLOCKS || @foldable.size >= CROWDED_FOLDABLES)

      def open_entry?(entry) = @open.include?(entry)

      def newest?(entry) = @newest.equal?(entry)

      def absorbing? = !@absorb_anims.empty? || !@expand_anims.empty?

      # What a folded skill says of the key that opens it, nil for nothing.
      # @dynamic expand_hint, expand_hint=
      attr_accessor :expand_hint

      # With +whole+, the output of every tool call is shown in full, as for a
      # saved session that is read.
      def initialize(effects, whole: false, auto_fold_tools: true)
        @printed = @offset = 0
        @primary = false
        @whole = whole
        @auto_fold_tools = auto_fold_tools
        @expanded = false
        @expand_hint = nil #: String?
        # The tool calls and skills on the screen, which open and close.
        @foldable = [] #: Array[Tool | Called]
        # The tool calls that are not folded yet because the conversation grew.
        @unfolded = [] #: Array[Tool]
        # The runs of calls that are one row, by their first block, and whether
        # they may be others now.
        @groups = {} #: Hash[Integer, Array[Integer]]
        @regroup = false
        @tables = [] #: Array[Said]
        @width = 80
        @effects = effects
        # The badge of the message being answered blinks, and the banner shines.
        @view = Scrollback.new(method(:layout), look: -> { [Theme.current, @effects.background] },
                                                moving: %i[banner user_active])
        # What may still change, in the order it was added.
        @open = [] #: Array[Said | Tool]
        # The tool calls whose mark may move.
        @moving = [] #: Array[Tool]
        # When the blocks that fold or unfold took their last step.
        @stepped = nil #: Float?
        @absorb_anims = {} #: Hash[Integer, [Float, String, Array[[Integer, Array[Scrollback::Line]]], Integer]]
        @expand_anims = {} #: Hash[Integer, [Float, Array[Scrollback::Line], Array[Scrollback::Line]]]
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
        @shift = nil #: (^(Integer) -> void)?
      end

      # Gives +block+ the number, the kind and the source of everything added
      # from now on that can be copied as a whole.
      def on_source(&block) = @attach = block

      def on_shift(&block) = @shift = block

      # Runs +block+ before anything is added or closed, so that what still
      # waits to be shown of an earlier entry is there first.
      def before_next(&block) = @before_next = block

      # What was added last, or nil; also nil while the view is not at the end.
      def newest = (@newest if @view.following?)

      # Where the conversation stands, for #since.
      def mark = @kinds.size

      # Yield a bounded batch of closed lines, returning true if another
      # frame is needed. Commit the position only after a successful write.
      # A resize may change wrapping; an earlier fold may move global line
      # numbers. Neither changes this block and logical line offset.
      def inline(width, primary, final: false)
        @width = width
        @primary = primary
        return false unless primary

        banner = @banner
        # Keep the animated greeting in place while typing. On exit the
        # commands before a first message are still part of the history.
        return false if banner && !banner.sent? && !final

        left = Scrollback::CHUNK
        while @printed < @view.sealed_blocks
          @view.renew(@printed)
          first = @view.line_of(@printed, 0)
          if first && @kinds[@printed] != :banner
            count = @view.lines_of(@printed)
            while @offset < count
              return true if left.zero?

              yield layout(@view.line(first + @offset), width)
              @offset += 1
              left -= 1
            end
          end
          @printed += 1
          @offset = 0
        end
        false
      end

      # What was added after +mark+, as [kind, text].
      def since(mark) = (mark...@kinds.size).filter_map { |block| read(block) }

      # Puts back what #since gave.
      def add(entries)
        entries.each { |kind, text| said(kind, "#{text}\n") }
      end

      # Starts over, for another conversation.
      def clear
        @printed = @offset = 0
        @view.clear
        @open.clear
        @moving.clear
        @absorb_anims.clear
        @expand_anims.clear
        @foldable.clear
        @unfolded.clear
        @groups = {}
        @regroup = false
        @tables.clear
        @shown = []
        @kinds.clear
        @entries.clear
        @banner = @newest = @last_answer = @active_user = nil
        @active_users = []
      end

      # Puts +banner+ and the line +hint+ where the first entry was, which
      # named the program for a conversation that goes on. Without a banner the
      # line stands there alone.
      def open_with(banner, hint)
        @printed = @offset = 0
        @banner = banner
        keys = Scrollback::Line.new(runs: [[TUI.clean(hint), :dim]])
        opening = banner ? [[Scrollback::Line.new(kind: :banner)], [Scrollback::Line.new(kind: :blank), keys]] : [[keys]]
        later = [*@open, *@foldable, *@tables, @newest].compact.uniq
        @newest = nil if @newest&.block == 0
        @view.replace_first(*opening)
        by = opening.size - 1
        if by.positive?
          later.each { |entry| entry.block += by if entry.block.positive? }
          @shift&.call(by)
        end
        @kinds.unshift(:banner) if banner
        @groups = {}
        @regroup = true
        @entries.clear
      end

      # Opens every tool output and called skill, or closes them again. What is
      # read stays where it is.
      def toggle_expanded
        @expanded = !@expanded
        @groups = {}
        @regroup = true
        @absorb_anims.clear
        @expand_anims.clear
        @foldable.each { |entry| entry.clear_override if entry.respond_to?(:clear_override) }
        foldable = @foldable.to_h { |entry| [entry.block, entry] }
        if @expanded && @effects.moves? && (now_at = @at)
          starts = {} #: Hash[Integer, Array[Scrollback::Line]]
          unfolding(foldable.keys).each do |blk|
            full = foldable.fetch(blk).lines
            next unless full.size > 3

            head = full.first(2)
            body = full.drop(2)
            @expand_anims[blk] = [now_at, head, body]
            starts[blk] = [*head, *body.first(1)]
          end
          @view.replace(foldable) { |block| @expand_anims.key?(block) ? starts.fetch(block) : foldable.fetch(block).lines }
        else
          @view.replace(foldable) { |block| foldable.fetch(block).lines }
        end
        regroup
      end

      # Those of +blocks+ that are seen to unfold: the ones at the end of the
      # screen where it follows the end, or else from its first line on. All
      # others are open at once, and made when they are needed.
      def unfolding(blocks)
        return blocks.last(UNFOLDING) if @view.following?

        top = @view.shown.first&.line.to_i
        at = blocks.bsearch_index { |block| @view.head(block + 1).to_i > top }
        at ? blocks[at, UNFOLDING].to_a : []
      end

      # Toggles one foldable block (tool result, skill call, thinking block,
      # or truncated Markdown table) when clicked with the mouse.
      def toggle_block(block_index, line: nil)
        entry = @foldable.find { |item| item.block == block_index }
        if entry && entry.respond_to?(:toggle_fold) && (!entry.respond_to?(:foldable?) || entry.foldable?)
          return false if line && !foldable_toggle_line?(line, entry)

          @absorb_anims.delete(block_index)
          @expand_anims.delete(block_index)
          entry.toggle_fold
          full = entry.lines
          opening = (entry.is_a?(Tool) && entry.override == true) ||
                    (entry.is_a?(Called) && entry.opened?) ||
                    (entry.is_a?(Said) && !entry.folded?)
          if opening && @effects.moves? && (now_at = @at) && full.size > 3
            head = full.first(2)
            body = full.drop(2)
            @expand_anims[block_index] = [now_at, head, body]
            @view.replace({ block_index => [*head, *body.first(1)] }) { [*head, *body.first(1)] }
          else
            @view.replace({ block_index => entry }) { full }
          end
          @regroup = true
          regroup
          return true
        end

        table_entry = @tables.find { |item| item.block == block_index }
        return false unless table_entry&.has_table?
        return false if line && !table_line?(line, table_entry.table_expanded?)
        return false unless table_entry.toggle_table(@width)

        @view.replace({ block_index => table_entry }) { table_entry.lines }
        true
      end

      def foldable_toggle_line?(line_index, entry)
        collapsed = (entry.is_a?(Tool) && entry.collapsed?) ||
                    (entry.is_a?(Called) && !entry.opened?) ||
                    (entry.is_a?(Said) && entry.folded?)
        return true if collapsed

        target = @view.line(line_index)
        text = target.runs.map(&:first).join
        first = target.runs.first&.first.to_s
        first.start_with?("◆", "◇", "✕", "▸ ", "▾ ") ||
          text.include?("▸ ") ||
          text.include?("▾ ") ||
          text.include?("click to expand") ||
          text.include?("click to collapse") ||
          text.include?("more lines") ||
          (entry.is_a?(Tool) && text.match?(/[◆◇✕]\s+(?:ran|running|failed|ok)\b/))
      end

      def table_line?(line_index, expanded)
        target = @view.line(line_index)
        return true if target.kind == :table_hint

        first = target.runs.first&.first.to_s
        return true if !expanded && first.start_with?("└─")

        text = target.runs.map(&:first).join
        text.include?("click to expand") || text.include?("click to collapse")
      end

      # Auto-folds older completed tools once the conversation grows crowded,
      # each of them once. Assistant messages are never auto-folded or
      # click-collapsed.
      def compact_older_foldables
        return unless @auto_fold_tools && crowded?

        folding, @unfolded = @unfolded.partition { |tool| !tool.equal?(@newest) && !@open.include?(tool) }
        targets = folding.to_h { |tool| [tool.block, tool] }
        # A run that is one row already stays one.
        @groups.each_value { |blocks| blocks.each { |block| targets.delete(block) } } unless targets.empty?
        @view.replace(targets) { |block| targets.fetch(block).lines } unless targets.empty?
      end

      # Draws everything anew. Colours are chosen as the rows are laid out, so
      # only the picture of the banner is kept from before.
      def repaint = @banner&.forget

      # Adds text of +kind+, to which more may be added when it is empty.
      def said(kind, text = "", processing: false, began: nil)
        @before_next&.call
        settle_active_user if kind == :user
        call = SkillCall.read(text.chomp) if kind == :user
        entry = call ? called(call, text) : words(kind, text, processing: processing, began: began)
        if kind == :user && processing && entry.is_a?(Said)
          @active_user = entry
          active = @active_users ||= [] #: Array[Said]
          active << entry
        end
        entry
      end

      def settle_active_user
        empty_said = [] #: Array[Said]
        list = @active_users || empty_said
        active_one = @active_user
        list << active_one if active_one && !list.include?(active_one)
        @active_user = nil
        @active_users = []
        return if list.empty?

        changed_blocks = {} #: Hash[Integer, Said]
        list.each do |entry|
          changed_blocks[entry.block] = entry if entry.settle_processing!
        end
        return if changed_blocks.empty?

        @view.replace(changed_blocks) { |block| changed_blocks.fetch(block).lines }
        min_block = changed_blocks.keys.min
        max_block = changed_blocks.keys.max
        @view.renew(min_block, max_block) if min_block && max_block
      end

      # A line with a button that copies it, such as a command to run.
      def copyable(text)
        entry = said(:note, "#{text}\n")
        attach(entry.block, :tool) { text }
      end

      def tool(name, arguments, began: nil, depth: 0)
        @before_next&.call
        block = @view.append([], open: true)
        entry = Tool.new(name, arguments, self, @effects, block, began: began, whole: @whole, depth: depth)
        @kinds << :tool
        @regroup = true
        @open << entry
        @foldable << entry
        @unfolded << entry
        @moving << entry if began
        @newest = entry
        write(entry, 0, entry.lines)
        entry
      end

      # The lines of +entry+ from +from+ on are these now. What was closed stays.
      def write(entry, from, lines)
        return unless @open.include?(entry)

        # A block parts the calls around it from its first line on.
        @regroup = true if @view.lines_of(entry.block).zero?
        @view.update(entry.block, lines, from: from)
      end

      # +tool+ said its last, +result+.
      def finished(tool, result)
        return unless close(tool)

        attach(tool.block, :tool) { result.content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join("\n") }
        compact_older_foldables
      end

      # The answer of the model has ended: its text does not change any more,
      # and +source+ gives it as it was written.
      def finish_reply(&source)
        @before_next&.call
        settle_active_user
        texts = @open.filter_map { |entry| entry if entry.is_a?(Said) }
        texts.each do |entry|
          entry.finish_at(@at) if entry.kind == :thinking
          close(entry)
        end
        answer = texts.find { |entry| entry.kind == :assistant && @view.lines_of(entry.block).positive? }
        compact_older_foldables
        return unless answer && source

        @last_answer = source
        attach(answer.block, :assistant, &source)
      end

      # Nothing that is open will change any more, but for +going+, the call that
      # goes on beside the run.
      # Finds the first scrollback line of a user message matching +text+
      # (or +from_end_index+ from the newest user message when duplicates exist).
      def user_block_line(text, from_end_index: nil)
        user_blocks = @kinds.each_index.select { |idx| @kinds[idx] == :user }
        return nil if user_blocks.empty?

        needle = text.to_s.strip.lines.first.to_s.strip
        chosen = if from_end_index && from_end_index < user_blocks.size
                   candidate = user_blocks[user_blocks.size - 1 - from_end_index]
                   candidate if candidate && (needle.empty? || read(candidate)&.last.to_s.include?(needle))
                 end
        chosen ||= user_blocks.reverse_each.find { |idx| read(idx)&.last.to_s.include?(needle) } unless needle.empty?
        chosen ||= user_blocks[user_blocks.size - 1 - from_end_index] if from_end_index && from_end_index < user_blocks.size
        return nil unless chosen

        @view.line_of(chosen, 0)
      end

      def settle(going = nil)
        @before_next&.call
        settle_active_user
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
        @width = width
        @at = at
        @height = height
        regroup
        @view.resize(width, height)
        @shown = @view.shown
        if @primary && (@printed.positive? || @offset.positive?)
          @shown = @shown.drop_while { |row| row.line < @view.sealed }
        end
        animate(width, at) if at
        @banner&.forget unless @shown.any? { |row| row.line.zero? }
        @shown
      end

      # How many rows of +entry+ are on the screen, at most +count+.
      def showing(entry, count)
        first = @view.line_of(entry.block, 0) or return 0
        lines = first...(first + @view.lines_of(entry.block))
        @shown.count { |row| lines.cover?(row.line) }.clamp(0, count)
      end

      private

      def words(kind, text, processing: false, began: nil)
        entry = Said.new(kind, self, @view.append([], open: true), processing: processing, began: began)
        @kinds << kind
        @regroup = true
        @open << entry
        @foldable << entry if kind == :thinking
        @tables << entry if kind == :assistant
        @newest = entry
        return entry if text.empty?

        if kind == :user
          cleaned = text.strip.split("\n", -1).map(&:rstrip).join("\n")
          text = cleaned.empty? ? "" : "#{cleaned}\n"
        elsif %i[assistant thinking].include?(kind)
          text = normalize_markdown_whitespace(text)
        end
        return entry if text.empty?

        entry.update(text)
        close(entry)
        attach(entry.block, kind) { text.delete_suffix("\n") } if %i[user assistant].include?(kind)
        entry
      end

      def normalize_markdown_whitespace(text)
        in_fence = false
        blanks = 0
        normalized = [] #: Array[String]
        text.split("\n", -1).each do |raw|
          line = raw.rstrip
          if line.lstrip.start_with?("```", "~~~")
            in_fence = !in_fence
            blanks = 0
            normalized << line
          elsif !in_fence && line.empty?
            blanks += 1
            normalized << "" if blanks <= 1
          else
            blanks = 0
            normalized << line
          end
        end
        normalized.pop while normalized.last == ""
        normalized.empty? ? "" : "#{normalized.join("\n")}\n"
      end

      # A message that began with a skill: its block and any arguments typed
      # with it are kept together as a single folded entry.
      def called(call, text)
        entry = Called.new(call, self, @view.append([], open: true))
        @kinds << :user
        @regroup = true
        @open << entry
        @foldable << entry
        @newest = entry
        write(entry, 0, entry.lines)
        close(entry)
        attach(entry.block, :user) { text.delete_suffix("\n") }
        entry
      end

      def open_block?(block) = @open.any? { |entry| entry.block == block }

      # The entry of +block+, or nil when it has no text.
      def read(block)
        @view.renew(block)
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
        @regroup = true
      end

      # Collapses runs of consecutive closed tool calls, and of called skills,
      # into one row directly in the Scrollback, so that scroll offsets, heights
      # and mouse hit-testing always match the rendered rows. Only runs that
      # became others are made anew.
      def regroup
        return if !@regroup || @whole || @expanded

        @regroup = false
        entries = @foldable.to_h { |entry| [entry.block, entry] }
        runs = [*(tool_runs(entries) if @auto_fold_tools), *skill_runs(entries)]
        groups = runs.to_h { |run| [run.fetch(0).block, run.map(&:block)] }
        return if groups == @groups

        before = @groups
        @groups = groups
        replacements = {} #: Hash[Integer, Array[Scrollback::Line]]
        # What left its run shows itself again.
        (before.values.flatten - groups.values.flatten).each do |block|
          entry = entries[block]
          replacements[block] = entry.lines if entry
        end
        changed = runs.reject { |run| before[run.fetch(0).block] == groups[run.fetch(0).block] }
        changed.each { |run| fold_run(run, replacements) }
        absorb(changed.map { |run| run.filter_map { |entry| entry if entry.is_a?(Tool) } }.reject(&:empty?), replacements)
        @view.replace(replacements) { |block| replacements.fetch(block) } unless replacements.empty?
      end

      # The runs of closed tool calls with nothing to read between them.
      def tool_runs(entries)
        runs = [] #: Array[Array[Tool]]
        run = [] #: Array[Tool]
        @kinds.each_with_index do |kind, block|
          entry = entries[block] if kind == :tool
          if entry.is_a?(Tool) && closed_collapsible_tool?(entry)
            run << entry
          elsif run.any? && !(%i[assistant thinking].include?(kind) && @view.lines_of(block).zero?)
            runs << run
            run = []
          end
        end
        (runs << run).select { |tools| tools.size >= TOOL_RUN_COLLAPSE }
      end

      # The runs of called skills in blocks that follow each other.
      def skill_runs(entries)
        skills = entries.values.filter_map do |entry|
          entry if entry.is_a?(Called) && !@open.include?(entry) && entry.override != true
        end
        skills.slice_when { |one, other| other.block != one.block + 1 }.select { |run| run.size >= SKILL_RUN_COLLAPSE }
      end

      # Puts into +replacements+ the one row +run+ is, and nothing for its rest.
      def fold_run(run, replacements)
        first = run.fetch(0)
        replacements[first.block] =
          if first.is_a?(Tool)
            [Scrollback::Line.new(runs: [["  └─ ▸ ", :dim], [tally(run), :dim]])]
          else
            [Scrollback::Line.new(kind: :blank), Scrollback::Line.new(runs: [["▸ ", :dim], [tally(run), :dim]])]
          end
        run.drop(1).each { |entry| replacements[entry.block] = [] }
      end

      def tally(run)
        counts = run.map(&:name).tally.map { |name, count| count > 1 ? "#{name} ×#{count}" : name }.join(", ")
        "#{run.size} #{run.fetch(0).is_a?(Tool) ? "tools called" : "skills loaded"} (#{counts})"
      end

      # Lets the +runs+ of tool calls that are seen go into their row bit by bit.
      def absorb(runs, replacements)
        now_at = @at
        return unless now_at && @effects.moves? && runs.any?

        by_block = runs.to_h { |run| [run.fetch(0).block, run] }
        unfolding(by_block.keys).each do |block|
          run = by_block.fetch(block)
          body = run.fetch(0).lines.drop(2)
          hidden = [] #: Array[[Integer, Array[Scrollback::Line]]]
          hidden << [block, body] unless body.empty?
          # Of a long run the last ones are enough for the eye: each frame makes
          # all of them anew.
          seen = run.drop(1).last(UNFOLDING)
          seen.each { |tool| hidden << [tool.block, tool.lines] }
          total_lines = hidden.sum { |_, lines| lines.size }
          next unless total_lines.positive?

          summary = tally(run)
          @absorb_anims[block] = [now_at, summary, hidden, total_lines]
          replacements[block] = [Scrollback::Line.new(runs: [["  ┌─ ▾ ", :ruby_strong], [summary, :dim]]), *body]
          seen.each { |tool| replacements[tool.block] = tool.lines }
        end
      end

      def closed_collapsible_tool?(tool)
        !@open.include?(tool) && tool.override != true && !STANDALONE_TOOLS.include?(tool.name)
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
        return @stepped = nil unless absorbing?

        # Each step makes blocks anew, and building those asks for more frames:
        # with a step in every one of them it would never come to an end.
        stepped = @stepped
        return if stepped && (at - stepped).between?(0, STEP_SECONDS * 0.9)

        @stepped = at
        updates = {} #: Hash[Integer, Array[Scrollback::Line]]
        @expand_anims.delete_if do |block, (started_at, head, body)|
          elapsed = at - started_at
          if elapsed >= EXPAND_SECONDS
            updates[block] = [*head, *body]
            true
          else
            raw_t = (elapsed / EXPAND_SECONDS).clamp(0.0, 1.0)
            eased = raw_t * raw_t * (3.0 - (2.0 * raw_t))
            max_keep = body.size > 1 ? body.size - 1 : body.size
            keep = (eased * body.size).ceil.clamp(1, max_keep)
            shown_body = body.first(keep)
            if keep < body.size
              shutter = Scrollback::Line.new(runs: [["  ╰─ ", :dim], ["▾ #{body.size - keep} more", :dim]], kind: :text)
              updates[block] = [*head, *shown_body, shutter]
            else
              updates[block] = [*head, *shown_body]
            end
            false
          end
        end
        @absorb_anims.delete_if do |block, (started_at, summary, hidden, total_lines)|
          elapsed = at - started_at
          if elapsed >= ABSORB_HOLD + ABSORB_SECONDS
            updates[block] = [Scrollback::Line.new(runs: [["  └─ ▸ ", :dim], [summary, :dim]], kind: :text)]
            hidden.each { |h_block, _| updates[h_block] = [] unless h_block == block }
            true
          else
            raw_t = elapsed <= ABSORB_HOLD ? 0.0 : (elapsed - ABSORB_HOLD) / ABSORB_SECONDS
            eased = raw_t * raw_t * (3.0 - (2.0 * raw_t))
            keep = ((1.0 - eased) * total_lines).ceil.clamp(0, total_lines)
            head_glyph = raw_t < 0.5 ? "▾" : "▴"
            head = Scrollback::Line.new(runs: [["  ┌─ #{head_glyph} ", :ruby_strong], [summary, :dim]], kind: :text)
            folded = total_lines - keep
            shutter_label = folded.positive? ? "▴ #{folded} folded" : "┄┄┄"
            shutter = Scrollback::Line.new(runs: [["  ╰─ ", :dim], [shutter_label, :dim]], kind: :text)
            remaining = keep
            first_extra = [] #: Array[Scrollback::Line]
            shutter_placed = false
            hidden.each do |h_block, h_lines|
              slice = if remaining >= h_lines.size
                        remaining -= h_lines.size
                        h_lines
                      elsif remaining.positive?
                        taken = h_lines.first(remaining)
                        remaining = 0
                        taken
                      else
                        [] #: Array[Scrollback::Line]
                      end
              styled_slice = slice.dup
              if !shutter_placed && remaining.zero? && !styled_slice.empty?
                styled_slice << shutter
                shutter_placed = true
              end
              if h_block == block
                first_extra = styled_slice
              else
                updates[h_block] = styled_slice
              end
            end
            updates[block] = [head, *first_extra]
            false
          end
        end
        @view.replace(updates) { |idx| updates.fetch(idx) } unless updates.empty?
        @shown = @view.shown
      end

      def layout(line, width)
        return picture(width) if line.kind == :banner

        Cells.layout(line, width, @effects.background, at: @at)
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
