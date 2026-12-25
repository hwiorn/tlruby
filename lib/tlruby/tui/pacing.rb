# frozen_string_literal: true

module TLRuby
  module TUI
    # How much of one text of an answer is shown at a moment. Text arrives in
    # uneven lumps and appears evenly, never later than LIMIT_SECONDS after it
    # arrived and at once when more than LINES lines arrived in that time.
    # What is shown depends only on what was pushed and on the time asked, so
    # frames that are skipped change nothing. Only drawing uses it: the message
    # itself is left as it is.
    class Pacing
      LIMIT_SECONDS = 0.12
      LINES = 8
      # How far back from a cut the line it is in is looked for, and how far
      # ahead a character made of several is read, in bytes.
      LOOKBACK = 4096
      AHEAD = 64
      # The start of a line that may still turn into a mark of Markdown.
      BARE = /\A[ \t]*(?:`{1,3}|~{1,3}|\#{1,6}|[-*+]|\d{1,9}[.)]?)?[ \t]*\z/
      # A line that opens or closes a code block: its backticks are no code span.
      FENCE = /\A {0,3}(?:```|~~~)/

      # +even+ false shows everything as it arrives, for a screen that is not to
      # move.
      def initialize(even: true)
        @even = even
        @text = "" #: String
        # The bytes shown when the last push came, when it came and where it
        # ended: what is between them appears over LIMIT_SECONDS.
        @from = @to = 0
        @began = 0.0
        # Where the pushes of the last LIMIT_SECONDS ended, and the end of what
        # is older than that.
        @recent = [] #: Array[[Float, Integer]]
        @older = 0
      end

      # +text+ is everything of the block that has arrived by +at+. It is kept,
      # not copied, so it may grow afterwards but only at its end. True when its
      # length is not what it was at the last push.
      def push(text, at:)
        size = text.bytesize
        if size == @to
          @text = text
          return false
        end

        from = [position(at), size].min.to_i
        replaced if size < @to
        forget(at)
        @text = text
        from = size unless @even && text.byteslice(@older, size - @older).to_s.b.count("\n") <= LINES
        @from = from
        @began = at
        @to = size
        @recent << [at, size]
        true
      end

      # Everything, from now on: at the end of the answer, on a cancel or an
      # error and before a tool line. +text+ is the final text when the message
      # replaces what was streamed.
      def finish(text = @text)
        replaced
        @from = @to = @older = text.bytesize
        @text = text
        text.byteslice(0, @to).to_s
      end

      # A string of its own, which does not grow with the text behind it.
      def shown(at) = @text.byteslice(0, position(at)).to_s

      # The time from which shown is everything, 0.0 when nothing waits.
      def settles = @from < @to ? @began + LIMIT_SECONDS : 0.0

      private

      def replaced
        @recent.clear
        @older = 0
      end

      def forget(at)
        while (oldest = @recent.first) && oldest.first + LIMIT_SECONDS <= at
          @older = oldest.last
          @recent.shift
        end
      end

      # The bytes shown at +at+: what was shown before, what has come on since
      # at an even speed, and everything that has waited LIMIT_SECONDS.
      def position(at)
        [whole(@from), unmarked(boundary(planned(at))), boundary(overdue(at))].max.to_i
      end

      def planned(at)
        return @to if at >= @began + LIMIT_SECONDS

        @from + ((@to - @from) * ((at - @began) / LIMIT_SECONDS).clamp(0.0, 1.0)).floor
      end

      def overdue(at)
        found = @recent.reverse_each.find { |pushed, _| pushed + LIMIT_SECONDS <= at }
        found ? found.last : @older
      end

      # +upto+ or the nearest place before it that is between two characters.
      def whole(upto)
        size = @text.bytesize
        return complete(size) if upto >= size

        upto -= 1 while upto.positive? && continuation?(upto)
        upto
      end

      # The end of the text, without a character of which only some bytes came.
      def complete(size)
        start = size - 1
        start -= 1 while start.positive? && size - start < 4 && continuation?(start)
        return 0 if start.negative?

        lead = @text.getbyte(start).to_i
        needed = if lead >= 0xF0 then 4
                 elsif lead >= 0xE0 then 3
                 else lead >= 0xC0 ? 2 : 1
                 end
        size - start < needed ? start : size
      end

      def continuation?(index) = @text.getbyte(index).to_i & 0xC0 == 0x80

      # +upto+ or the nearest place before it that is between two graphemes.
      # Reading starts at the last space or line end, where one always begins.
      def boundary(upto)
        upto = whole(upto)
        return upto if upto.zero? || upto == @text.bytesize

        low = whole([upto - LOOKBACK, 0].max.to_i)
        around = @text.byteslice(low, whole(upto + AHEAD) - low).to_s.b
        line = around.rindex("\n", upto - low - 1) if upto > low
        start = [around.rindex(" ", upto - low), line&.succ].compact.max || 0
        found = low + start
        around.byteslice(start..).to_s.force_encoding(Encoding::UTF_8).each_grapheme_cluster do |cluster|
          break if found + cluster.bytesize > upto

          found += cluster.bytesize
        end
        found
      end

      # +upto+, or before a mark of which only a part would be shown: the start
      # of a line that is only a mark so far, or a code span that is still open.
      def unmarked(upto)
        low = whole([upto - LOOKBACK, 0].max.to_i)
        head = @text.byteslice(low, upto - low).to_s.b
        newline = head.rindex("\n")
        return upto unless newline || low.zero?

        start = newline ? newline + 1 : 0
        line = head.byteslice(start..).to_s
        return low + start if BARE.match?(line)
        return upto if FENCE.match?(line) || line.count("`").even?

        low + start + line.rindex("`").to_i
      end
    end
  end
end
