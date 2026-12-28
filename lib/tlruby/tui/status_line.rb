# frozen_string_literal: true

# What the line says and how it writes token counts follow Pi's footer
# (packages/coding-agent/src/modes/interactive/components/footer.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "transcript"
require_relative "../usage"

module TLRuby
  module TUI
    # One row: what is running, the folder, the profile when it is not the
    # default one, the model and its thinking level and the tokens used. There
    # is no price list yet, so no cost.
    class StatusLine
      WIDE_WIDTH = 80

      def initialize(cwd:, model:, thinking:, home: nil, profile: nil)
        @folder = TUI.clean(cwd == home ? "~" : File.basename(cwd))
        @profile = TUI.clean("profile #{profile}") if profile
        @session = nil #: String?
        @override = nil #: Hash[Symbol, String?]?
        show(model: model, thinking: thinking)
        @tokens = Usage::Tally.new
      end

      # Temporarily displays a selected subagent's model, thinking, context, and
      # session label in the footer without losing the parent session's totals.
      def override(model: nil, thinking: nil, context: nil, session: nil)
        model_label = if model && !model.empty?
                        TUI.clean(thinking && !thinking.empty? ? "#{model} · #{thinking}" : model)
                      else
                        @model
                      end
        @override = {
          session: session && !session.empty? ? TUI.clean(session) : @session,
          model: model_label,
          tokens: context && !context.empty? ? TUI.clean(context) : tokens
        }
      end

      def clear_override
        @override = nil
      end

      def session=(name)
        clean = name && !name.to_s.strip.empty? ? TUI.clean(name.to_s.strip) : nil
        @session = clean
      end

      # The model and its thinking level, each alone.
      # @dynamic named, level
      attr_reader :named, :level

      # The model the next request goes to, and its thinking level.
      def show(model:, thinking:)
        @named = TUI.clean(model).freeze
        @level = thinking && TUI.clean(thinking).freeze
        @model = TUI.clean(thinking ? "#{model} · #{thinking}" : model)
      end

      # What a part that draws the line is told, the profile with the folder,
      # which is never left out.
      def shown = { folder: [@folder, @profile].compact.join("  ").freeze, model: @model.dup.freeze, tokens: tokens }

      # The tokens of the conversation so far.
      def used = @tokens

      def add(usage) = @tokens.add(usage)

      # What the conversation used is +tally+, as counted from its records.
      def count(tally)
        @tokens = tally
      end

      # Another conversation: nothing is used of it yet.
      def reset
        @tokens = Usage::Tally.new
      end

      # The cells the spans of what is running may take on a line of +width+
      # without pushing off the profile, which is never left out.
      def room(width)
        profile = @profile
        width - (profile ? Cells.sum(profile.grapheme_clusters) + 3 : 1)
      end

      # With +lead+, the spans of what is running, at the left, the rest stands
      # at the right, so that it stays put while the words at the left change.
      # Leaves out the folder, then the tokens, then the model, until the rest
      # fits in +width+. The profile is never left out.
      def line(width, lead = [])
        taken = lead.empty? ? 0 : lead.sum(&:width) + 3
        override = @override
        active_session = override ? override[:session] : @session
        active_model = override ? override[:model] : @model
        active_tokens = override ? override[:tokens] : tokens
        parts = { folder: @folder, session: active_session, profile: @profile,
                  model: active_model, tokens: active_tokens }.compact
        %i[session folder tokens model].each do |part|
          break if taken + cells(parts) <= width

          parts.delete(part) if parts.size > 1 || !lead.empty?
        end
        if lead.empty?
          joined = Cells.fit(parts.values.join("  "), width)
          if width >= WIDE_WIDTH
            pad = Cells.at_least(width - Cells.of(joined), 0)
            return Cells.line([["#{" " * pad}#{joined}", :dim]])
          end
          return Cells.line([[joined, :dim]])
        end

        gap = Cells.at_least(width - taken - cells(parts) + 2, 0)
        rest = parts.empty? ? "" : "#{" " * gap}#{parts.values.join("  ")}"
        Ratatui::Line.new([Ratatui::Span.raw(" "), *lead, Ratatui::Span.styled(rest, STYLES.fetch(:dim))])
      end

      private

      def cells(parts) = Cells.sum(parts.values.join("  ").grapheme_clusters)

      def tokens
        cost = format_cost(@tokens.cost) if @tokens.cost.positive?
        return cost if @tokens.input.zero? && @tokens.output.zero?

        shown = { "↑" => @tokens.input, "↓" => @tokens.output, "R" => @tokens.cache_read, "W" => @tokens.cache_write }
        counts = shown.filter_map { |mark, count| "#{mark}#{short(count)}" if count.positive? }
        [*counts, cost].compact.join(" ")
      end

      def format_cost(amount)
        return format("$%.4f", amount) if amount < 0.01
        return format("$%.3f", amount) if amount < 1.0

        format("$%.2f", amount)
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
