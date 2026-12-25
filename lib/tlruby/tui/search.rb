# frozen_string_literal: true

# The keys, the choice of the first match at or below the place looked at, and
# the matching of runs of white space follow Pi's full screen search
# (packages/tui/src/alt-screen-search.ts and tui-alt-screen.ts at 9d2e941), MIT
# License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "scrollback"

module TLRuby
  module TUI
    # Finds text in a whole conversation, whatever the case of its letters, in
    # its lines before they are wrapped, so that a word broken over two rows is
    # found. It inflates one chunk at a time and keeps only how many matches
    # each chunk has. The caller drives it: every step scans one chunk, the one
    # looked at first.
    class Search
      # A match, from character +at+ of line +line+ to before character +upto+
      # of line +last+.
      Match = Data.define(:line, :at, :last, :upto)

      # The columns of row +row+ of the screen that a match takes.
      Mark = Data.define(:row, :from, :upto, :current)

      # What was found in one chunk. It is +final+ when the lines it was found
      # in can no longer change.
      Tally = Data.define(:count, :final)
      private_constant :Tally

      # +width+ answers call(cluster) with the cells a grapheme cluster takes.
      # The first match shown is the first one at or below line +from+, so that
      # a changed query can go on from the match on the screen.
      def initialize(scrollback, query, width:, from: scrollback.top_line)
        @scrollback = scrollback
        @width = width
        words = query.split(/[[:space:]]+/).reject(&:empty?)
        pattern = words.map { |word| Regexp.escape(word) }.join("[[:space:]]+")
        @pattern = (Regexp.new(pattern, Regexp::IGNORECASE) unless words.empty?)
        # The characters a match may need from the lines past the one it starts in.
        @reach = words.size > 1 ? words.sum(&:length) : 0
        @from = from
        @tallies = {} #: Hash[Integer, Tally]
        @revision = scrollback.revision
        # Chunks from the first one on that are known to be scanned.
        @scanned = 0
        @current = nil #: [Integer, Integer]?
        @held = nil #: [Integer, Integer, Array[Match]]?
      end

      # Scans one chunk. Returns whether nothing is left to scan.
      def step
        refresh
        chunk = pending
        scan(chunk) if chunk
        done?
      end

      def done?
        refresh
        pending.nil?
      end

      # The matches found so far.
      def count = @tallies.each_value.sum(&:count)

      # Which of them the current one is, counted from 1.
      def number
        chunk, ordinal = @current
        return unless chunk && ordinal

        @tallies.sum { |other, tally| other < chunk ? tally.count : 0 } + ordinal + 1
      end

      # What the search box says: nothing for a blank query, "3/12" or, with
      # chunks still to scan, "3/12+".
      def status
        return "" unless @pattern

        done = done?
        return done ? "No matches" : "Searching…" if count.zero?

        "#{number || "-"}/#{count}#{"+" unless done}"
      end

      def current
        current = @current or return
        chunk, ordinal = current
        held = @held
        unless held && held[0] == chunk && held[1] == @scrollback.revision
          found, = matches(chunk)
          held = @held = [chunk, @scrollback.revision, found]
        end
        held[2][ordinal]
      end

      def next_match = move(1)

      def previous_match = move(-1)

      # Where the matches are on the rows +shown+.
      def marks(shown)
        first = shown.first
        return [] unless @pattern && first

        start = first.line - before(first.line)
        found, = find(start, shown.fetch(-1).line - start + 1)
        chosen = current
        shown.flat_map.with_index do |drawn, row|
          found.filter_map { |match| mark(drawn, row, match, match == chosen) }
        end
      end

      private

      def chunks = (@scrollback.size + Scrollback::CHUNK - 1) / Scrollback::CHUNK

      # Forgets what was found in lines that have changed since.
      def refresh
        return if @revision == @scrollback.revision

        @revision = @scrollback.revision
        @scanned = 0
        @tallies.delete_if { |_, tally| !tally.final }
        chunk, = @current
        @current = nil if chunk && chunk >= chunks
      end

      # The next chunk to scan: from the one looked at to the end, then those
      # before it.
      def pending
        total = chunks
        return unless @pattern && total.positive?

        start = (@from / Scrollback::CHUNK).clamp(0, total - 1)
        @scanned += 1 while @scanned < total && @tallies.key?((start + @scanned) % total)
        (start + @scanned) % total if @scanned < total
      end

      def scan(chunk)
        found, final = matches(chunk)
        @tallies[chunk] = Tally.new(count: found.size, final: final)
        held, ordinal = @current
        if held == chunk && ordinal
          @current = ([chunk, ordinal.clamp(0, found.size - 1)] unless found.empty?)
        end
        choose(chunk, found) unless @current
        fall_back unless @current || pending
      end

      # The first match at or below the place looked at.
      def choose(chunk, found)
        start = (@from / Scrollback::CHUNK).clamp(0, chunks - 1)
        ordinal = found.index { |match| chunk != start || match.line >= @from }
        @current = [chunk, ordinal] if ordinal
      end

      # Every match is above the place looked at, in the chunk it starts in.
      def fall_back
        chunk, = @tallies.select { |_, tally| tally.count.positive? }.min_by(&:first)
        @current = [chunk, 0] if chunk
      end

      # Goes to the next match, or the one before, around the ends. It stays
      # where it is rather than pass over lines not scanned yet.
      def move(way)
        refresh
        chunk, ordinal = @current
        return current unless chunk && ordinal

        tally = @tallies[chunk] or return current
        if (ordinal + way).between?(0, tally.count - 1)
          @current = [chunk, ordinal + way]
          return current
        end

        total = chunks
        1.upto(total) do |offset|
          other = (chunk + (way * offset)) % total
          there = @tallies[other] or break
          next if there.count.zero?

          @current = [other, way.positive? ? 0 : there.count - 1]
          break
        end
        current
      end

      def matches(chunk) = find(chunk * Scrollback::CHUNK, Scrollback::CHUNK)

      # The matches that start in the +count+ lines from +first+ on, and whether
      # what they were looked for in can no longer change.
      def find(first, count)
        pattern = @pattern
        own = @scrollback.texts(first, count)
        extra, complete = after(first + own.size)
        lines = own + extra
        text = lines.join("\n")
        found = [] #: Array[Match]
        line = start = from = 0
        while pattern && (at = text.byteindex(pattern, from))
          from = at + Regexp.last_match.to_s.bytesize
          while at >= start + lines.fetch(line).bytesize + 1
            start += lines.fetch(line).bytesize + 1
            line += 1
          end
          break if line >= own.size

          last = line
          last_start = start
          while from > last_start + lines.fetch(last).bytesize
            last_start += lines.fetch(last).bytesize + 1
            last += 1
          end
          found << Match.new(line: first + line, at: lines.fetch(line).byteslice(0, at - start).to_s.length,
                             last: first + last,
                             upto: lines.fetch(last).byteslice(0, from - last_start).to_s.length)
        end
        [found, complete && first + count + extra.size <= @scrollback.sealed]
      end

      # The lines from +index+ on that a match starting above them may need, and
      # whether there were enough of them.
      def after(index)
        taken = [] #: Array[String]
        seen = 0
        while seen < @reach
          batch = @scrollback.texts(index + taken.size, 8)
          break if batch.empty?

          batch.each do |text|
            break if seen >= @reach

            taken << text
            seen += text.delete(" ").length
          end
        end
        [taken, seen >= @reach]
      end

      # How many lines above +index+ a match that reaches it may start in.
      def before(index)
        start = index
        seen = 0
        while seen < @reach && start.positive?
          start -= 1
          seen += @scrollback.texts(start, 1).fetch(0).delete(" ").length
        end
        index - start
      end

      def mark(shown, row, match, current)
        return unless shown.line.between?(match.line, match.last)

        stop = shown.at + shown.length
        from = (shown.line == match.line ? match.at : 0).clamp(shown.at, stop)
        upto = (shown.line == match.last ? match.upto : stop).clamp(shown.at, stop)
        return unless from < upto

        text = shown.runs.map(&:first).join
        Mark.new(row: row, from: column(text, shown.lead + from - shown.at),
                 upto: column(text, shown.lead + upto - shown.at), current: current)
      end

      def column(text, characters) = text[0, characters].to_s.each_grapheme_cluster.sum { |one| @width.call(one) }
    end
  end
end
