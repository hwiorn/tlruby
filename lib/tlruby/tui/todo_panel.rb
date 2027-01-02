# frozen_string_literal: true

require_relative "../todo"
require_relative "graph_view"
require_relative "transcript"

module TLRuby
  module TUI
    # The to-do list above the input box, as rows of runs: a function of the
    # list and the room, without state and without the terminal. Every status
    # has its own mark, so that it reads without colour. The run styled :stone
    # is the gem of the item in progress, which +lines+ takes from the caller
    # because it moves with time.
    module TodoPanel
      TITLE = "◆ To-do"
      STONE = "◈"
      MARKS = { "pending" => "◇", "in_progress" => STONE, "completed" => "◆", "cancelled" => "✕" }.freeze
      STATUS_EMOJI_PATTERN = /\A(?:\s*(?:[-*+](?=\s+\[)|\[[ xX\-~\/!>o.]\]|[✅☑✓✔🟢👍🎉🏁🥳💯🏗🚧⚙🔧🔨🛠🔄🔁🔃▶⏩🏃💻🔥⚡🟡🟠🔵🟣📌🚀✨🌀♻⏳⌛⏰⏱⏲🕐-🕧☐◻▫⬜🔲⚪⏸💤🗓📝📋❌❎✖✗✘⛔🚫🛑🔴🔺⚠❗❕⏭]\uFE0F?))+\s*/

      def self.display_text(text)
        cleaned = TUI.clean(text)
        stripped = cleaned.sub(STATUS_EMOJI_PATTERN, "")
        stripped.empty? ? cleaned : stripped
      end

      # Whether +runs+ is a clickable expand/collapse toggle row (more/above/below/show less).
      def self.toggle_row?(runs)
        text = runs.first&.first
        !text.nil? && (text.start_with?("  ▸ … ") || text.start_with?("  ▾ "))
      end

      # At most +room+ rows of at most +width+ cells; none when every item is
      # finished.
      def self.rows(list, width:, room:, collapsed: false, stale: false, expanded: false)
        return [] if width < 1 || room < 1 || list.open.empty?

        head = header(list, stale: stale)
        current = list.current
        if (collapsed || room == 1) && current
          return [cut([*head, [" · ", :dim], [MARKS.fetch(current.status), current_style(current)],
                       [" #{display_text(current.text)}", :text]], width)]
        end

        body = expanded ? expanded_window(list, room - 1) : window(list, room - 1)
        [head, *body].map { |runs| cut(runs, width) }
      end

      def self.graph_rows(snapshot, width:, effects_enabled: true, elapsed: 0.0)
        GraphView.new(effects_enabled: effects_enabled).render(snapshot, width: width, elapsed: elapsed)
      end

      def self.lines(rows, stone:)
        rows.map do |runs|
          spans = runs.map do |text, style|
            style == :stone ? stone : Ratatui::Span.styled(text, Cells.style(style))
          end
          Ratatui::Line.new(spans)
        end
      end

      def self.header(list, stale: false)
        standing = if list.paused then " · paused"
                   elsif stale then " · stale"
                   end
        [[TITLE, :ruby_strong], ["  #{list.open.size} left · #{list.done}/#{list.total} gems#{standing}", :dim]]
      end

      def self.expanded_window(list, slots)
        items = list.items
        return items.map { |one| item(one) } if items.size <= slots && slots <= 1

        if items.size + 1 <= slots
          return [*items.map { |one| item(one) }, [["  ▾ show less", :dim]]]
        end

        shown = items.first([slots - 1, 1].max.to_i).map { |one| item(one) }
        hidden = items.size - shown.size
        tail = hidden.positive? ? "  ▾ #{hidden} more (click to collapse)" : "  ▾ show less"
        [*shown, [[tail, :dim]]]
      end

      # +slots+ rows of items that include the current one and say how many are
      # left out above and below.
      def self.window(list, slots)
        items = list.items
        return items.map { |one| item(one) } if items.size <= slots

        current = items.index(list.current).to_i
        return [item(items.fetch(current))] if slots == 1
        return [item(items.fetch(current)), [["  ▸ … #{items.size - 1} more", :dim]]] if slots == 2

        start = (current - 1).clamp(0, items.size - slots + 1)
        above = start.positive? ? 1 : 0
        count = slots - above
        count -= 1 if start + count < items.size
        start = current - count + 1 if current >= start + count
        below = items.size - start - count
        shown = items[start, count].to_a.map { |one| item(one) }
        shown.unshift([["  ▸ … #{start} above", :dim]]) if start.positive?
        shown.push([["  ▸ … #{below} below", :dim]]) if below.positive?
        shown
      end

      def self.item(item)
        mark = [MARKS.fetch(item.status), current_style(item)] #: Cells::run
        style = case item.status
                when "in_progress" then :tool
                when "pending" then :text
                else :dim
                end
        [["  ", :text], mark, [" ", :text], [display_text(item.text), style]]
      end

      def self.current_style(item)
        case item.status
        when "in_progress" then :stone
        when "completed" then :ruby
        when "pending" then :muted
        else :dim
        end
      end

      # +runs+ cut to +width+ cells, with "…" where text is left out.
      def self.cut(runs, width)
        room = width
        kept = [] #: Array[Cells::run]
        runs.each do |text, style|
          break if room < 1

          shown = Cells.fit(text, room)
          kept << [shown, style]
          break unless shown == text

          room -= Cells.sum(shown.grapheme_clusters)
        end
        kept
      end

      private_class_method :header, :window, :expanded_window, :item, :current_style, :cut
    end
  end
end
