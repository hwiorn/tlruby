# frozen_string_literal: true

# The line diff behind edit's results, laid out as Pi does with jsdiff
# (packages/coding-agent/src/core/tools/edit-diff.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module Tools
    class LineDiff
      # Past this many changed lines the middle is shown as all removed and all
      # added: the search for a shorter script costs the square of it.
      MAX_DISTANCE = 2000

      # One line of either text, its newline included, and what became of it.
      class Line
        # @dynamic kind, text
        attr_reader :kind, :text

        def initialize(kind, text)
          @kind = kind
          @text = text
        end

        def changed? = @kind != :same
      end

      # @dynamic lines
      attr_reader :lines

      def initialize(before, after)
        @width = ([before.count("\n"), after.count("\n")].max.to_i + 1).to_s.size
        @lines = diff(before.lines, after.lines)
      end

      # The line of the new text where the first change is.
      def first_changed_line
        first = @lines.index(&:changed?)
        first && (first + 1)
      end

      # "+3 added", "-3 removed" and " 3 kept" lines, with long unchanged runs
      # left out.
      def numbered(context)
        old_number = new_number = 1
        output = [] #: Array[String]
        runs = @lines.chunk_while { |a, b| a.kind == b.kind }.to_a
        runs.each_with_index do |run, position|
          if run.fetch(0).changed?
            run.each do |line|
              added = line.kind == :added
              output << row(added ? "+" : "-", added ? new_number : old_number, line)
              added ? new_number += 1 : old_number += 1
            end
            next
          end

          head, tail = shown(run.size, context, position.positive?, position < runs.size - 1)
          run.each_with_index do |line, index|
            if index < head || index >= run.size - tail
              output << row(" ", old_number, line)
            elsif index == head && (head.positive? || tail.positive?)
              output << " #{" " * @width} ..."
            end
            old_number += 1
            new_number += 1
          end
        end
        output.join("\n")
      end

      def patch(path, context)
        added = removed = 0
        # A line that only one text has lies in a hunk, so those before a hunk
        # are those of the earlier hunks.
        written = hunks(context).map do |range|
          lines = @lines[range].to_a
          old_before = range.begin - added
          new_before = range.begin - removed
          added += lines.count { _1.kind == :added }
          removed += lines.count { _1.kind == :removed }
          hunk(lines, old_before, new_before)
        end
        "--- #{path}\n+++ #{path}\n#{written.join}"
      end

      private

      def row(sign, number, line) = "#{sign}#{number.to_s.rjust(@width)} #{line.text.delete_suffix("\n")}"

      # How many lines of an unchanged run to show at its start and at its end.
      def shown(size, context, after_change, before_change)
        head = after_change ? context : 0
        tail = before_change ? context : 0
        return [size, 0] if after_change && before_change && size <= context * 2

        [[head, size].min.to_i, [tail, size].min.to_i]
      end

      # The ranges of lines each hunk of a patch covers.
      def hunks(context)
        changes = @lines.each_index.select { |index| @lines.fetch(index).changed? }
        groups = changes.chunk_while { |a, b| b - a - 1 <= context * 2 }
        groups.map do |group|
          [group.fetch(0) - context, 0].max.to_i..[group.fetch(-1) + context, @lines.size - 1].min.to_i
        end
      end

      # +old_before+ and +new_before+ count the lines of each text before +lines+.
      def hunk(lines, old_before, new_before)
        old_count = lines.count { _1.kind != :added }
        new_count = lines.count { _1.kind != :removed }
        old_start = old_before + (old_count.zero? ? 0 : 1)
        new_start = new_before + (new_count.zero? ? 0 : 1)
        rows = lines.map { patch_row(_1) }.join
        "@@ -#{old_start},#{old_count} +#{new_start},#{new_count} @@\n#{rows}"
      end

      def patch_row(line)
        sign = { same: " ", removed: "-", added: "+" }.fetch(line.kind)
        return "#{sign}#{line.text}" if line.text.end_with?("\n")

        "#{sign}#{line.text}\n\\ No newline at end of file\n"
      end

      def diff(before, after)
        limit = [before.size, after.size].min.to_i
        head = 0
        head += 1 while head < limit && before[head] == after[head]
        tail = 0
        tail += 1 while tail < limit - head && before[-1 - tail] == after[-1 - tail]
        middle = changes(before[head, before.size - head - tail].to_a, after[head, after.size - head - tail].to_a)
        same = ->(lines) { lines.map { |line| Line.new(:same, line) } }
        same.call(before.first(head)) + removals_first(middle) + same.call(before.last(tail))
      end

      # Within one block of changes, what was removed is told before what was added.
      def removals_first(lines)
        lines.chunk_while { |a, b| a.changed? == b.changed? }.flat_map do |run|
          run.partition { |line| line.kind != :added }.flatten(1)
        end
      end

      # Myers' shortest edit script from +before+ to +after+.
      def changes(before, after)
        # With one side empty there is nothing to search for.
        trace = search(before, after) unless before.empty? || after.empty?
        unless trace
          return before.map { |line| Line.new(:removed, line) } + after.map { |line| Line.new(:added, line) }
        end

        walk_back(before, after, trace)
      end

      # For each distance, how far along +before+ each diagonal had got before
      # that step, or nil when the distance passes the limit. Written with plain
      # loops: it runs millions of times over a large file, and blocks and
      # method calls would double what it takes.
      def search(before, after)
        across = before.size
        down_to = after.size
        limit = [across + down_to, MAX_DISTANCE].min.to_i
        reached = Array.new((2 * limit) + 3, 0)
        middle = limit + 1
        trace = [] #: Array[Array[Integer]]
        distance = 0
        while distance <= limit
          trace << reached[middle - distance - 1, (2 * distance) + 3].to_a
          k = -distance
          while k <= distance
            at = middle + k
            down = k == -distance || (k != distance && reached.fetch(at - 1) < reached.fetch(at + 1))
            x = down ? reached.fetch(at + 1) : reached.fetch(at - 1) + 1
            y = x - k
            while x < across && y < down_to && before[x] == after[y]
              x += 1
              y += 1
            end
            reached[at] = x
            return trace if x >= across && y >= down_to

            k += 2
          end
          distance += 1
        end
        nil
      end

      def walk_back(before, after, trace)
        x = before.size
        y = after.size
        lines = [] #: Array[Line]
        (trace.size - 1).downto(1) do |distance|
          reached = trace.fetch(distance)
          at = ->(k) { reached.fetch(k + distance + 1) }
          k = x - y
          down = k == -distance || (k != distance && at.call(k - 1) < at.call(k + 1))
          previous_x = at.call(down ? k + 1 : k - 1)
          previous_y = previous_x - (down ? k + 1 : k - 1)
          while x > previous_x && y > previous_y
            x -= 1
            y -= 1
            lines << Line.new(:same, before.fetch(x))
          end
          lines << (x == previous_x ? Line.new(:added, after.fetch(previous_y)) : Line.new(:removed, before.fetch(previous_x)))
          x = previous_x
          y = previous_y
        end
        # What is left is shared by both, from the start.
        lines.concat(before.first(x).reverse.map { |line| Line.new(:same, line) })
        lines.reverse
      end
    end
  end
end
