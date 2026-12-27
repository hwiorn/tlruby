# frozen_string_literal: true

# Adapted from Pi's edit matching and diffs
# (packages/coding-agent/src/core/tools/edit-diff.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "line_diff"

module TLRuby
  module Tools
    # Finds the edits of one call in a file and applies them together. All text
    # here is UTF-8, and places in it are counted in bytes.
    module EditDiff
      # Whitespace JavaScript trims from the end of a line.
      TRAILING_SPACE = /[\t\v\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]+\z/
      ASCII_TRAILING_SPACE = /[ \t\v\f\r]+(?=\n|\z)/
      CONTEXT_LINES = 4

      # One part of a text to be replaced.
      class Replacement
        # @dynamic index, length, text, edit
        attr_reader :index, :length, :text, :edit

        def initialize(index:, length:, text:, edit: 0)
          @index = index
          @length = length
          @text = text
          @edit = edit
        end

        def stop = @index + @length
      end

      def self.normalize_to_lf(text) = text.include?("\r") ? text.gsub("\r\n", "\n").tr("\r", "\n") : text

      # Text with the differences a model does not see taken away: compatibility
      # forms, trailing space, curly quotes, dashes and odd spaces.
      def self.normalize_for_fuzzy_match(text)
        if text.ascii_only?
          return text unless text.match?(ASCII_TRAILING_SPACE)

          return text.gsub(ASCII_TRAILING_SPACE, "")
        end

        text.unicode_normalize(:nfkc).split("\n", -1).map { |line| line.sub(TRAILING_SPACE, "") }.join("\n")
            .tr("\u2018\u2019\u201A\u201B", "'")
            .tr("\u201C\u201D\u201E\u201F", '"')
            .gsub(/[\u2010-\u2015\u2212]/, "-")
            .gsub(/[\u00A0\u2002-\u200A\u202F\u205F\u3000]/, " ")
      end

      # Applies +edits+ to +content+, whose lines end in LF. Every edit is
      # matched against the content as it was. Returns the new content and the
      # replacements that make it, or raises without applying any.
      def self.apply(content, edits, path)
        pairs = edits.map do |edit|
          [normalize_to_lf(edit.fetch("oldText")), normalize_to_lf(edit.fetch("newText"))] #: [String, String]
        end
        pairs.each_with_index do |(old, _), number|
          raise "#{edit_name(number, pairs.size)}oldText must not be empty in #{path}." if old.empty?
        end
        # One fuzzy match moves every edit into the normalized text.
        fuzzy = pairs.any? { |old, _| !content.include?(old) && locate(content, old) }
        base = fuzzy ? normalize_for_fuzzy_match(content) : content
        matched = match(base, pairs, path)
        replacements = fuzzy ? widen_to_lines(content, base, matched) : matched
        changed = replace(content, replacements)
        raise unchanged(path, pairs.size) if changed == content

        [changed, replacements]
      end

      # Puts the replacements, made in the LF form of +original+, into
      # +original+ itself, so that untouched lines keep their line endings.
      def self.apply_to_original(original, replacements)
        # Where each CRLF is in the normalized text.
        pairs = [] #: Array[Integer]
        position = 0
        while (found = original.byteindex("\r\n", position))
          pairs << (found - pairs.size)
          position = found + 2
        end
        in_original = ->(offset) { offset + (pairs.bsearch_index { |at| at >= offset } || pairs.size) }
        splice(original, replacements, in_original)
      end

      def self.splice(original, replacements, in_original)
        result = "".b
        position = 0
        replacements.each do |replacement|
          start = in_original.call(replacement.index)
          join(result, original.byteslice(position, start - position).to_s)
          join(result, replacement.text.gsub("\n", line_ending(original, start)))
          position = in_original.call(replacement.stop)
        end
        join(result, original.byteslice(position, original.bytesize - position).to_s)
        result.force_encoding(Encoding::UTF_8)
      end

      # A CR before a seam and an LF after it would read as one line break.
      def self.join(result, part)
        return if part.empty?

        result << "\n" if result.end_with?("\r") && part.start_with?("\n")
        result << part.b
      end

      # The ending of the line at +offset+, or of the line before when the last
      # line has none. A lone CR counts only in a file without any LF.
      def self.line_ending(content, offset)
        newline = content.byteindex("\n", offset) || content.byterindex("\n", offset)
        return content.include?("\r") ? "\r" : "\n" unless newline

        newline.positive? && content.getbyte(newline - 1) == 13 ? "\r\n" : "\n"
      end

      # Where +old+ is in +content+, exactly or else after normalizing both.
      # Returns the offset and length in the text it was found in.
      def self.locate(content, old)
        index = content.byteindex(old)
        return [index, old.bytesize] if index

        wanted = normalize_for_fuzzy_match(old)
        index = normalize_for_fuzzy_match(content).byteindex(wanted)
        index && [index, wanted.bytesize]
      end

      def self.match(base, pairs, path)
        searched = normalize_for_fuzzy_match(base)
        matched = pairs.each_with_index.map do |(old, new), number|
          index = base.byteindex(old)
          length = old.bytesize if index
          unless index && length
            wanted = normalize_for_fuzzy_match(old)
            index = searched.byteindex(wanted)
            length = wanted.bytesize if index
          end
          raise not_found(path, number, pairs.size) unless index && length

          occurrences = count_occurrences(searched, normalize_for_fuzzy_match(old))
          raise duplicate(path, number, pairs.size, occurrences) if occurrences > 1

          Replacement.new(index: index, length: length, text: new, edit: number)
        end
        matched.sort_by!(&:index)
        matched.drop(1).each_with_index do |after, position|
          before = matched.fetch(position)
          next if before.stop <= after.index

          raise "edits[#{before.edit}] and edits[#{after.edit}] overlap in #{path}. " \
                "Merge them into one edit or target disjoint regions."
        end
        matched
      end

      def self.count_occurrences(text, needle)
        step = needle.bytesize
        return 0 if step.zero?

        count = 0
        pos = 0
        while (found = text.byteindex(needle, pos))
          count += 1
          pos = found + step
        end
        count
      end

      # Rewrites matches in the normalized +base+ as replacements of whole lines
      # of +content+, so that only the lines an edit touches are normalized.
      def self.widen_to_lines(content, base, matched)
        lines = spans(content)
        base_lines = spans(base)
        groups = [] #: Array[[Integer, Integer, Array[Replacement]]]
        matched.each do |replacement|
          first = base_lines.bsearch_index { |_, stop| stop > replacement.index }.to_i
          last = first
          last += 1 while base_lines.fetch(last).fetch(1) < replacement.stop
          group = groups.last
          if group && first < group[1]
            groups[-1] = [group[0], last + 1 > group[1] ? last + 1 : group[1], group[2] << replacement]
          else
            groups << [first, last + 1, [replacement]]
          end
        end
        groups.map { |first, stop, replacements| whole_lines(lines, base, base_lines, first...stop, replacements) }
      end

      def self.whole_lines(lines, base, base_lines, range, replacements)
        from = base_lines.fetch(range.begin).fetch(0)
        block = base.byteslice(from, base_lines.fetch(range.end - 1).fetch(1) - from).to_s
        inside = replacements.map do |replacement|
          Replacement.new(index: replacement.index - from, length: replacement.length, text: replacement.text)
        end
        start = lines.fetch(range.begin).fetch(0)
        Replacement.new(index: start, length: lines.fetch(range.end - 1).fetch(1) - start,
                        text: replace(block, inside))
      end

      # The start and end of every line, its newline included.
      def self.spans(text)
        offset = 0
        text.each_line.map do |line|
          start = offset
          offset += line.bytesize
          [start, offset]
        end
      end

      def self.replace(text, replacements)
        replacements.reverse_each.reduce(text) do |result, replacement|
          after = result.byteslice(replacement.stop, result.bytesize - replacement.stop).to_s
          result.byteslice(0, replacement.index).to_s + replacement.text + after
        end
      end

      # What a result tells about the change: a numbered diff for the screen, a
      # unified patch, and the first line that differs.
      def self.describe(path, before, after)
        diff = LineDiff.new(before, after)
        { diff: diff.numbered(CONTEXT_LINES), patch: diff.patch(path, CONTEXT_LINES),
          firstChangedLine: diff.first_changed_line }
      end

      def self.edit_name(number, total) = total == 1 ? "" : "edits[#{number}]."

      def self.not_found(path, number, total)
        if total == 1
          return "Could not find the exact text in #{path}. The old text must match exactly including all " \
                 "whitespace and newlines."
        end

        "Could not find edits[#{number}] in #{path}. The oldText must match exactly including all whitespace " \
          "and newlines."
      end

      def self.duplicate(path, number, total, occurrences)
        if total == 1
          return "Found #{occurrences} occurrences of the text in #{path}. The text must be unique. Please provide " \
                 "more context to make it unique."
        end

        "Found #{occurrences} occurrences of edits[#{number}] in #{path}. Each oldText must be unique. Please " \
          "provide more context to make it unique."
      end

      def self.unchanged(path, total)
        return "No changes made to #{path}. The replacements produced identical content." unless total == 1

        "No changes made to #{path}. The replacement produced identical content. This might indicate an issue with " \
          "special characters or the text not existing as expected."
      end

      private_class_method :splice, :join, :line_ending, :locate, :match, :count_occurrences, :widen_to_lines, :whole_lines, :spans,
                           :replace, :edit_name, :not_found, :duplicate, :unchanged
    end
  end
end
