# frozen_string_literal: true

require "ratatui"

module TLRuby
  module TUI
    # Helper wrapping native `Ratatui::Widgets::Table` + `TableState` so task
    # and markdown views can render structured grids in Rust with one draw call.
    module TableWidget
      # @dynamic self.build, self.render
      module_function

      def build(rows:, widths:, header: nil, footer: nil, selected: nil, header_style: nil,
                highlight_style: nil, highlight_symbol: nil, column_spacing: 1)
        table = Ratatui::Widgets::Table.new(rows, widths).column_spacing(column_spacing)
        if header
          hdr = Ratatui::Widgets::Row.new(header)
          hdr = hdr.style(header_style) if header_style
          table = table.header(hdr)
        end
        table = table.footer(Ratatui::Widgets::Row.new(footer)) if footer
        table = table.row_highlight_style(highlight_style) if highlight_style
        table = table.highlight_symbol(highlight_symbol) if highlight_symbol

        state = if selected
                  st = Ratatui::Widgets::TableState.new
                  st.select(selected)
                  st
                end
        [table, state]
      end

      def render(target, area, rows:, widths:, header: nil, footer: nil, selected: nil,
                 header_style: nil, highlight_style: nil, highlight_symbol: nil, column_spacing: 1)
        return false unless defined?(Ratatui::Widgets::Table) == "constant"
        return false unless area.width.positive? && area.height.positive?

        table, state = build(
          rows: rows, widths: widths, header: header, footer: footer, selected: selected,
          header_style: header_style, highlight_style: highlight_style,
          highlight_symbol: highlight_symbol, column_spacing: column_spacing
        )
        case target
        when Ratatui::Frame
          state ? target.render_stateful_widget(table, area, state) : target.render_widget(table, area)
        when Ratatui::Buffer
          state ? table.render_stateful(area, target, state) : table.render(area, target)
        end
        true
      end
    end
  end
end
