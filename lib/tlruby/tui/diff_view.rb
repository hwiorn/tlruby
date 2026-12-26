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
      # Lines of more bytes than this are not compared word by word.
      WORDS_UP_TO = 2000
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
        lone_pairs(rows).each { |at| rows[at], rows[at + 1] = mark_words(rows.fetch(at), rows.fetch(at + 1)) }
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
        roles = rows.map { |row| row.fetch(0).fetch(1) }
        runs = (0...roles.size).chunk_while { |one, two| roles[one] == roles[two] }.to_a
        runs.each_cons(2).filter_map do |one, two|
          first = one.to_a.fetch(0)
          next unless one.to_a.size == 1 && two.to_a.size == 1

          first if roles[first] == :removed && roles[two.to_a.fetch(0)] == :added
        end
      end

      def self.mark_words(removed, added)
        texts = [removed, added].map { |row| row.fetch(1).fetch(0) }
        return [removed, added] if texts.any? { |text| text.bytesize > WORDS_UP_TO }

        before, after = texts.map { |text| text.scan(WORD).map { |token| "#{token}\n" }.join }
        tokens = Tools::LineDiff.new(before.to_s, after.to_s).lines
        [[removed.fetch(0), *side(tokens.reject { |token| token.kind == :added }, :removed, :removed_word)],
         [added.fetch(0), *side(tokens.reject { |token| token.kind == :removed }, :added, :added_word)]]
      end

      # One side of two compared lines as parts. White space before the first
      # changed word, such as a new indentation, is not marked.
      def self.side(tokens, role, word)
        marked = false
        parts = tokens.map do |token|
          text = token.text.chomp
          changed = token.changed? && (marked || !text.strip.empty?)
          marked ||= changed
          [text, changed ? word : role] #: part
        end
        parts.chunk_while { |one, two| one.last == two.last }.map do |run|
          [run.map(&:first).join, run.fetch(0).last] #: part
        end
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

      private_class_method :row, :lone_pairs, :mark_words, :side, :announced, :inside, :hunk?, :hunk, :headers
    end
  end
end
