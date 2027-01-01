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
      TABLE_PARTIAL_SEP = /\A\s*\|[\s:|-]+\z/
      TABLE_PARTIAL = /\A\s*\|(.*)\z/
      INLINE = /((`{2,})(?:(?!(?<!`)\2(?!`)).)+?\2|`[^`\n]+`|\*\*(?:(?!\*\*).)+\*\*|__(?:(?!__).)+__|~~(?:(?!~~).)+~~|\*[^*\n]+\*|(?<![A-Za-z0-9_])_[^_\n]+_(?![A-Za-z0-9_])|\[[^\]]+\]\([^)]+\))/
      KEYWORDS_BY_LANG = {
        ruby: %w[def class module end if elsif else unless case when while until for in do return yield break next
                 begin rescue ensure raise require require_relative include extend attr_reader attr_writer
                 attr_accessor private protected public self super lambda proc],
        python: %w[def class if elif else for while in return yield break continue try except finally raise with as
                   import from pass lambda async await global nonlocal assert del and or not is self],
        js: %w[function const let var class extends constructor if else switch case default for while do in of return
               break continue try catch finally throw new typeof instanceof import export from async await this super
               interface type enum implements readonly],
        systems: %w[fn pub struct enum impl trait match mod use crate where let mut const static ref if else loop while
                    for in return break continue async await unsafe type func package chan go defer select range
                    switch case default int char void auto template namespace typename virtual override class public
                    private protected],
        shell: %w[if then else elif fi for while do done case esac in function export local readonly unset return exit
                  cd echo printf set source eval exec shift trap test],
        sql: %w[SELECT FROM WHERE INSERT INTO VALUES UPDATE SET DELETE CREATE ALTER DROP TABLE INDEX VIEW JOIN LEFT
                RIGHT INNER OUTER ON GROUP BY ORDER ASC DESC HAVING LIMIT OFFSET AS DISTINCT UNION ALL AND OR NOT IN
                IS NULL CASE WHEN THEN ELSE END],
        generic: %w[def class module end if elsif elif else unless switch case when while for in do return yield
                    require require_relative import export from function const let var fn pub struct enum impl match
                    async await try catch except finally raise throw new cd export echo]
      }.freeze
      BOOLEANS = /\A(?:true|false|nil|null|None|True|False|undefined|NaN|NULL)\z/
      NUMBER = /\A(?:0[xX][0-9a-fA-F_]+|\d+(?:\.\d+)?)\z/
      FLAG = /\A--?[A-Za-z][A-Za-z0-9_-]*\z/
      SHELL_VAR = /\A\$(?:\{[A-Za-z_][A-Za-z0-9_]*\}|[A-Za-z_][A-Za-z0-9_]*|[0-9?*@#$-])\z/
      ASSIGN_VAR = /\A[A-Za-z_][A-Za-z0-9_]*\z/
      SYMBOL_OR_AT = /\A(?::[A-Za-z_][A-Za-z0-9_?!]*|@@?[A-Za-z_][A-Za-z0-9_]*)\z/
      CONSTANT = /\A[A-Z][A-Za-z0-9_]+\z/
      MAX_HIGHLIGHT_CHARS = 2_000
      CODE_SCAN = /(#[^\n]*|\/\/[^\n]*|--[ \t][^\n]*|"(?:\\.|[^"\n])*"|'(?:\\.|[^'\n])*'|`(?:\\.|[^`\n])*`|\$\{[A-Za-z_][A-Za-z0-9_]*\}|\$[A-Za-z_][A-Za-z0-9_]*|\$[0-9?*@#$-]|(?<![A-Za-z0-9_])--?[A-Za-z][A-Za-z0-9_-]*|(?<![A-Za-z0-9_]):[A-Za-z_][A-Za-z0-9_?!]*|@@?[A-Za-z_][A-Za-z0-9_]*|\b[A-Za-z_][A-Za-z0-9_]*(?==)|\b0[xX][0-9a-fA-F_]+\b|\b\d+(?:\.\d+)?\b|\b[A-Za-z_][A-Za-z0-9_]*\b)/

      # Renders a sequence of source lines into [[runs, indent], ...], laying out
      # contiguous Markdown tables with unified column widths, alignments, and
      # crisp box borders. When +streaming+ is true, an in-flight table at the
      # end of +source_lines+ renders progressively (including a partial trailing
      # row) without closing the bottom border until the table completes.
      def self.render_lines(source_lines, streaming: false, table_max_width: nil)
        markdown = new
        out = [] #: Array[[Array[Cells::run], Integer]]
        i = 0
        total = source_lines.size
        while i < total
          src = source_lines[i].to_s
          if !markdown.in_fence? && table_start?(source_lines, i, streaming: streaming)
            block = [] #: Array[String]
            while i < total
              cur = source_lines[i].to_s
              last_line = i == total - 1
              break unless table_member?(cur, streaming: streaming && last_line)

              block << cur
              i += 1
            end
            open_end = streaming && i == total
            out.concat(render_table_block(block, markdown, open_end: open_end, max_width: table_max_width))
          else
            out << markdown.line(src)
            i += 1
          end
        end
        align_code_blocks(out, max_width: table_max_width)
      end

      CODE_PADS = {} #: Hash[Integer, Cells::run]

      def self.align_code_blocks(rows, max_width: nil)
        i = 0
        while i < rows.size
          runs, = rows.fetch(i)
          first_text = runs.first&.first.to_s
          if first_text.start_with?("╭─")
            start_idx = i
            j = i + 1
            while j < rows.size
              j_runs, j_indent = rows.fetch(j)
              j_first = j_runs.first&.first.to_s
              break if j_first.start_with?("╰─")
              break unless j_first == "│ " || j_indent == 2

              j += 1
            end
            has_close = j < rows.size && rows.fetch(j).first.first&.first.to_s.start_with?("╰─")
            end_idx = j - 1
            label = runs[1]&.first || "code"
            content_w = [28, 8 + display_width(label)].max.to_i
            line_widths = {} #: Hash[Integer, Integer]
            (start_idx..end_idx).each do |k|
              w = rows.fetch(k).first.sum { |t, _| display_width(t) }
              line_widths[k] = w
              content_w = w if w > content_w
            end
            cap = max_width ? [max_width - 2, 40].max.to_i : 100
            max_w = [[40, content_w + 8].max.to_i, cap].min.to_i
            top_tail = "─" * [max_w - 4 - display_width(label), 8].max.to_i
            top_runs = [["╭─ ", :dim], [label, :accent], [" #{top_tail}", :dim]] #: Array[Cells::run]
            rows[start_idx] = [top_runs, 0]
            ((start_idx + 1)..end_idx).each do |k|
              line_runs, indent = rows.fetch(k)
              w = line_widths.fetch(k)
              pad = max_w - w
              if pad.positive?
                padded = line_runs.dup
                CODE_PADS.clear if CODE_PADS.size > 256
                pad_run = CODE_PADS[pad]
                unless pad_run
                  pair = [" " * pad, :code] #: Cells::run
                  pad_run = CODE_PADS[pad] = pair.freeze
                end
                padded << pad_run
                rows[k] = [padded, indent]
              end
            end
            if has_close
              bot_runs = [["╰#{"─" * [max_w - 1, 39].max.to_i}", :dim]] #: Array[Cells::run]
              rows[j] = [bot_runs, 0]
              i = j + 1
            else
              i = j
            end
          else
            i += 1
          end
        end
        rows
      end

      TABLE_CACHE = {} #: Hash[[Array[String], Integer?], Array[[Array[Cells::run], Integer]]]

      def self.table_start?(lines, idx, streaming:)
        line = lines[idx].to_s
        return false unless line.include?("|")
        return true if line.match?(TABLE_ROW)
        return false unless streaming && idx == lines.size - 1

        line.match?(/\A\s*\|[^|\n]*\|/)
      end

      def self.table_member?(line, streaming:)
        return false unless line && line.include?("|")
        return true if line.match?(TABLE_SEP) || line.match?(TABLE_ROW)
        return false unless streaming

        line.match?(TABLE_PARTIAL)
      end

      def self.render_table_block(block, markdown, open_end:, max_width: nil)
        if !open_end
          key = [block, max_width] #: [Array[String], Integer?]
          cached = TABLE_CACHE[key]
          return cached if cached
        end
        parsed = block.map.with_index do |raw, idx|
          last_streaming = open_end && idx == block.size - 1
          if raw.match?(TABLE_SEP) || (last_streaming && raw.match?(TABLE_PARTIAL_SEP))
            [:sep, parse_table_alignments(raw)]
          else
            [:row, split_table_cells(raw)]
          end
        end

        cols = parsed.map { |_, data| data.size }.max.to_i
        cols = 1 if cols < 1
        aligns = Array.new(cols, :left)
        parsed.each do |kind, data|
          next unless kind == :sep

          data.each_with_index { |a, c| aligns[c] = a if c < cols }
        end

        widths = Array.new(cols, 3)
        rendered_rows = [] #: Array[[Symbol, Array[Array[Cells::run]]?]]
        seen_data = 0
        parsed.each do |kind, data|
          if kind == :sep
            rendered_rows << [:sep, nil]
            next
          end
          style = seen_data.zero? ? :heading : :text
          seen_data += 1
          cell_runs_list = Array.new(cols) do |c|
            cell_text = data[c].to_s
            runs = markdown.send(:inline, cell_text, default: style)
            w = runs.sum { |t, _| display_width(t) }
            widths[c] = w if w > widths[c]
            runs
          end
          rendered_rows << [:row, cell_runs_list]
        end

        total_width = widths.sum + (cols * 3) + 1
        if max_width && total_width > max_width
          avail = max_width - (cols * 3) - 1
          if avail >= cols * 8
            return render_wrapped_table_block(rendered_rows, widths, aligns, avail, open_end: open_end)
          else
            return render_card_table_block(rendered_rows, max_width)
          end
        end

        result = [] #: Array[[Array[Cells::run], Integer]]
        top_parts = widths.map { |w| "─" * w }
        result << [[["┌─#{top_parts.join("─┬─")}─┐", :dim]], 0]

        rendered_rows.each do |kind, cell_runs_list|
          if kind == :sep
            mid_parts = widths.map { |w| "─" * w }
            result << [[["├─#{mid_parts.join("─┼─")}─┤", :dim]], 0]
            next
          end
          runs = [["│ ", :dim]] #: Array[Cells::run]
          Array(cell_runs_list).each_with_index do |cell_runs, c|
            w = cell_runs.sum { |t, _| display_width(t) }
            pad = [widths[c].to_i - w, 0].max.to_i
            case aligns[c]
            when :right
              runs << [" " * pad, :text] if pad.positive?
              runs.concat(cell_runs)
            when :center
              left_pad = pad / 2
              right_pad = pad - left_pad
              runs << [" " * left_pad, :text] if left_pad.positive?
              runs.concat(cell_runs)
              runs << [" " * right_pad, :text] if right_pad.positive?
            else
              runs.concat(cell_runs)
              runs << [" " * pad, :text] if pad.positive?
            end
            runs << [" │ ", :dim]
          end
          runs[-1] = [" │", :dim]
          result << [runs, 0]
        end

        unless open_end
          bot_parts = widths.map { |w| "─" * w }
          result << [[["└─#{bot_parts.join("─┴─")}─┘", :dim]], 0]
          TABLE_CACHE.clear if TABLE_CACHE.size > 128
          TABLE_CACHE[[block, max_width]] = result
        end
        result
      end

      def self.fit_table_column_widths(widths, avail)
        fitted = widths.dup
        while fitted.sum > avail
          max_w = fitted.max.to_i
          break if max_w <= 4

          excess = fitted.sum - avail
          widest = fitted.each_index.select { |idx| fitted[idx] == max_w }
          next_max = fitted.reject { |w| w == max_w }.max || 4
          drop = [(max_w - next_max), (excess.to_f / widest.size).ceil].min.to_i
          drop = 1 if drop < 1
          widest.each do |idx|
            break if fitted.sum <= avail

            cur_w = fitted.fetch(idx)
            take = [drop, cur_w - 4, fitted.sum - avail].min.to_i
            fitted[idx] = cur_w - take if take.positive?
          end
        end
        fitted
      end

      def self.wrap_cell_runs(runs, max_w)
        limit = [max_w, 1].max.to_i
        lines = [] #: Array[Array[Cells::run]]
        current = [] #: Array[Cells::run]
        used = 0

        flush_line = lambda do
          lines << (current.empty? ? [["", :text]] : current)
          current = []
          used = 0
        end

        runs.each do |text, role|
          text.grapheme_clusters.each do |cluster|
            cw = display_width(cluster)
            if used.positive? && used + cw > limit
              flush_line.call
            end
            if (prev = current.last) && prev.last == role
              current[-1] = ["#{prev.first}#{cluster}", role]
            else
              current << [cluster, role]
            end
            used += cw
          end
        end
        flush_line.call if lines.empty? || !current.empty?
        lines
      end

      def self.render_wrapped_table_block(rendered_rows, widths, aligns, avail, open_end:)
        col_widths = fit_table_column_widths(widths, avail)
        result = [] #: Array[[Array[Cells::run], Integer]]
        top_parts = col_widths.map { |w| "─" * w }
        mid_parts = col_widths.map { |w| "─" * w }
        result << [[["┌─#{top_parts.join("─┬─")}─┐", :dim]], 0]

        data_rows_emitted = 0
        rendered_rows.each do |kind, cell_runs_list|
          if kind == :sep
            result << [[["├─#{mid_parts.join("─┼─")}─┤", :dim]], 0]
            next
          end
          result << [[["├─#{mid_parts.join("─┼─")}─┤", :dim]], 0] if data_rows_emitted > 1
          data_rows_emitted += 1

          wrapped_cells = Array(cell_runs_list).each_with_index.map do |cell_runs, c|
            wrap_cell_runs(cell_runs, col_widths[c].to_i)
          end
          row_height = [wrapped_cells.map(&:size).max.to_i, 1].max.to_i
          row_height.times do |sub|
            runs = [["│ ", :dim]] #: Array[Cells::run]
            wrapped_cells.each_with_index do |cell_lines, c|
              sub_runs = cell_lines[sub] || []
              w = sub_runs.sum { |t, _| display_width(t) }
              pad = [col_widths[c].to_i - w, 0].max.to_i
              case aligns[c]
              when :right
                runs << [" " * pad, :text] if pad.positive?
                runs.concat(sub_runs)
              when :center
                left_pad = pad / 2
                right_pad = pad - left_pad
                runs << [" " * left_pad, :text] if left_pad.positive?
                runs.concat(sub_runs)
                runs << [" " * right_pad, :text] if right_pad.positive?
              else
                runs.concat(sub_runs)
                runs << [" " * pad, :text] if pad.positive?
              end
              runs << [" │ ", :dim]
            end
            runs[-1] = [" │", :dim]
            result << [runs, 0]
          end
        end

        unless open_end
          bot_parts = col_widths.map { |w| "─" * w }
          result << [[["└─#{bot_parts.join("─┴─")}─┘", :dim]], 0]
        end
        result << [[["  ▾ expanded table · click to collapse", :dim]], 0]
        result
      end

      def self.render_card_table_block(rendered_rows, max_width)
        data_rows = rendered_rows.filter_map { |kind, cells| cells if kind == :row && cells }
        return [] if data_rows.empty?

        headers = data_rows.fetch(0).map { |cell_runs| cell_runs.map(&:first).join.strip }
        body_rows = data_rows.size > 1 ? data_rows.drop(1) : data_rows
        rule_len = [max_width - 10, 12].max.to_i
        result = [] #: Array[[Array[Cells::run], Integer]]
        body_rows.each_with_index do |cells, idx|
          result << [[["┌─ Row #{idx + 1} #{"─" * rule_len}", :dim]], 0]
          cells.each_with_index do |cell_runs, c|
            label = headers[c].to_s
            label = "Col #{c + 1}" if label.empty?
            prefix = "#{label}: "
            prefix_w = display_width(prefix)
            val_max = [max_width - prefix_w - 4, 8].max.to_i
            wrapped = wrap_cell_runs(cell_runs, val_max)
            wrapped.each_with_index do |sub_runs, sub|
              if sub.zero?
                result << [[["│ ", :dim], [prefix, :heading], *sub_runs], 0]
              else
                result << [[["│ ", :dim], [" " * prefix_w, :text], *sub_runs], 0]
              end
            end
          end
          result << [[["└#{"─" * (rule_len + 8)}", :dim]], 0]
        end
        result << [[["  ▾ expanded table · click to collapse", :dim]], 0]
        result
      end

      def self.split_table_cells(raw)
        inner = raw.strip.delete_prefix("|").sub(/\|\z/, "")
        inner.split(/(?<!\\)\|/, -1).map { |c| c.gsub('\|', "|").strip }
      end

      def self.parse_table_alignments(raw)
        split_table_cells(raw).map do |cell|
          left = cell.start_with?(":")
          right = cell.end_with?(":")
          if left && right then :center
          elsif right then :right
          else :left
          end
        end
      end

      # Converts copied screen-rendered box tables and code fences back into
      # clean Markdown format. Leaves plain text and already-Markdown text as-is.
      def self.to_markdown(text)
        return text.to_s if text.nil? || text.empty?
        return text unless text.match?(/[┌├└╭╰│]/)

        lines = text.split("\n", -1)
        out = [] #: Array[String]
        in_fence = false
        lines.each do |raw|
          trimmed = raw.strip
          if !in_fence && (m = trimmed.match(/\A╭─\s*([A-Za-z0-9_+.#-]*)\s*─*\z/))
            lang = m[1].to_s
            lang = "" if lang == "code"
            out << "```#{lang}"
            in_fence = true
          elsif in_fence && trimmed.match?(/\A╰─+\z/)
            out << "```"
            in_fence = false
          elsif in_fence && raw.match?(/\A\s*│ ?/)
            out << raw.sub(/\A\s*│ ?/, "").rstrip
          elsif !in_fence && trimmed.match?(/\A┌[─┬]+┐\z/)
            next
          elsif !in_fence && trimmed.match?(/\A└[─┴]+┘\z/)
            next
          elsif !in_fence && trimmed.match?(/\A├[─┼]+┤\z/)
            cols = trimmed.count("┼") + 1
            out << "| #{Array.new(cols, "---").join(" | ")} |"
          elsif !in_fence && trimmed.start_with?("│") && trimmed.end_with?("│") && trimmed.length >= 2
            cells = trimmed[1...-1].to_s.split("│", -1).map(&:strip)
            out << "| #{cells.join(" | ")} |"
          else
            out << raw
          end
        end
        out.join("\n")
      end

      def self.display_width(text)
        return Cells.of(text) if defined?(Cells)
        return text.length if text.ascii_only?

        text.each_grapheme_cluster.sum do |cluster|
          next 1 if cluster.bytesize == 1

          ord = cluster.ord
          if cluster.match?(/\A\p{Mn}\z/) then 0
          elsif ord >= 0x1F000 || (ord >= 0xAC00 && ord <= 0xD7A3) || (ord >= 0x2E80 && ord <= 0x9FFF) ||
                (ord >= 0xFF00 && ord <= 0xFF60)
            2
          else
            1
          end
        end
      end

      def in_fence? = !@fence.nil?

      def self.highlight_line(source, lang)
        md = new
        md.highlight_for(source, lang)
      end

      def highlight_for(source, lang)
        @fence_lang = lang
        code_runs(source)
      end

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

      CODE_LINE_CACHE = {} #: Hash[String, Hash[String, [Array[Cells::run], Integer]]]
      PLAIN_LINE_CACHE = {} #: Hash[String, [Array[Cells::run], Integer]]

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
          lang_key = @fence_lang || ""
          bucket = (CODE_LINE_CACHE[lang_key] ||= {})
          cached = bucket[source]
          return cached if cached

          built = [[["│ ", :dim], *code_runs(source)], 2] #: [Array[Cells::run], Integer]
          CODE_LINE_CACHE.clear if CODE_LINE_CACHE.size > 32
          bucket.clear if bucket.size > 512
          return bucket[source] = built
        end

        if source.include?("|")
          if source.match?(TABLE_SEP)
            return [table_separator_runs(source), 0]
          elsif (row = source.match(TABLE_ROW))
            return [table_row_runs(row[1].to_s), 0]
          end
        end

        reset_table
        cached = PLAIN_LINE_CACHE[source]
        return cached if cached

        built = if (heading = source.match(HEADING)) then heading_line(heading)
                elsif source.match?(RULE) then [[["─" * 40, :dim]], 0]
                elsif (quote = source.match(QUOTE)) then [[["│ ", :accent], *inline(quote[1].to_s, default: :dim)], 2]
                elsif (item = source.match(ITEM)) then item_line(item)
                else [inline(source), 0]
                end #: [Array[Cells::run], Integer]
        PLAIN_LINE_CACHE.clear if PLAIN_LINE_CACHE.size > 512
        PLAIN_LINE_CACHE[source] = built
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
          label = @fence_lang || "code"
          tail = "─" * [36 - label.length, 8].max.to_i
          [["╭─ ", :dim], [label, :accent], [" #{tail}", :dim]]
        else
          [["╰───────────────────────────────────────", :dim]]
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

        lang = code_language
        return [[source, :code]] if lang == :plain
        if lang == :yaml && (m = source.match(/\A(\s*)([A-Za-z0-9_.-]+)(:)(\s*)(.*)\z/))
          runs = [] #: Array[Cells::run]
          runs << [m[1].to_s, :code] unless m[1].to_s.empty?
          runs << [m[2].to_s, :inline]
          runs << [m[3].to_s, :dim]
          runs << [m[4].to_s, :code] unless m[4].to_s.empty?
          runs.concat(tokenize_code(m[5].to_s, lang)) unless m[5].to_s.empty?
          return runs
        end

        tokenize_code(source, lang)
      end

      def code_language
        case @fence_lang&.downcase
        when "text", "txt", "plain", "plaintext" then :plain
        when "rb", "ruby" then :ruby
        when "py", "python" then :python
        when "js", "jsx", "ts", "tsx", "javascript", "typescript" then :js
        when "sh", "bash", "zsh", "shell" then :shell
        when "json", "jsonc", "jsonl" then :json
        when "yml", "yaml", "toml" then :yaml
        when "sql" then :sql
        when "rs", "rust", "go", "c", "cpp", "c++", "h", "hpp", "java", "swift", "kt", "kotlin" then :systems
        else :generic
        end
      end

      def tokenize_code(source, lang)
        return [[source, :code]] if source.length > MAX_HIGHLIGHT_CHARS

        keywords = KEYWORDS_BY_LANG.fetch(lang, KEYWORDS_BY_LANG.fetch(:generic))
        runs = [] #: Array[[String, Symbol]]
        pos = 0
        source.scan(CODE_SCAN) do
          match = Regexp.last_match
          next unless match

          head = match.begin(0)
          tail = match.end(0)
          next unless head && tail

          runs << [source[pos...head].to_s, :code] if head > pos
          token = match[0].to_s
          after = source[tail, 16].to_s
          runs << [token, code_token_role(token, after, lang, keywords)]
          pos = tail
        end
        runs << [source[pos..].to_s, :code] if pos < source.length
        runs.empty? ? [[source, :code]] : runs
      end

      def code_token_role(token, after, lang, keywords)
        return :dim if comment_token?(token, lang)
        return :inline if token.start_with?('"') && token.end_with?('"') && after.match?(/\A\s*:/)
        return :added if string_token?(token)
        return :warning if token.match?(NUMBER) || token.match?(BOOLEANS)
        return :accent if token.match?(SHELL_VAR) || token.match?(SYMBOL_OR_AT)
        return :accent if token.match?(ASSIGN_VAR) && after.start_with?("=") && !after.start_with?("==")
        return :inline if token.match?(FLAG)
        return :ruby if keyword_token?(token, lang, keywords)
        return :accent if token.match?(CONSTANT)

        :code
      end

      def comment_token?(token, lang)
        return true if token.start_with?("//")
        return true if token.start_with?("#") && !%i[js systems sql json].include?(lang)
        return true if lang == :sql && token.start_with?("--")

        false
      end

      def string_token?(token)
        (token.start_with?('"') && token.end_with?('"')) ||
          (token.start_with?("'") && token.end_with?("'")) ||
          (token.start_with?("`") && token.end_with?("`"))
      end

      def keyword_token?(token, lang, keywords)
        lang == :sql ? keywords.include?(token.upcase) : keywords.include?(token)
      end

      def item_line(found)
        marker = found[2].to_s.match?(/\d/) ? "#{found[2]} " : "- "
        lead = "#{found[1]}#{marker}"
        [[[found[1].to_s, :text], [marker, :bullet], *inline(found[3].to_s)], lead.length]
      end

      def inline(text, default: :text, depth: 0)
        return [[collapse_prose_spaces(text, keep_indent: depth.zero?), default]] if text.empty? || depth >= 4

        runs = [] #: Array[Cells::run]
        pos = 0
        text.scan(INLINE) do
          match = Regexp.last_match
          next unless match

          head = match.begin(0)
          tail = match.end(0)
          next unless head && tail

          if head > pos
            plain = text[pos...head].to_s
            runs << [collapse_prose_spaces(plain, keep_indent: pos.zero? && depth.zero?), default]
          end
          part = match[0].to_s
          runs.concat(inline_part(part, depth: depth))
          pos = tail
        end
        if pos < text.length
          tail = text[pos..].to_s
          runs << [collapse_prose_spaces(tail, keep_indent: pos.zero? && depth.zero?), default]
        end
        runs.empty? ? [[collapse_prose_spaces(text, keep_indent: depth.zero?), default]] : runs
      end

      def inline_part(part, depth:)
        if (code = inline_code_span(part))
          [[code, :inline]]
        elsif (part.start_with?("**") && part.end_with?("**")) || (part.start_with?("__") && part.end_with?("__"))
          inline(part[2...-2].to_s, default: :strong, depth: depth + 1)
        elsif part.start_with?("~~") && part.end_with?("~~")
          inline(part[2...-2].to_s, default: :strike, depth: depth + 1)
        elsif (part.start_with?("*") && part.end_with?("*")) || (part.start_with?("_") && part.end_with?("_"))
          inline(part[1...-1].to_s, default: :italic, depth: depth + 1)
        elsif (m = part.match(/\A\[([^\]]+)\]\(([^)]+)\)\z/))
          [*inline(m[1].to_s, default: :inline, depth: depth + 1), [" (#{m[2]})", :dim]]
        else
          [[collapse_prose_spaces(part, keep_indent: false), :text]]
        end
      end

      def inline_code_span(part)
        m = part.match(/\A(`+)(.+)\1\z/) or return nil
        ticks = m[1].to_s
        inner = m[2].to_s
        return nil unless part.start_with?(ticks) && part.end_with?(ticks) && part.length > ticks.length * 2

        inner.length >= 2 && inner.start_with?(" ") && inner.end_with?(" ") && inner.strip != "" ? inner[1...-1].to_s : inner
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
