# frozen_string_literal: true

module TLRuby
  module TUI
    # Wine-red ruby indicator for subagents in status rows and Alt+A task lists.
    # Uses graphics protocol frames when supported and safe pulsing glyphs as fallback.
    class ChildRuby
      # Stone-to-ruby progression: ◇ (uncut/queued) -> ◈ (cutting/running) -> ◆ (cut ruby/done) / ✕ (failed/stopped).
      GLYPHS = ["◈", "◆", "◈", "◇"].freeze
      MAX_FRAMES = 8

      Frame = Data.define(:kind, :glyph, :color, :label, :frame_index)

      ANSI_OR_CONTROL = /\e(?:\[[0-9;?]*[ -\/]*[@-~]|_.*?(\e\\|\x07)|\].*?(\e\\|\x07)|[PX^_].*?\e\\|.)|[\x00-\x1f\x7f]/m

      def self.sanitize(text)
        text.to_s.gsub(ANSI_OR_CONTROL, " ").gsub(/\s+/, " ").strip
      end

      def initialize(graphics_supported: false, effects_enabled: true, period: 0.35)
        @graphics_supported = graphics_supported
        @effects_enabled = effects_enabled
        @period = period.positive? ? period : 0.35
        @placements = 0
        @frame_cache = {} #: Hash[[Symbol, Integer], Frame]
      end

      def frame_count = @graphics_supported ? MAX_FRAMES : GLYPHS.size

      def frame(state:, elapsed:)
        kind = @graphics_supported ? :graphics : :glyph
        if state == :running || state == :stopping
          idx = @effects_enabled ? ((elapsed / @period).floor % frame_count) : 0
          @placements += 1 if @graphics_supported
          return @frame_cache[[state, idx]] ||= begin
            glyph = GLYPHS.fetch(idx % GLYPHS.size)
            Frame.new(kind: kind, glyph: glyph, color: :wine, label: state.to_s, frame_index: idx)
          end
        end

        @frame_cache[[state, 0]] ||= begin
          glyph, color = case state
                         when :queued, :waiting, :pending then ["◇", :muted]
                         when :completed, :done, :verified then ["◆", :ok]
                         when :failed then ["✕", :error]
                         else ["✕", :muted]
                         end
          Frame.new(kind: kind, glyph: glyph, color: color, label: state.to_s, frame_index: 0)
        end
      end

      def needs_redraw?(states:)
        return false unless @effects_enabled

        states.any? { |s| s == :running || s == :stopping }
      end

      def release_all
        released = @placements
        @placements = 0
        released
      end
    end
  end
end
