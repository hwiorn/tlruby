# frozen_string_literal: true

# A port of packages/tui/src/wheel-scroll.ts at 9d2e941, MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module TUI
    # How many lines a turn of the wheel moves. A terminal usually sends one
    # event a notch, so a fast spin moves more lines an event.
    class Wheel
      # Events closer than this are one notch and do not speed up.
      BURST_GAP_MS = 5
      # A pause longer than this ends a gesture.
      GESTURE_GAP_MS = 200
      # The gap between events that moves one line each.
      REFERENCE_GAP_MS = 100
      MAX_AUTO_LINES = 6

      # A local macOS terminal gets deltas the system has sped up already, an
      # event a line.
      def self.accelerated_by_terminal?(env: ENV.to_h, platform: RUBY_PLATFORM)
        platform.include?("darwin") && %w[SSH_CONNECTION SSH_CLIENT SSH_TTY].none? { |name| env.key?(name) }
      end

      # +lines+ is a number of lines an event, or :auto to go by the speed.
      def initialize(lines = :auto, accelerate: !Wheel.accelerated_by_terminal?)
        @lines = lines
        @accelerate = accelerate
        @last = @gap = nil
        @way = 0
        @carry = 0.0
      end

      # The lines for an event towards +way+, -1 or 1, at +now+ in seconds.
      def turn(way, now)
        lines = @lines
        return lines < 1 ? 1 : lines if lines.is_a?(Integer)
        return 1 unless @accelerate

        last = @last
        gap = ((now - last) * 1000.0).round(3).to_f if last
        same = way == @way && !gap.nil? && gap <= GESTURE_GAP_MS
        @last = now
        @way = way
        return speed(gap) if same

        @gap = nil
        @carry = 0.0
        1
      end

      private

      def speed(gap)
        return 1 if !gap || gap < BURST_GAP_MS

        before = @gap
        average = @gap = before ? (before + gap) / 2.0 : gap
        lines = (REFERENCE_GAP_MS / average).clamp(1.0, MAX_AUTO_LINES.to_f) + @carry
        whole = lines.floor
        @carry = lines - whole
        whole
      end
    end
  end
end
