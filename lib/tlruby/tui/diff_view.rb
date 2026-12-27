# frozen_string_literal: true

# How a numbered diff is coloured and its changed words are marked is Pi's
# (packages/coding-agent/src/modes/interactive/components/diff.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../modes/print"
require_relative "../tools/line_diff"

module TLRuby
  module TUI
    # A diff as text and the theme role each part is drawn in: the numbered diff
    # of what edit and write did, and unified diffs, in the output of a command
    # or in a block of an answer. The screen and /export both draw from this.
    module DiffView
      NUMBERED = /\A([+\- ])( *\d*) (.*)\z/
      WORD = /\s+|[[:word:]]+|[^\s[:word:]]/
      # Comparing two lines costs the square of the words between the ends they
      # share. A pair with more of them than APART_UP_TO gets no marks, and the
      # pairs of one diff are compared until WORK_UP_TO is spent, each word read
      # and each square counting against it. Longer lines are not even read.
      BYTES_UP_TO = 10_000
      APART_UP_TO = 1000
      WORK_UP_TO = 1_000_000
      SIGNS = { "+" => :added, "-" => :removed }.freeze
      HUNK = /\A@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@/
      # What git says of a file between "diff --git" and its hunks.
      EXTENDED = /\A(?:index |old mode |new mode |new file mode |deleted file mode |similarity index |
                       dissimilarity index |rename from |rename to |copy from |copy to |Binary files )/x

      # +line+ as it may reach the screen: no control character, tabs as spaces.
      def self.clean(line) = Modes::Print.clean(line).gsub("\t", "   ")

      # The rows of the numbered +diff+ of an edit or a write. Where one line
      # took the place of one other, the words that changed are marked.
      def self.numbered(diff)
        rows = diff.split("\n").map { |line| row(clean(line)) }
        left = WORK_UP_TO
        lone_pairs(rows).each do |at|
          break unless left.positive?

          left = mark_words(rows, at, left)
        end
        rows
      end

      # How many lines +rows+ add and how many they remove.
      def self.counts(rows)
        roles = rows.map { |row| row.fetch(0).fetch(1) }
        [roles.count(:added), roles.count(:removed)]
      end

      # The role of each of +lines+ that belongs to a unified diff, nil for the
      # others. A diff is told by a hunk header and the lines it counts, never
      # by a first + or - alone.
      def self.unified(lines)
        roles = Array.new(lines.size) #: Array[Symbol?]
        at = 0
        at = hunk(lines, at, roles) || headers(lines, at, roles) || (at + 1) while at < lines.size
        roles
      end

      # The role of +line+ in a block that was marked as a diff, and the lines
      # its hunk has still to show. Outside a hunk the first character tells.
      def self.fenced(line, left)
        step = left && inside(line, left)
        return step if step && left != [0, 0]
        return [:accent, announced(line)] if line.start_with?("@@")
        return [:strong, nil] if line.start_with?("diff --git ", "--- ", "+++ ")

        [SIGNS[line[0].to_s], nil]
      end

      def self.row(line)
        found = NUMBERED.match(line)
        return [["", :muted], [line, :muted]] unless found

        role = SIGNS.fetch(found[1].to_s, :muted)
        [["#{found[1]}#{found[2]} ", role], [found[3].to_s, role]]
      end

      # Where a removed line that stands alone is followed by an added one that
      # stands alone.
      def self.lone_pairs(rows)
        pairs = [] #: Array[Integer]
        n = rows.size
        i = 0
        while i + 1 < n
          if rows.fetch(i).fetch(0).fetch(1) == :removed &&
             rows.fetch(i + 1).fetch(0).fetch(1) == :added &&
             (i == 0 || rows.fetch(i - 1).fetch(0).fetch(1) != :removed) &&
             (i + 2 >= n || rows.fetch(i + 2).fetch(0).fetch(1) != :added)
            pairs << i
            i += 2
          else
            i += 1
          end
        end
        pairs
      end

      # Marks the changed words of the pair of lines at +at+ of +rows+ where the
      # bounds allow, and returns what is left of +left+.
      def self.mark_words(rows, at, left)
        removed = rows.fetch(at)
        added = rows.fetch(at + 1)
        removed_text = removed.fetch(1).fetch(0)
        added_text = added.fetch(1).fetch(0)
        return left if removed_text.bytesize > BYTES_UP_TO || added_text.bytesize > BYTES_UP_TO

        before = removed_text.scan(WORD) #: Array[String]
        after = added_text.scan(WORD) #: Array[String]
        left -= before.size + after.size
        limit = before.size < after.size ? before.size : after.size
        head = 0
        head += 1 while head < limit && before[head] == after[head]
        tail = 0
        tail += 1 while tail < limit - head && before[-1 - tail] == after[-1 - tail]
        apart = before.size + after.size - (2 * (head + tail))
        return left if apart > APART_UP_TO || apart * apart > left

        mid_before = before[head, before.size - head - tail] || []
        mid_after = after[head, after.size - head - tail] || []
        before_str = mid_before.empty? ? "" : "#{mid_before.join("\n")}\n"
        after_str = mid_after.empty? ? "" : "#{mid_after.join("\n")}\n"
        tokens = Tools::LineDiff.new(before_str, after_str).lines
        prefix = head > 0 ? before[0, head].to_a.join : ""
        suffix = tail > 0 ? before[before.size - tail, tail].to_a.join : ""

        rem_tokens = [] #: Array[Tools::LineDiff::Line]
        add_tokens = [] #: Array[Tools::LineDiff::Line]
        tokens.each do |token|
          rem_tokens << token unless token.kind == :added
          add_tokens << token unless token.kind == :removed
        end
        rows[at] = [removed.fetch(0), *wrap_ends(side(rem_tokens, :removed, :removed_word), prefix, suffix, :removed)]
        rows[at + 1] = [added.fetch(0), *wrap_ends(side(add_tokens, :added, :added_word), prefix, suffix, :added)]
        left - (apart * apart)
      end

      def self.wrap_ends(parts, prefix, suffix, role)
        out = [] #: Array[part]
        if !prefix.empty?
          first = parts.first
          if first && first.fetch(1) == role
            out << ["#{prefix}#{first.fetch(0)}", role]
            out.concat(parts[1..].to_a)
          else
            out << [prefix, role]
            out.concat(parts)
          end
        else
          out.concat(parts)
        end
        if !suffix.empty?
          last = out.last
          if last && last.fetch(1) == role
            out[-1] = ["#{last.fetch(0)}#{suffix}", role]
          else
            out << [suffix, role]
          end
        end
        out
      end

      # How many words of both lines are left once the ends they share are put
      # aside.
      def self.apart(before, after)
        limit = [before.size, after.size].min.to_i
        head = 0
        head += 1 while head < limit && before[head] == after[head]
        tail = 0
        tail += 1 while tail < limit - head && before[-1 - tail] == after[-1 - tail]
        before.size + after.size - (2 * (head + tail))
      end

      # One side of two compared lines as parts. White space before the first
      # changed word, such as a new indentation, is not marked.
      def self.side(tokens, role, word)
        marked = false
        out = [] #: Array[part]
        cur_text = +""
        cur_role = nil #: Symbol?
        tokens.each do |token|
          text = token.text.chomp
          changed = token.changed? && (marked || !text.strip.empty?)
          marked ||= changed
          r = changed ? word : role
          if cur_role == r
            cur_text << text
          else
            out << [cur_text, cur_role] if cur_role
            cur_text = +text
            cur_role = r
          end
        end
        out << [cur_text, cur_role] if cur_role
        out
      end

      def self.announced(line)
        found = HUNK.match(line)
        found && [Integer(found[1] || "1", 10), Integer(found[2] || "1", 10)]
      end

      # One line in a hunk with +left+ lines to show: its role and what is left
      # then, or nil for a line that is no part of the hunk.
      def self.inside(line, left)
        old, new = left
        role = SIGNS[line[0].to_s]
        case line[0]
        when " ", nil then old, new = old - 1, new - 1
        when "-" then old -= 1
        when "+" then new -= 1
        when "\\" then role = :muted
        else return
        end
        [role, [old, new]] unless old.negative? || new.negative?
      end

      # Whether a hunk header with a line of its hunk stands at +at+.
      def self.hunk?(lines, at)
        left = announced(lines[at].to_s)
        !!(left && lines[at + 1] && inside(lines.fetch(at + 1), left))
      end

      # Gives the hunk at +at+ its roles and returns where it ends, nil when none
      # starts there. A hunk that was cut goes as far as it was shown.
      def self.hunk(lines, at, roles)
        return unless hunk?(lines, at)

        left = announced(lines.fetch(at)) #: left
        roles[at] = :accent
        after = at + 1
        while after < lines.size && (step = inside(lines.fetch(after), left))
          roles[after], left = step
          after += 1
        end
        after
      end

      # The same for the lines that name the files before a hunk, or a change
      # git tells of without one, such as a new name.
      def self.headers(lines, at, roles)
        git = lines.fetch(at).start_with?("diff --git ")
        after = git ? at + 1 : at
        after += 1 while git && lines[after]&.match?(EXTENDED)
        named = lines[after]&.start_with?("--- ") && lines[after + 1]&.start_with?("+++ ") && hunk?(lines, after + 2)
        after += 2 if named
        return if after <= (git ? at + 1 : at)

        roles.fill(:strong, at...after)
        after
      end

      private_class_method :row, :lone_pairs, :mark_words, :wrap_ends, :apart, :side, :announced, :inside, :hunk?, :hunk, :headers
    end
  end
end
