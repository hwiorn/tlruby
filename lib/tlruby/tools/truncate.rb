# frozen_string_literal: true

# Adapted from Pi (packages/coding-agent/src/core/tools/truncate.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module Tools
    module Truncate
      MAX_LINES = 2000
      MAX_BYTES = 50 * 1024
      # For output that another limit already keeps short.
      ANY_LINES = 9_007_199_254_740_991
      # What grep shows of one line.
      MAX_LINE_CHARS = 500

      class Truncation
        # @dynamic content, truncated_by, total_lines, total_bytes, output_lines
        # @dynamic first_line_exceeds_limit, last_line_partial, max_lines, max_bytes
        attr_reader :content, :truncated_by, :total_lines, :total_bytes, :output_lines,
                    :first_line_exceeds_limit, :last_line_partial, :max_lines, :max_bytes

        def initialize(content:, truncated_by:, total_lines:, total_bytes:, output_lines:,
                       first_line_exceeds_limit:, max_lines:, max_bytes:, last_line_partial: false)
          @content = content
          @truncated_by = truncated_by
          @total_lines = total_lines
          @total_bytes = total_bytes
          @output_lines = output_lines
          @first_line_exceeds_limit = first_line_exceeds_limit
          @last_line_partial = last_line_partial
          @max_lines = max_lines
          @max_bytes = max_bytes
        end

        def truncated = !@truncated_by.nil?

        # The same kept text, described as part of a longer output.
        def of(truncated_by:, total_lines:, total_bytes:)
          Truncation.new(content: @content, truncated_by: truncated_by, total_lines: total_lines,
                         total_bytes: total_bytes, output_lines: @output_lines, max_lines: @max_lines,
                         first_line_exceeds_limit: @first_line_exceeds_limit, max_bytes: @max_bytes,
                         last_line_partial: @last_line_partial)
        end

        # The shape Pi keeps in a tool result's details.
        def to_h
          { content: @content, truncated: truncated, truncatedBy: @truncated_by, totalLines: @total_lines,
            totalBytes: @total_bytes, outputLines: @output_lines, outputBytes: @content.bytesize,
            lastLinePartial: @last_line_partial, firstLineExceedsLimit: @first_line_exceeds_limit,
            maxLines: @max_lines, maxBytes: @max_bytes }
        end
      end

      def self.format_size(bytes)
        if bytes < 1024 then "#{bytes}B"
        elsif bytes < 1024 * 1024 then format("%.1fKB", bytes / 1024.0)
        else format("%.1fMB", bytes / (1024.0 * 1024))
        end
      end

      # The first lines of +content+ that fit both limits. A line is never cut.
      def self.head(content, max_lines: MAX_LINES, max_bytes: MAX_BYTES, total_lines: nil, total_bytes: nil)
        lines = lines(content)
        total_lines ||= lines.size
        total_bytes ||= content.bytesize
        if total_lines <= max_lines && total_bytes <= max_bytes
          return Truncation.new(content: content, truncated_by: nil, output_lines: total_lines,
                                first_line_exceeds_limit: false, total_lines: total_lines, total_bytes: total_bytes,
                                max_lines: max_lines, max_bytes: max_bytes)
        end

        kept = [] #: Array[String]
        size = 0
        truncated_by = "lines"
        lines.first(max_lines).each do |line|
          added = line.bytesize + (kept.empty? ? 0 : 1)
          if size + added > max_bytes
            truncated_by = "bytes"
            break
          end
          kept << line
          size += added
        end
        Truncation.new(content: kept.join("\n"), truncated_by: truncated_by, output_lines: kept.size,
                       first_line_exceeds_limit: kept.empty? && truncated_by == "bytes", total_lines: total_lines,
                       total_bytes: total_bytes, max_lines: max_lines, max_bytes: max_bytes)
      end

      # The last lines of +content+ that fit both limits. A line is cut only
      # when it is the last one with text and does not fit by itself.
      def self.tail(content, max_lines: MAX_LINES, max_bytes: MAX_BYTES)
        lines = lines(content)
        if lines.size <= max_lines && content.bytesize <= max_bytes
          return Truncation.new(content: content, truncated_by: nil, output_lines: lines.size,
                                first_line_exceeds_limit: false, total_lines: lines.size,
                                total_bytes: content.bytesize, max_lines: max_lines, max_bytes: max_bytes)
        end

        kept, over_size, partial = last_lines(lines, max_lines, max_bytes)
        text = kept.join("\n")
        by_lines = !over_size || (kept.size >= max_lines && text.bytesize <= max_bytes)
        Truncation.new(content: text, truncated_by: by_lines ? "lines" : "bytes", output_lines: kept.size,
                       first_line_exceeds_limit: false, total_lines: lines.size, total_bytes: content.bytesize,
                       max_lines: max_lines, max_bytes: max_bytes, last_line_partial: partial)
      end

      # Returns the lines to keep, whether the size limit stopped them, and
      # whether the first of them is only the end of a line.
      def self.last_lines(lines, max_lines, max_bytes)
        kept = [] #: Array[String]
        size = 0
        lines.reverse_each do |line|
          break if kept.size >= max_lines

          newline = kept.empty? ? 0 : 1
          if size + newline + line.bytesize > max_bytes
            room = max_bytes - size - newline
            # Blank lines alone would say nothing, so the end of this line is kept.
            cut = kept.empty? || (room.positive? && !blank?(line) && kept.all? { |other| blank?(other) })
            kept.unshift(last_bytes(line, room)) if cut
            return [kept, true, cut]
          end
          size += newline + line.bytesize
          kept.unshift(line)
        end
        [kept, false, false]
      end

      def self.blank?(line) = line.match?(/\A[[:space:]]*\z/)

      # The last +count+ bytes of +text+, starting at a whole character.
      def self.last_bytes(text, count)
        start = [text.bytesize - count, 0].max.to_i
        # Bytes 10xxxxxx continue a character.
        start += 1 while start < text.bytesize && text.getbyte(start).to_i & 0xC0 == 0x80
        text.byteslice(start, text.bytesize - start).to_s
      end

      # +text+ cut to MAX_LINE_CHARS, counted as Pi counts them: in UTF-16 units.
      def self.line(text)
        units = 0
        text.each_char.with_index do |char, index|
          units += char.ord > 0xFFFF ? 2 : 1
          return ["#{text[0, index]}... [truncated]", true] if units > MAX_LINE_CHARS
        end
        [text, false]
      end

      # A final newline ends the last line and does not start another.
      def self.lines(content)
        lines = content.split("\n", -1)
        lines.pop if content.end_with?("\n")
        lines
      end

      private_class_method :last_lines, :blank?, :last_bytes
    end
  end
end
