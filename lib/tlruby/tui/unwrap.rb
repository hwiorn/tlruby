# frozen_string_literal: true

module TLRuby
  module TUI
    # Takes out the line breaks that the width of a screen put into copied
    # text. Terminals and programs cut at a column, so a break is one of theirs
    # when the next word would not have fitted before it. Everything that has a
    # shape of its own is left alone, and so is all of a text in doubt. It
    # reads each line a few times only, and draws nothing.
    module Unwrap
      # +breaks+ is how many line breaks were taken out of the text.
      Joined = Data.define(:text, :breaks)

      # No screen that text is copied from is narrower, in cells.
      NARROWEST = 40
      # A single break says little about the width, so it needs a wider one.
      NARROWEST_ALONE = 55
      # This many full lines, and no other, are not chance: the text is cut at
      # the column. In words wrapped text two often look so.
      COLUMN_BREAKS = 3
      # A text of more lines than this is a file or a log, not prose that a
      # screen cut, and is left alone: it also keeps the time short.
      MOST_LINES = 30_000
      # Indented this much more than the rest is code.
      CODE_INDENT = 4

      # East Asian wide and full width characters, and emoji.
      WIDE = Regexp.new("[\\u1100-\\u115F\\u2E80-\\u303E\\u3041-\\u33FF\\u3400-\\u4DBF\\u4E00-\\u9FFF" \
                        "\\uA000-\\uA4CF\\uA960-\\uA97F\\uAC00-\\uD7A3\\uF900-\\uFAFF\\uFE10-\\uFE19" \
                        "\\uFE30-\\uFE6F\\uFF00-\\uFF60\\uFFE0-\\uFFE6\\u{1F300}-\\u{1F64F}" \
                        "\\u{1F900}-\\u{1F9FF}\\u{20000}-\\u{3FFFD}]")
      # A text of nothing but ASCII and Korean syllables. ONLY_THOSE says the
      # same of a set of characters that String#count takes.
      HANGUL_AND_ASCII = /\A[\x00-\x7F가-힣]*+\z/
      ONLY_THOSE = "^\u0000-\u007F가-힣"
      NO_WIDTH = /[\p{Mn}\p{Me}\p{Cf}\u1160-\u11FF\uD7B0-\uD7FF]/
      HANGUL = /\A[가-힣]/

      # A diff, or a text that is one JSON value: every break of it counts.
      DIFF = /^(?:@@ [^\n]*@@|diff --git |--- a\/|\+\+\+ b\/)/
      # DIFF cannot match a text that holds none of these, and they are found
      # far faster.
      DIFF_MARKS = ["@@ ", "diff --git ", "--- a/", "+++ b/"].freeze
      # A line that opens or closes a code block: how far it is set in, its
      # marks, and what stands after them.
      FENCE = /\A( *)(`{3,}|~{3,})(.*)/
      ITEM = /\A(?:[-*+•◦‣▪⏺●○]|\d{1,3}[.)]|[a-zA-Z][.)]|\[[ xX]\])(?: +|\z)/
      # A heading, a quote, a row of a table or a rule.
      SHAPED_START = /\A(?:\#{1,6} |>|\||[=\-_*~.]{3,}\z)/
      BOX = /[\u2500-\u257F]/
      BARS = /\|[^|\n]*\|/
      # Columns that are set apart, and a line of contents.
      ALIGNED = /\S {3,}\S/
      LEADERS = /\.{4,} *\d+\z/
      # A line that begins something of its own: of a log, of a shell session,
      # of a file listing or an address.
      BEGINNING = %r{\A(?:
        \[?\d{4}-\d\d-\d\d | \[?\d{1,2}:\d\d | \[[A-Z]+\] |
        (?:TRACE|DEBUG|INFO|NOTICE|WARN|WARNING|ERROR|FATAL)\b |
        (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\ +\d{1,2}\ \d\d: |
        [$%❯➜]\ | [^\ \n]*@[\w.-]+[:~] | [\w./~-]*[$\#]\ |
        [-dlcbps](?:[r-][w-][xsStT-]){3} |
        (?:https?|ftp|file):// | www\.
      )}x
      ASSIGNMENT = /\A[A-Z_][A-Z0-9_]+=/
      # Punctuation that cannot begin a word.
      CLOSING = /\A[.,;:!?)\]}]+(?: |\z)/
      KEY = /\A\p{L}[\p{L}\p{N} _.-]{0,30}:(?: |\z)/
      CAPITAL_KEY = /\A[\p{Lu}\p{Lo}][\p{L}\p{N} _-]{0,24}: /
      CODE_START = /\A[{}\])]/
      # What can only be a word of its own on a command line.
      FLAG = /\A(?:-{1,2}\p{L}|--?(?: |\z)|[|&<>$"'(])/
      # The first word of a line of a script.
      COMMAND = /\A(?:\#|\.\/|(?:sudo|cd|ls|echo|git|make|npm|npx|yarn|pnpm|node|python3?|pip3?|ruby|bundle|rake|
                  rails|gem|cargo|go|docker|podman|kubectl|helm|terraform|apt|apt-get|dnf|brew|systemctl|curl|wget|
                  ssh|scp|rsync|cp|mv|rm|mkdir|rmdir|touch|cat|grep|rg|find|sed|awk|tar|chmod|chown|export|source|
                  set|unset|if|for|while|then|fi|done|kill|tail|head|sort|uniq|xargs|tee|printf|test|exit|read|
                  sleep)(?:[ ]|\z))/x
      # After these a shell goes on to the next line by itself, so the break may
      # stay.
      GOES_ON = /(?:\\|\||&&|;|\bthen|\bdo)\z/
      SENTENCE_END = /[.!?:。…]["'”’)\]]*\z/
      # Particles and endings of Korean: after them a word usually ends, and at
      # the start of a row they belong to the word before.
      # A list for String#end_with?, which a pattern anchored at the end is far
      # slower than.
      WORD_ENDS = %w[을 를 은 는 의 에 고 며 면 서 게 도 로 과 와 한 할 된 인 던 지만 니다 . , ! ?].freeze
      BOUND = /\A(?:을|를|은|는|이|가|의|에|에서|에게|으로|로|와|과|도|만|까지|부터|께|처럼|보다|다|요|고|며|지만|는데|
                    니다|습니다|세요|죠)
               (?=[ .,!?)]|\z)/x

      # One line of the text: what stands after its indentation and before the
      # spaces at its end.
      class Row
        # @dynamic line, indent, body, width, trailing
        attr_reader :line, :indent, :body, :width, :trailing

        # +plain+ says that the whole text holds only ASCII and Korean.
        def initialize(line, plain)
          @line = line
          @plain = plain
          @body = line.strip
          # Counted in bytes, one for each space, which is cheaper than in
          # characters.
          @indent = line.start_with?(" ") ? line.bytesize - line.lstrip.bytesize : 0
          @width = @body.empty? ? 0 : @indent + Unwrap.cells(@body, plain: plain)
          @trailing = line.bytesize - @indent - @body.bytesize
          @shaped = nil #: bool?
        end

        def blank? = @body.empty?

        def first_word
          space = @body.byteindex(" ")
          space ? @body.byteslice(0, space).to_s : @body
        end

        def last_word
          space = @body.byterindex(" ")
          space ? @body.byteslice(space + 1, @body.bytesize).to_s : @body
        end

        def item = @body[ITEM]

        # Whether the line is a part of something drawn: it is never joined.
        def shaped?
          known = @shaped
          return known unless known.nil?

          @shaped = @body.match?(SHAPED_START) || (@body.include?("|") && @body.match?(BARS)) ||
                    (@body.include?("   ") && @body.match?(ALIGNED)) ||
                    (@body.include?("....") && @body.match?(LEADERS)) ||
                    (!@plain && !@body.ascii_only? && @body.match?(BOX))
        end
      end

      # The joining of one text.
      class Join
        # +command+ for a text that goes after `!`.
        def initialize(text, command)
          @command = command
          # Asked once of the whole text, so that no line of it is looked through
          # for wide characters and for the lines of a box.
          @plain = text.ascii_only? || text.count(ONLY_THOSE).zero?
          @rows = text.split("\n", -1).map { |line| Row.new(line, @plain) }
          @margin = margin
          @padded = @rows.count { |row| row.trailing >= 2 && !row.blank? } >= 2
          @fenced = text.include?("```") || text.include?("~~~") ? fenced : {} #: Hash[Integer, bool]
          @wide = widest
          @korean = {} #: Hash[Integer, String?]
          @previous = [] #: Array[String]
          @choices = [] #: Array[String?]
          @modes = {} #: Hash[bool, mode]
        end

        def result
          return if @wide < NARROWEST

          breaks = found
          return if breaks.empty?

          Joined.new(text: written(breaks), breaks: breaks.size)
        end

        private

        # The indentation all lines share. A copy that begins in the middle of
        # the screen has none on its first line, and a list item's later lines
        # are set in under its first.
        def margin
          first = @rows.fetch(0)
          return first.indent if first.item

          rest = nil #: Integer?
          @rows.each_with_index do |row, at|
            rest = row.indent if at.positive? && !row.blank? && (!rest || row.indent < rest)
          end
          shared = rest && rest - first.indent < CODE_INDENT ? rest : first.indent
          # One space is no margin: it was carried over from the line before.
          shared == 1 ? 0 : shared
        end

        # The first line as wide as it was on the screen.
        def width_of(at)
          row = @rows.fetch(at)
          at.zero? && row.indent < @margin ? row.width + @margin - row.indent : row.width
        end

        # The widest line that has a neighbour it may have been cut from.
        def widest
          wide = 0
          @rows.each_with_index do |row, at|
            next if row.width <= wide && at.positive?
            next if row.blank? || (blank_at?(at - 1) && blank_at?(at + 1))

            wide = [wide, width_of(at)].max.to_i
          end
          wide
        end

        def blank_at?(at) = at.negative? || @rows[at]&.blank? != false

        # The lines of the code blocks, by their fences and all between. As the
        # screen shows it (Markdown), a block is closed only by marks of the
        # kind that opened it, at least as many and with nothing behind them;
        # ones set in further than that are a line of the code.
        def fenced
          open = nil #: [String, Integer]?
          lines = {} #: Hash[Integer, bool]
          @rows.each_with_index do |row, at|
            found = FENCE.match(row.line)
            lines[at] = true if open || found
            next unless found

            indent = found[1].to_s.length
            marks = found[2].to_s
            if !open
              open = [marks, indent]
            elsif marks.start_with?(open.first) && found[3].to_s.strip.empty? && indent <= open.last + 3
              open = nil
            end
          end
          lines
        end

        # The breaks to take out, each as the place of the line after it. A
        # block is a run of lines that no blank line divides.
        def found
          breaks = [] #: Array[Integer]
          block = [] #: Array[Integer]
          @rows.each_with_index do |row, at|
            if row.blank?
              breaks.concat(judged(block)) if block.size > 1
              block.clear
            else
              block << at
            end
          end
          breaks.concat(judged(block)) if block.size > 1
          alone?(breaks) ? [] : breaks
        end

        def judged(block)
          cut = [] #: Array[Integer]
          kept = [] #: Array[Integer]
          block.drop(1).each { |at| (explained?(at) ? cut : kept) << at }
          cut.select! { |at| joinable?(at) }
          return cut if cut.empty? || @command
          return [] if verse?(block) || mostly_kept?(cut, kept)

          korean_cuts(cut) unless @padded
          cut
        end

        # The same syllables, written intact or apart elsewhere in this
        # paragraph, are stronger evidence than the width alone. Never infer
        # spacing from another paragraph or from a line inside a fence.
        def korean_cuts(cut)
          return unless cut.any? { |at| @rows.fetch(at).body.match?(HANGUL) }

          cut.slice_when { |a, b| b != a + 1 }.each do |run|
            start = run.fetch(0) - 1
            lines = @rows.slice(start, run.size + 1).to_a.map(&:line)
            # Repeated paragraphs have identical evidence. Keep only the
            # last run; a first line copied mid-screen has a special width.
            if lines != @previous
              @choices = choices(run, lines)
              @previous = start.zero? && @margin.positive? ? [] : lines
            end
            run.each_with_index do |at, i|
              next unless @rows.fetch(at).body.match?(HANGUL) && @rows.fetch(at - 1).body.match?(/[가-힣]\z/)

              @korean[at] = @choices[i]
            end
          end
          cut.delete_if { |at| @korean.key?(at) && @korean[at].nil? }
        end

        def choices(run, lines)
          mode = korean_mode(run)
          words = examples(lines)
          run.map do |at|
            row = @rows.fetch(at)
            next " " unless row.body.match?(HANGUL)

            before = @rows.fetch(at - 1)
            next " " if before.trailing.positive? || space_carried?(at) || !before.body.match?(/[가-힣]\z/)
            next "" if too_long?(before, row)

            left = before.last_word
            right = row.first_word
            together = words.key?(left + right)
            apart = words.key?("#{left} #{right}")
            next nil if together && apart
            next "" if together
            next " " if apart
            next "" if row.body.match?(BOUND)
            next " " if before.body.end_with?(*WORD_ENDS)
            next "" if mode == :column && @wide - width_of(at - 1) <= 1

            " " if mode == :words
          end
        end

        # Equal lengths alone do not tell us where a word ends. A cut at
        # both the last and penultimate cells is typical of a terminal that
        # cannot put a wide syllable in one remaining cell.
        def korean_mode(run)
          full = short = gap = ending = bound = false
          run.each do |at|
            row = @rows.fetch(at)
            before = @rows.fetch(at - 1)
            next unless row.body.match?(HANGUL) && before.body.match?(/[가-힣]\z/)

            ending = true if before.body.end_with?(*WORD_ENDS) || row.body.start_with?("있", "없")
            slack = @wide - width_of(at - 1)
            if before.trailing.positive? || space_carried?(at)
              gap = true
              next
            end
            if slack > 1
              # A stranded syllable is not evidence of a whole word.
              gap = true if before.last_word.size > 1
              next
            end
            full = true if slack.zero?
            short = true if slack == 1
            bound = true if row.body.match?(BOUND)
          end
          return :column if bound
          return :words if gap
          return :column if full && short && run.size >= COLUMN_BREAKS
          return :words if ending

          :unknown
        end

        def examples(lines)
          words = {} #: Hash[String, bool]
          lines.each do |line|
            last = nil #: String?
            line.split.each do |word|
              words[word] = true
              words["#{last} #{word}"] = true if last
              last = word
            end
          end
          words
        end

        # Whether the screen could not have held the next word on the line.
        def explained?(at)
          before = width_of(at - 1)
          slack = @wide - before
          return false if before * 2 < @wide
          return true if slack <= 1

          slack <= Unwrap.cells(@rows.fetch(at).first_word, plain: @plain)
        end

        # Lines of verse, and lists of sentences, each end in a mark.
        def verse?(block)
          block.size >= 3 && block.all? { |at| @rows.fetch(at).body.end_with?(",", ".", ";", ":", "!", "?") }
        end

        # Text that a screen cut is cut nearly everywhere; where many long lines
        # end early, the breaks are the writer's. The first line of a copy may
        # begin in the middle, so it does not count.
        def mostly_kept?(cut, kept)
          allowed = cut.size / 2
          early = 0
          kept.any? do |at|
            early += 1 if at > 1 && width_of(at - 1) * 2 >= @wide && joinable?(at)
            early > allowed
          end
        end

        # Whether the lines at +at+ and before may be one by their shapes.
        def joinable?(at)
          before = @rows.fetch(at - 1)
          row = @rows.fetch(at)
          return false if @fenced[at] || @fenced[at - 1] || before.shaped? || row.shaped? || row.item
          return false unless indented_alike?(at)
          return !row.body.match?(COMMAND) && !before.body.match?(GOES_ON) if @command

          prose?(before.body, row.body)
        end

        # Two commands in a row are a script, and settings beside one another
        # are a list of them.
        def prose?(before, body)
          return false if body.match?(BEGINNING) || body.match?(CODE_START) || code_end?(before)
          return false if before.end_with?("\\") || both?(COMMAND, before, body) || both?(ASSIGNMENT, before, body)

          !(body.include?(":") && (body.match?(CAPITAL_KEY) || both?(KEY, before, body)))
        end

        def code_end?(before)
          before.end_with?("{", "}") || (before.end_with?(";") && before.match?(/[=(]/))
        end

        def both?(shape, before, body) = body.match?(shape) && before.match?(shape)

        # A screen that cuts at the column may carry a space to the next line.
        def space_carried?(at) = @rows.fetch(at).indent == @margin + 1

        def level(at) = space_carried?(at) ? @margin : @rows.fetch(at).indent

        def indented_alike?(at)
          before = @rows.fetch(at - 1)
          row = @rows.fetch(at)
          mark = before.item
          return row.indent == before.indent + mark.length if mark
          return false if row.indent >= @margin + CODE_INDENT
          return level(at) == @margin if at == 1 && before.indent < @margin
          return false if space_carried?(at) && @wide - width_of(at - 1) > 1

          level(at) == level(at - 1)
        end

        # Whether the only break found has too little to speak for it.
        def alone?(breaks)
          return false unless breaks.size == 1 && !@command

          at = breaks.fetch(0)
          before = @rows.fetch(at - 1).body
          return true if @wide < NARROWEST_ALONE || before.match?(SENTENCE_END)
          return false if before.end_with?(",") || separator(at, breaks).empty?

          body = @rows.fetch(at).body
          !(body.match?(/\A[a-z]/) || (body.match?(HANGUL) && before.match?(/\p{L}\z/)))
        end

        def written(breaks)
          joined = {} #: Hash[Integer, bool]
          breaks.each { |at| joined[at] = true }
          text = +""
          @rows.each_with_index do |row, at|
            if joined[at]
              text.rstrip!
              text << separator(at, breaks) << row.line.lstrip
            else
              text << "\n" if at.positive?
              text << row.line
            end
          end
          text
        end

        # What stood where the line was cut: a space, or nothing when a word
        # was cut in two.
        def separator(at, breaks)
          before = @rows.fetch(at - 1)
          row = @rows.fetch(at)
          slack = @wide - width_of(at - 1)
          return " " if (!@padded && before.trailing.positive?) || space_carried?(at)
          return "" if (before.body.end_with?("-") && before.body.match?(/\p{L}-\z/)) || row.body.match?(CLOSING)
          return " " if slack > 1 || @padded

          @korean[at] || full_line(before, row, slack, breaks)
        end

        # A line filled to the last column, or to the one before it.
        def full_line(before, row, slack, breaks)
          return "" if too_long?(before, row)

          mode = mode_of(row, breaks)
          return " " if mode == :words
          return hangul(before, row, mode) if row.body.match?(HANGUL)
          # A screen that cuts at the column drops only a space that would
          # have stood in the last one.
          return slack.zero? || row.body[0].to_s.match?(WIDE) ? "" : " " if mode == :column

          cut_address?(before, row) || cut_command?(row, slack) ? "" : " "
        end

        # A word that no line of this width could hold must have been cut.
        def too_long?(before, row)
          words = Unwrap.cells(before.last_word, plain: @plain) + Unwrap.cells(row.first_word, plain: @plain)
          words > @wide - @margin
        end

        # :words where a word of this writing was carried over whole, :column
        # where the lines are cut at the column, else :unknown.
        def mode_of(row, breaks)
          korean = row.body.match?(HANGUL)
          @modes[korean] ||= begin
            alike = breaks.select { |at| @rows.fetch(at).body.match?(HANGUL) == korean }
            if alike.any? { |at| @wide - width_of(at - 1) > 1 } then :words
            elsif alike.size >= COLUMN_BREAKS || alike.any? { |at| space_carried?(at) } then :column
            else :unknown
            end
          end
        end

        # A break inside a Korean word looks like one between words, also in
        # rows that seem full, when each lost a space at the last column: the
        # particles decide where they can.
        def hangul(before, row, mode)
          return "" if row.body.match?(BOUND)
          return " " unless mode == :column

          before.body.end_with?(*WORD_ENDS) ? " " : ""
        end

        # An address, a path or a setting that goes on: the next row has what
        # only the rest of one has.
        def cut_address?(before, row)
          return false if row.body.match?(FLAG)

          rest = row.first_word
          rest.match?(%r{[/=&%_?]}) || (rest.length > 5 && rest.match?(/\.\w/)) ||
            before.last_word.include?("://")
        end

        # A shell cuts a command at the column, wherever that falls.
        def cut_command?(row, slack)
          return false unless slack.zero? && !row.body.match?(FLAG)

          @command || @rows.fetch(0).body.match?(COMMAND)
        end
      end

      # The text with the breaks of a screen's width taken out, or nil when
      # nothing is to change. +command+ for a text that goes after `!`; a text
      # that begins with `!` is taken so too.
      def self.join(text, command: false)
        return unless text.include?("\n") && text.count("\n") <= MOST_LINES
        return if (DIFF_MARKS.any? { |mark| text.include?(mark) } && text.match?(DIFF)) || json?(text)

        Join.new(text, command || text.match?(/\A\s*!/)).result
      end

      def self.json?(text)
        first = text[/\S/]
        return false unless first == "{" || first == "["

        last = text.rstrip[-1]
        last == "}" || last == "]"
      end

      # The cells +text+ takes on a screen. Near enough to find a width by.
      # +plain+ says that it holds only ASCII and Korean.
      def self.cells(text, plain: false)
        return text.length if text.ascii_only?
        # Korean with ASCII, told by its bytes: three for each syllable.
        return (text.length + text.bytesize) / 2 if plain || text.match?(HANGUL_AND_ASCII)

        wide = text.length - text.gsub(WIDE, "").length
        narrow = text.length - text.gsub(NO_WIDTH, "").length
        text.length + wide - narrow
      end

      # What the user is told after a paste. +key+ undoes, when there is one.
      def self.notice(breaks, key)
        said = "Joined #{breaks} #{breaks == 1 ? "line" : "lines"} cut by the screen width."
        key ? "#{said} Press #{key} to undo." : said
      end

      private_class_method :json?
    end
  end
end
