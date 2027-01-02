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
        @schedule = nil #: String?
        @override = nil #: Hash[Symbol, String?]?
        @last_line_key = nil #: [Integer, String, String?, String?, String?, String?, String?]?
        @last_lead = nil #: Array[Ratatui::Span]?
        @last_line = nil #: Ratatui::Line?
        @last_parts = nil #: Hash[Symbol, String]?
        @last_part_spans = nil #: Array[Ratatui::Span]?
        @space_runs = {} #: Hash[Integer, Ratatui::Span]
        @response_model = nil #: String?
        @label = nil #: String?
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

      def schedule=(label)
        clean = label && !label.to_s.strip.empty? ? TUI.clean(label.to_s.strip) : nil
        @schedule = clean
      end

      # The model and its thinking level, each alone.
      # @dynamic named, level
      attr_reader :named, :level

      # The model the next request goes to, and its thinking level.
      def show(model:, thinking:)
        @named = TUI.clean(model).freeze
        level_text = thinking && !thinking.to_s.strip.empty? ? TUI.clean(thinking.to_s.strip) : nil
        @level = level_text&.freeze
        @response_model = nil
        refresh_model_label
      end

      # Records the model that actually answered when a proxy routed the request
      # elsewhere, showing `requested → actual` in the footer while keeping `named`.
      def response_model=(model)
        clean = model && !model.to_s.strip.empty? ? TUI.clean(model.to_s.strip) : nil
        clean = nil if clean == @named
        return @response_model if @response_model == clean

        @response_model = clean
        refresh_model_label
        @response_model
      end

      # What a plugin shows in place of the model, whatever model answers.
      def label=(text)
        clean = text && !text.strip.empty? ? TUI.clean(text.strip) : nil
        return if @label == clean

        @label = clean
        refresh_model_label
      end

      # @dynamic label
      attr_reader :label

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
      # Forgets the rows made in the colours of another theme.
      def restyle
        @last_line_key = @last_parts = nil
      end

      def reset
        @tokens = Usage::Tally.new
        @response_model = nil
        refresh_model_label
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
        override = @override
        active_session = override ? override[:session] : @session
        active_model = override ? override[:model] : @model
        active_tokens = override ? override[:tokens] : tokens
        last_lead = @last_lead
        same_lead = lead.empty? ? (last_lead.nil? || last_lead.empty?) : last_lead.equal?(lead)
        key = [width, @folder, active_session, @profile, @schedule, active_model, active_tokens] #: [Integer, String, String?, String?, String?, String?, String?]
        cached_line = @last_line
        return cached_line if same_lead && cached_line && @last_line_key == key

        taken = lead.empty? ? 0 : lead.sum(&:width) + 3
        parts = { folder: @folder, session: active_session, profile: @profile,
                  schedule: @schedule, model: active_model, tokens: active_tokens }.compact
        %i[session folder tokens schedule model].each do |part|
          break if taken + cells(parts) <= width

          parts.delete(part) if parts.size > 1 || !lead.empty?
        end
        built = if lead.empty?
                  joined = Cells.fit(parts.values.join("  "), width)
                  if width >= WIDE_WIDTH
                    pad = Cells.at_least(width - Cells.of(joined), 0)
                    render_parts(parts, pad: pad, width: width)
                  else
                    render_parts(parts, pad: 0, width: width)
                  end
                else
                  gap = Cells.at_least(width - taken - cells(parts) + 2, 0)
                  empty_spans = [] #: Array[Ratatui::Span]
                  tail = if parts.empty?
                           empty_spans
                         else
                           pad_span = (@space_runs[gap] ||= Ratatui::Span.raw(" " * gap))
                           @space_runs.clear if @space_runs.size > 64
                           [pad_span, *styled_part_spans(parts)]
                         end
                  Ratatui::Line.new([Ratatui::Span.raw(" "), *lead, *tail])
                end
        @last_line_key = key
        @last_lead = lead
        @last_line = built
      end

      private

      def refresh_model_label
        display = @label || (@response_model ? "#{@named} → #{@response_model}" : @named)
        @model = TUI.clean("#{display} · #{@level || "off"}")
      end

      def render_parts(parts, pad:, width:)
        spans = [] #: Array[Ratatui::Span]
        spans << Ratatui::Span.styled(" " * pad, STYLES.fetch(:dim)) if pad.positive?
        if cells(parts) <= width
          spans.concat(styled_part_spans(parts))
        else
          spans << Ratatui::Span.styled(Cells.fit(parts.values.join("  "), width), STYLES.fetch(:dim))
        end
        Ratatui::Line.new(spans)
      end

      def styled_part_spans(parts)
        cached_spans = @last_part_spans
        return cached_spans if cached_spans && @last_parts == parts

        spans = [] #: Array[Ratatui::Span]
        parts.each_with_index do |(key, value), idx|
          spans << Ratatui::Span.styled("  ", STYLES.fetch(:dim)) if idx.positive?
          style = key == :schedule ? STYLES.fetch(:accent) : STYLES.fetch(:dim)
          spans << Ratatui::Span.styled(value, style)
        end
        @last_parts = parts
        @last_part_spans = spans.freeze
      end

      def cells(parts)
        return 0 if parts.empty?

        total = (parts.size - 1) * 2
        parts.each_value { |value| total += Cells.of(value) }
        total
      end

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
