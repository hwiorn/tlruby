# frozen_string_literal: true

require_relative "diff_view"

module TLRuby
  module TUI
    # The Markdown of an answer, one source line at a time, so that a line is
    # read once while the answer streams. Only what code block is open is kept
    # between lines. Headings, lists, code blocks and inline code are shown, and
    # a block marked as a diff in its colours; anything else, tables too, as it
    # is written.
    class Markdown
      # A fence that opens a block marked as a diff.
      DIFF = /\A {0,3}(?:`{3,}|~{3,})[ \t]*(?:diff|patch)(?![[:alnum:]_-])/i
      FENCE = /\A {0,3}(```|~~~)/
      HEADING = /\A(\#{1,6})\s+(.*)/
      ITEM = /\A(\s*)([-*+]|\d{1,9}[.)])\s+(.*)/
      CODE = /(`[^`]+`)/

      def initialize
        @fenced = false
        # In a block marked as a diff, the role of the last line and what its
        # hunk has still to show. Replaced, never changed, as a copy shares it.
        @diff = nil #: [Symbol?, DiffView::left?]?
      end

      # The runs of +source+, each a text and the name of its style, and how far
      # in what is wrapped goes. +continued+ says that +source+ goes on where the
      # line before was cut.
      def line(source, continued: false)
        if source.match?(FENCE)
          @fenced = !@fenced
          @diff = ([nil, nil] if @fenced && source.match?(DIFF))
          [[[source, :dim]], 0]
        elsif @diff then [[["  #{source}", diff_role(source, continued)]], 2]
        elsif @fenced then [[["  #{source}", :code]], 2]
        elsif (heading = source.match(HEADING)) then heading_line(heading)
        elsif (item = source.match(ITEM)) then item_line(item)
        else [inline(source), 0]
        end
      end

      private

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
        [[[text, :heading]], 0]
      end

      def item_line(found)
        marker = found[2].to_s.match?(/\d/) ? "#{found[2]} " : "- "
        lead = "#{found[1]}#{marker}"
        [[[found[1].to_s, :text], [marker, :bullet], *inline(found[3].to_s)], lead.length]
      end

      def inline(text)
        text.split(CODE).reject(&:empty?).map do |part|
          part.match?(/\A`[^`]+`\z/) ? [part[1...-1].to_s, :inline] : [part, :text]
        end
      end
    end
  end
end
