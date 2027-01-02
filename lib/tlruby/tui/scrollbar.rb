# frozen_string_literal: true

module TLRuby
  module TUI
    # Slim vertical scrollbar math and glyphs shared by popups, approval
    # panels, and the prompt editor.
    module Scrollbar
      # @dynamic self.thumb, self.glyphs, self.offset_for_row, self.state, self.render
      TRACK_CHAR = "│"
      THUMB_CHAR = "┃"
      TRACK_ROLE = :dim
      THUMB_ROLE = :muted

      module_function

      # Returns [thumb_start, thumb_size] within 0...visible, or nil when
      # the entire content already fits.
      def thumb(total:, visible:, offset:)
        return nil if visible <= 0 || total <= visible

        clamped = offset.clamp(0, total - visible)
        size = ((visible * visible).to_f / total).round.clamp(1, visible)
        travel = visible - size
        max_offset = total - visible
        start = travel.zero? || max_offset.zero? ? 0 : ((clamped.to_f / max_offset) * travel).round.clamp(0, travel)
        [start, size]
      end

      # Returns one [char, role] pair per visible row, or nil when no
      # scrollbar is needed.
      def glyphs(total:, visible:, offset:)
        metrics = thumb(total: total, visible: visible, offset: offset) or return nil
        start, size = metrics
        Array.new(visible) do |row|
          if row >= start && row < start + size
            [THUMB_CHAR, THUMB_ROLE]
          else
            [TRACK_CHAR, TRACK_ROLE]
          end
        end
      end

      # Maps a pointer row (0...visible) on the scrollbar track to a scroll
      # offset in 0..(total - visible).
      def offset_for_row(row:, total:, visible:)
        return 0 if visible <= 1 || total <= visible

        max_offset = total - visible
        clamped_row = row.clamp(0, visible - 1)
        ((clamped_row.to_f / (visible - 1)) * max_offset).round.clamp(0, max_offset)
      end

      # Builds a native Ratatui::Widgets::ScrollbarState when available (0.6.0+).
      def state(total:, visible:, offset:)
        return nil unless defined?(Ratatui::Widgets::ScrollbarState) == "constant"
        return nil if visible <= 0 || total <= visible

        scrollbar_state = Ratatui::Widgets::ScrollbarState.new(total)
        scrollbar_state.viewport_content_length(visible)
        scrollbar_state.position(offset.clamp(0, total - visible))
        scrollbar_state
      end

      # Renders a native Ratatui::Widgets::Scrollbar into +target+ (a
      # Ratatui::Frame or Ratatui::Buffer) at +area+ when supported.
      # Returns true when rendered, false when callers should fall back to #glyphs.
      def render(area, target, total:, visible:, offset:, orientation: :vertical_right, thumb_style: nil, track_style: nil)
        return false unless defined?(Ratatui::Widgets::Scrollbar) == "constant"
        return false unless area.width.positive? && area.height.positive?

        scrollbar_state = state(total: total, visible: visible, offset: offset) or return false
        widget = Ratatui::Widgets::Scrollbar.new(orientation)
        widget = widget.thumb_style(thumb_style) if thumb_style
        widget = widget.track_style(track_style) if track_style
        case target
        when Ratatui::Frame
          target.render_stateful_widget(widget, area, scrollbar_state)
        when Ratatui::Buffer
          widget.render_stateful(area, target, scrollbar_state)
        end
        true
      end
    end
  end
end
