# frozen_string_literal: true

require_relative "diff_view"

module TLRuby
  module TUI
    # The Markdown of an answer, one source line at a time, so that a line is
    # read once while the answer streams. Headings, lists, blockquotes,
    # horizontal rules, code/diff blocks, inline formatting (code, bold, italic,
    # strikethrough, links), and tables are rendered incrementally.
    class Markdown
      # A fence that opens a block marked as a diff.
      DIFF = /\A {0,3}(?:`{3,}|~{3,})[ \t]*(?:diff|patch)(?![[:alnum:]_-])/i
      # A fence: its marks, and what stands after them.
      FENCE = /\A {0,3}(`{3,}|~{3,})(.*)/
      HEADING = /\A(\#{1,6})\s+(.*)/
      ITEM = /\A(\s*)([-*+]|\d{1,9}[.)])\s+(.*)/
      QUOTE = /\A {0,3}>\s?(.*)/
      RULE = /\A {0,3}(?:[-*_][ \t]*){3,}\z/
      TABLE_ROW = /\A\s*\|(.+)\|\s*\z/
      TABLE_SEP = /\A\s*\|(?:\s*:?-{2,}:?\s*\|)+\s*\z/
      INLINE = /(`[^`\n]+`|\*\*(?:(?!\*\*).)+\*\*|__(?:(?!__).)+__|~~(?:(?!~~).)+~~|\*[^*\n]+\*|(?<![A-Za-z0-9_])_[^_\n]+_(?![A-Za-z0-9_])|\[[^\]]+\]\([^)]+\))/
      CODE_TOKEN = /(#[^\n]*|\/\/[^\n]*|"(?:\\.|[^"\n])*"|'(?:\\.|[^'\n])*'|\b(?:def|class|module|end|if|elsif|else|unless|case|when|while|for|in|do|return|yield|require|require_relative|import|export|from|function|const|let|var|fn|pub|struct|enum|impl|match|async|await|try|catch|raise|true|false|nil|null|None|self|this)\b|\b\d+(?:\.\d+)?\b)/

      def initialize
        # The marks that opened the code block that is open.
        @fence = nil #: String?
        @fence_lang = nil #: String?
        # In a block marked as a diff, the role of the last line and what its
        # hunk has still to show. Replaced, never changed, as a copy shares it.
        @diff = nil #: [Symbol?, DiffView::left?]?
        @table_widths = nil #: Array[Integer]?
        @table_rows = 0
      end

      # The runs of +source+, each a text and the name of its style, and how far
      # in what is wrapped goes. +continued+ says that +source+ goes on where the
      # line before was cut.
      def line(source, continued: false)
        if fence?(source)
          reset_table
          @diff = ([nil, nil] if @fence && source.match?(DIFF))
          return [fence_border_runs, 0]
        elsif @diff
          return [[["  #{source}", diff_role(source, continued)]], 2]
        elsif @fence
          return [[["│ ", :code], *code_runs(source)], 2]
        end

        if source.match?(TABLE_SEP)
          return [table_separator_runs(source), 0]
        elsif (row = source.match(TABLE_ROW))
          return [table_row_runs(row[1].to_s), 0]
        end

        reset_table
        if (heading = source.match(HEADING)) then heading_line(heading)
        elsif source.match?(RULE) then [[["─" * 40, :dim]], 0]
        elsif (quote = source.match(QUOTE)) then [[["│ ", :accent], *inline(quote[1].to_s, default: :dim)], 2]
        elsif (item = source.match(ITEM)) then item_line(item)
        else [inline(source), 0]
        end
      end

      private

      def reset_table
        @table_widths = nil
        @table_rows = 0
      end

      def table_cells(inner)
        inner.split("|", -1).map(&:strip)
      end

      def table_separator_runs(source)
        cells = table_cells(source.strip.delete_prefix("|").delete_suffix("|"))
        widths = (@table_widths ||= Array.new(cells.size, 3))
        parts = cells.each_index.map { |i| "─" * (widths[i] || 3) }
        [["├─#{parts.join("─┼─")}─┤", :dim]]
      end

      def table_row_runs(inner)
        cells = table_cells(inner)
        widths = (@table_widths ||= Array.new(cells.size, 0))
        header = @table_rows.zero?
        @table_rows += 1
        style = header ? :heading : :text
        runs = [["│ ", :dim]] #: Array[Cells::run]
        cells.each_with_index do |cell, i|
          cell_runs = inline(cell, default: style)
          visible_w = cell_runs.sum { |t, _| Cells.of(t) }
          target = [widths[i] || 0, visible_w, 3].max || 3
          widths[i] = target
          pad = [target - visible_w, 0].max || 0
          runs.concat(cell_runs)
          runs << [" " * pad, :text] if pad.positive?
          runs << [" │ ", :dim]
        end
        runs[-1] = [" │", :dim]
        runs
      end

      # Whether +source+ opens or closes a code block, which it then does. A
      # block is closed only by marks of the kind that opened it, at least as
      # many and with nothing behind them.
      def fence?(source)
        found = FENCE.match(source) or return false
        marks = found[1].to_s
        open = @fence
        return false if open && !(marks.start_with?(open) && found[2].to_s.strip.empty?)

        if open
          @fence = nil
          @fence_lang = nil
        else
          @fence = marks
          lang = found[2].to_s.strip.split(/\s+/).first.to_s
          @fence_lang = lang.empty? ? nil : lang
        end
        true
      end

      def fence_border_runs
        if @fence
          if @fence_lang
            tail = "─" * [24 - @fence_lang.length, 4].max
            [["╭─ ", :dim], [@fence_lang, :accent], [" #{tail}", :dim]]
          else
            [["╭────────────────────────────", :dim]]
          end
        else
          [["╰────────────────────────────", :dim]]
        end
      end

      def diff_role(source, continued)
        role, left = @diff #: [Symbol?, DiffView::left?]
        role, left = DiffView.fenced(source, left) unless continued
        @diff = [role, left]
        role || :code
      end

      # As Pi, the marks of the first two levels are left out.
      def heading_line(found)
        marks = found[1].to_s
        text = marks.size > 2 ? "#{marks} #{found[2]}" : found[2].to_s
        [inline(text, default: :heading), 0]
      end

      def code_runs(source)
        return [[source, :code]] if source.empty?

        runs = [] #: Array[[String, Symbol]]
        source.split(CODE_TOKEN).reject(&:empty?).each do |part|
          role = if part.start_with?("#", "//")
                   :dim
                 elsif (part.start_with?('"') && part.end_with?('"')) || (part.start_with?("'") && part.end_with?("'"))
                   :note
                 elsif part.match?(/\A\d+(?:\.\d+)?\z/)
                   :bullet
                 elsif part.match?(CODE_TOKEN)
                   :accent
                 else
                   :code
                 end
          runs << [part, role]
        end
        runs.empty? ? [[source, :code]] : runs
      end

      def item_line(found)
        marker = found[2].to_s.match?(/\d/) ? "#{found[2]} " : "- "
        lead = "#{found[1]}#{marker}"
        [[[found[1].to_s, :text], [marker, :bullet], *inline(found[3].to_s)], lead.length]
      end

      def inline(text, default: :text)
        runs = [] #: Array[[String, Symbol]]
        text.split(INLINE).reject(&:empty?).each_with_index do |part, idx|
          if part.start_with?("`") && part.end_with?("`") && part.length >= 2
            runs << [part[1...-1].to_s, :inline]
          elsif (part.start_with?("**") && part.end_with?("**")) || (part.start_with?("__") && part.end_with?("__"))
            runs << [collapse_prose_spaces(part[2...-2].to_s, keep_indent: false), :strong]
          elsif part.start_with?("~~") && part.end_with?("~~")
            runs << [collapse_prose_spaces(part[2...-2].to_s, keep_indent: false), :strike]
          elsif (part.start_with?("*") && part.end_with?("*")) || (part.start_with?("_") && part.end_with?("_"))
            runs << [collapse_prose_spaces(part[1...-1].to_s, keep_indent: false), :italic]
          elsif (m = part.match(/\A\[([^\]]+)\]\(([^)]+)\)\z/))
            runs << [collapse_prose_spaces(m[1].to_s, keep_indent: false), :inline] << [" (#{m[2]})", :dim]
          else
            runs << [collapse_prose_spaces(part, keep_indent: idx.zero?), default]
          end
        end
        runs.empty? ? [[collapse_prose_spaces(text, keep_indent: true), default]] : runs
      end

      # Collapses upstream double-space prose glitches (standard Markdown prose
      # spacing) while preserving leading indentation and all code spans/blocks.
      def collapse_prose_spaces(str, keep_indent:)
        return str unless str.include?("  ")

        if keep_indent
          lead = str[/\A +/].to_s
          rest = str.byteslice(lead.bytesize..).to_s
          "#{lead}#{rest.gsub(/ {2,}/, " ")}"
        else
          str.gsub(/ {2,}/, " ")
        end
      end
    end
  end
end
