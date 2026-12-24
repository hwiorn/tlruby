# frozen_string_literal: true

# Adapted from Pi (packages/coding-agent/src/core/tools/truncate.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module Tools
    module Truncate
      MAX_LINES = 2000
      MAX_BYTES = 50 * 1024

      class Truncation
        # @dynamic content, truncated_by, total_lines, total_bytes, output_lines
        # @dynamic first_line_exceeds_limit, max_lines, max_bytes
        attr_reader :content, :truncated_by, :total_lines, :total_bytes, :output_lines,
                    :first_line_exceeds_limit, :max_lines, :max_bytes

        def initialize(content:, truncated_by:, total_lines:, total_bytes:, output_lines:,
                       first_line_exceeds_limit:, max_lines:, max_bytes:)
          @content = content
          @truncated_by = truncated_by
          @total_lines = total_lines
          @total_bytes = total_bytes
          @output_lines = output_lines
          @first_line_exceeds_limit = first_line_exceeds_limit
          @max_lines = max_lines
          @max_bytes = max_bytes
        end

        def truncated = !@truncated_by.nil?

        # The shape Pi keeps in a tool result's details.
        def to_h
          { content: @content, truncated: truncated, truncatedBy: @truncated_by, totalLines: @total_lines,
            totalBytes: @total_bytes, outputLines: @output_lines, outputBytes: @content.bytesize,
            lastLinePartial: false, firstLineExceedsLimit: @first_line_exceeds_limit,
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

      # A final newline ends the last line and does not start another.
      def self.lines(content)
        lines = content.split("\n", -1)
        lines.pop if content.end_with?("\n")
        lines
      end
    end
  end
end
