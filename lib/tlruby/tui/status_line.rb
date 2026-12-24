# frozen_string_literal: true

# What the line says and how it writes token counts follow Pi's footer
# (packages/coding-agent/src/modes/interactive/components/footer.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "transcript"
require_relative "../usage"

module TLRuby
  module TUI
    # One row: the folder, the model and its thinking level, the tokens used
    # and what is running. There is no price list yet, so no cost.
    class StatusLine
      # What is running now, or nil.
      # @dynamic activity=
      attr_writer :activity

      def initialize(cwd:, model:, thinking:, home: nil)
        @folder = TUI.clean(cwd == home ? "~" : File.basename(cwd))
        @model = TUI.clean(thinking ? "#{model} · #{thinking}" : model)
        @tokens = Usage::Tally.new
        @activity = nil #: String?
      end

      def add(usage) = @tokens.add(usage)

      # Leaves out the folder, then the tokens, then the model, until the rest
      # fits in +width+.
      def line(width)
        parts = { folder: @folder, model: @model, tokens: tokens, activity: @activity }.compact
        %i[folder tokens model].each do |part|
          break if Cells.sum(parts.values.join("  ").grapheme_clusters) <= width

          parts.delete(part) unless parts.size == 1
        end
        Cells.line([[Cells.fit(parts.values.join("  "), width), :dim]])
      end

      private

      def tokens
        return if @tokens.input.zero? && @tokens.output.zero?

        shown = { "↑" => @tokens.input, "↓" => @tokens.output, "R" => @tokens.cache_read, "W" => @tokens.cache_write }
        shown.filter_map { |mark, count| "#{mark}#{short(count)}" if count.positive? }.join(" ")
      end

      def short(count)
        return count.to_s if count < 1000
        return format("%.1fk", count / 1000.0) if count < 10_000
        return "#{(count / 1000.0).round}k" if count < 1_000_000
        return format("%.1fM", count / 1_000_000.0) if count < 10_000_000

        "#{(count / 1_000_000.0).round}M"
      end
    end
  end
end
