# frozen_string_literal: true

require "zlib"

module TLRuby
  module TUI
    # One conversation as the screen reads it back, and the place in it that is
    # looked at. It holds lines of text and style before they are wrapped, so
    # that a new width costs only the rows on the screen. Finished lines are
    # compressed by the chunk. A block that still changes is open: it stays as
    # it is until it is closed, and so does everything after it.
    #
    # Finished blocks are kept in segments, so that replacing blocks builds anew
    # only the segments that are looked at; see scrollback_rebuild.rb.
    #
    # +layout+ answers call(line, width) with the rows of a Line, one at least,
    # each a list of [text, style].
    class Scrollback
      # Lines to a compressed chunk.
      CHUNK = 256
      # Finished blocks to a segment, the part that is built anew as one: enough
      # for a screen, and few enough to build between two keys.
      SEGMENT = 32
      # Rows of a page that stay on the next one, as in Pi.
      OVERLAP = 4
      # What a row holds besides the margin in front of it, a space or the bar
      # beside a message of the user.
      NOT_BLANK = /[^ ▌]/
      # Lines whose rows are kept, several screens of them.
      KEPT_LINES = 512

      # One line before it is wrapped: runs of [text, style], what kind of line
      # it is for the layout, and how far its later rows are set in.
      Line = Data.define(:runs, :kind, :indent)

      class Line
        # @dynamic runs, kind, indent
        def initialize(runs: [], kind: :text, indent: 0) = super

        # +line+ with nothing in its text that would break the rows.
        def self.of(line)
          line = new(runs: [[line, :text]]) if line.is_a?(String)
          # Almost every line is safe as it is, and is not built a second time.
          return line if line.runs.all? { |text, _| safe?(text) }

          runs = line.runs.map do |text, style|
            [safe?(text) ? text : text.dup.force_encoding(Encoding::UTF_8).scrub.tr("\n", " "), style] #: run
          end
          new(runs: runs, kind: line.kind, indent: line.indent)
        end

        def self.safe?(text) = text.encoding == Encoding::UTF_8 && text.valid_encoding? && !text.include?("\n")
        private_class_method :safe?

        def text
          list = runs
          list.size == 1 ? list.fetch(0).fetch(0).dup : list.map(&:first).join
        end
      end

      # One row on the screen: row +row+ of line +line+. From its column of
      # characters +lead+ it shows +length+ characters of the line from
      # character +at+ on; the rest of the row is margin or decoration.
      Shown = Data.define(:line, :row, :at, :lead, :length, :runs)

      # Finished lines, compressed by the chunk. The text and the styles of a
      # chunk are compressed apart, so that a search inflates the text alone.
      class Store
        # Chunks kept inflated: the screen shows two at most.
        OPENED = 4

        # Lines kept.
        # @dynamic size
        attr_reader :size

        def initialize(codes = {}, values = [], opened = Hash.new.compare_by_identity,
                       read = Hash.new.compare_by_identity)
          @packed = [] #: Array[[String, String]]
          @texts = [] #: Array[String]
          @metas = [] #: Array[[Symbol, Integer, Array[Integer]]]
          @size = 0
          @codes = codes
          @values = values
          @opened = opened
          @read = read
          @last_packed = nil #: [String, String]?
          @last_chunk = nil #: chunk?
        end

        # An empty store that numbers the styles as this one does, so that lines
        # can be copied to it as they are kept, and that shares its inflated
        # chunks with it.
        def emptied = Store.new(@codes, @values, @opened, @read)

        # Compresses the lines that wait for a full chunk; none may come after.
        def finish
          pack unless @texts.empty?
        end

        def push(line)
          text = nil #: String?
          pairs = [] #: Array[Integer]
          line.runs.each do |part, style|
            clean = part.include?("\n") ? part.tr("\n", " ") : part
            pairs.push(code(style), clean.bytesize)
            if text
              text << clean
            else
              text = clean.dup
            end
          end
          add(text || String.new(encoding: Encoding::US_ASCII), [line.kind, line.indent, pairs])
        end

        # Adds the line +index+ of +other+, the store this one was emptied from.
        def copy(other, index)
          text, meta = other.raw(index)
          add(text, meta)
        end

        # The line +index+ as it is kept: its text, and its kind, indent and
        # the numbers of its styles.
        def raw(index)
          number, offset = index.divmod(CHUNK)
          packed = @packed.fetch(number) if number < @packed.size
          last_chunk = @last_chunk
          if packed && packed.equal?(@last_packed) && last_chunk
            texts, metas = last_chunk
            return [texts.fetch(offset), metas.fetch(offset)]
          end
          # A hit stays in here: a chunk that crosses a signature is checked whole.
          chunk = packed ? @opened.delete(packed) || open(packed) : [@texts, @metas] #: chunk
          if packed
            @opened[packed] = chunk
            @opened.shift if @opened.size > OPENED
            @last_packed = packed
            @last_chunk = chunk
          end
          texts, metas = chunk
          [texts.fetch(offset), metas.fetch(offset)]
        end

        def line(index)
          text, meta = raw(index)
          kind, indent, pairs = meta
          start = 0
          runs = Array.new(pairs.size / 2) do |idx|
            pair_at = idx * 2
            bytes = pairs.fetch(pair_at + 1)
            part = text.byteslice(start, bytes).to_s
            start += bytes
            [part, @values.fetch(pairs.fetch(pair_at))] #: run
          end
          Line.new(runs: runs, kind: kind, indent: indent)
        end

        # The text of up to +count+ lines from +first+ on. Chunks read for it
        # do not stay inflated, but for the last: the next read of a search
        # begins in it when it does not end where a chunk does.
        def texts(first, count)
          taken = [] #: Array[String]
          index = first
          last = first + count < size ? first + count : size
          while index < last
            number, offset = index.divmod(CHUNK)
            packed = @packed[number]
            lines = packed ? @opened[packed]&.first || read(packed) : @texts
            part = lines[offset, last - index].to_a
            taken.concat(part)
            index += part.size
          end
          taken
        end

        def packed_bytes = @packed.sum { |text, meta| text.bytesize + meta.bytesize }

        # How many chunks are inflated now, those of the stores it shares them
        # with too.
        def opened = @opened.size

        private

        def add(text, meta)
          @texts << text
          @metas << meta
          @size += 1
          pack if @texts.size == CHUNK
        end

        def pack
          @packed << [deflate(@texts.join("\n")), deflate(Marshal.dump(@metas))]
          @texts = []
          @metas = []
        end

        def open(packed)
          text, meta = packed
          # Loads only what #pack dumped in this process.
          [inflate_texts(text), Marshal.load(Zlib::Inflate.inflate(meta))] #: chunk
        end

        def read(packed)
          @read[packed] || begin
            @read.clear
            @read[packed] = inflate_texts(packed.first)
          end
        end

        # The fastest level: the best one saves a tenth and no more.
        def deflate(blob) = Zlib::Deflate.deflate(blob, Zlib::BEST_SPEED)

        def inflate_texts(blob)
          raw = Zlib::Inflate.inflate(blob).force_encoding(Encoding::UTF_8)
          raw.empty? ? [""] : raw.split("\n", -1)
        end

        def code(value)
          @codes[value] ||= begin
            @values << value
            @values.size - 1
          end
        end
      end

      # The place looked at while not at the end: a line of a block, the
      # character its top row starts with, and that row's number at the width it
      # was read at. A block keeps its number when it is sealed, so the place
      # stays when lines above it come or go.
      Anchor = Data.define(:block, :line, :at, :row, :width)

      # One thing in the conversation that is not compressed yet.
      Block = Struct.new(:lines, :open)

      # Finished blocks: their lines, and the first line of each among them.
      Segment = Struct.new(:store, :starts)
      private_constant :Anchor, :Block, :Segment, :NOT_BLANK

      # Grows with every change to the lines.
      attr_reader :revision, :width, :anchor

      # With +look+, which tells by what it returns whether +layout+ would still
      # give a line the same rows, the rows of a line are kept by what it says.
      # They are made anew for the kinds +moving+, whose rows change by themselves.
      def initialize(layout, look: nil, moving: [])
        @layout = layout
        @look = look
        @moving = moving
        @looked = nil #: [untyped, Integer]? # untyped: whatever +look+ returns, only compared
        @rows = {} #: Hash[Line, Array[Shown]]
        @width = 80
        @height = 24
        @revision = 0
        @kept = nil #: Hash[Integer, Array[Shown]]?
        @kept_revision = @kept_width = 0
        @row_starts = [] #: Array[Integer]
        @row_starts_key = nil #: [Integer, Integer, Integer]?
        clear
      end

      # From here on the rows of a line are kept once it is wrapped, until a
      # line or the width changes. For a view whose lines stay while every key
      # asks for their rows, as those of a window do; the layout must give a
      # line the same rows every time.
      def keep_rows
        @kept = {}
        self
      end

      # Starts over with nothing in it, its size kept.
      def clear
        empty
        @anchor = nil #: Anchor?
        @unseen = false
        @unseen_blocks = {} #: Hash[Integer, bool]
      end

      # Adds a block of lines at the end and returns its number. An +open+ block
      # may still change.
      def append(lines, open: false)
        @pending << Block.new(lines.map { |line| Line.of(line) }, open)
        id = sealed_blocks + @pending.size - 1
        arrived(id) unless lines.empty?
        seal
        id
      end

      # Gives the block +id+, which must not be sealed yet, these lines instead,
      # from its line +from+ on. Those before stay as they are and cost nothing.
      def update(id, lines, from: 0)
        block = pending(id)
        kept = from.clamp(0, block.lines.size)
        # A line that is there already was looked through when it came.
        made = lines.map.with_index(kept) { |line, at| line.equal?(block.lines[at]) ? line : Line.of(line) }
        before = block.lines.drop(kept)
        return if made == before

        # A change of style alone, as of a moving marker, is not new content.
        same = made.size == before.size && made.map(&:text) == before.map(&:text)
        block.lines.slice!(kept, before.size)
        block.lines.concat(made)
        same ? @revision += 1 : arrived(id)
      end

      # Puts +blocks+ where the first block was, as the greeting takes the place
      # of the line that named the program. Everything is stored again, so it is
      # for a conversation that is still short. The numbers of the blocks after
      # the first move by one less than there are +blocks+.
      def replace_first(*blocks)
        catch_up
        rest = (1...(sealed_blocks + @pending.size)).map { |id| kept(id) }
        @anchor = nil
        @unseen = false
        @unseen_blocks.clear
        store_anew([*blocks.map { |lines| [lines, false] }, *rest])
      end

      # The rows line +index+ takes at the width of the screen.
      def height_of(index) = laid(index).size

      # The rows all lines before line +index+ take. Every line is laid out for
      # the first answer after a change, so it is for a view that keeps its rows.
      def rows_before(index)
        key = [@revision, @width, size] #: [Integer, Integer, Integer]
        unless @row_starts_key == key
          total = 0
          @row_starts = [0, *Array.new(size) { |line| total += height_of(line) }]
          @row_starts_key = key
        end
        @row_starts.fetch(index)
      end

      # Ends the changes to the block +id+, with these lines when given.
      def close(id, lines = nil)
        update(id, lines) if lines
        pending(id).open = false
        seal
      end

      # Lines in the conversation.
      def size = @sealed + @pending.sum { |block| block.lines.size }

      # Lines at the start that are compressed or about to be, and can no longer
      # change but by #replace.
      def sealed = @sealed

      # Number of consecutive finished blocks. Unlike a line position this
      # remains stable when an earlier tool is expanded or folded.
      def sealed_blocks
        last = @segments.last or return 0
        ((@segments.size - 1) * SEGMENT) + last.starts.size
      end

      def line(index)
        if index < @sealed
          number = holder(index)
          segment = @segments[number]
          offset = segment ? index - @firsts.fetch(number) : -1
          if segment && offset >= 0 && offset < segment.store.size
            return segment.store.line(offset)
          end

          resync_offsets
          return Line.new if index.negative? || index >= size

          if index < @sealed
            number = holder(index)
            segment = @segments.fetch(number)
            offset = index - @firsts.fetch(number)
            return segment.store.line(offset) if offset >= 0 && offset < segment.store.size

            return Line.new
          end
        end

        return Line.new if index.negative? || index >= size

        block, offset = locate(index)
        pending(block).lines.fetch(offset)
      end

      # The text of up to +count+ lines from +first+ on.
      def texts(first, count)
        taken = [] #: Array[String]
        if first < @sealed
          number = holder(first)
          while number < @segments.size && taken.size < count
            from = first + taken.size - @firsts.fetch(number)
            taken.concat(@segments.fetch(number).store.texts(from, count - taken.size))
            number += 1
          end
        end
        start = @sealed
        @pending.each do |block|
          from = (first - start).clamp(0, block.lines.size)
          upto = (first + count - start).clamp(0, block.lines.size)
          block.lines[from...upto].to_a.each { |line| taken << line.text }
          start += block.lines.size
        end
        taken
      end

      def packed_bytes = @segments.sum { |segment| segment.store.packed_bytes }

      def opened = @styles.opened

      def resize(width, height)
        return if width == @width && height == @height

        @width = width
        @height = height
        settle
      end

      # The rows on the screen, the top one first.
      def shown
        ready
        index, row = position
        return tail(@height) unless index && row

        rows = forward(index, row, @height)
        rows.size < @height ? tail(@height) : rows
      end

      def visible = shown.map(&:runs)

      def top_line = shown.first&.line || 0

      # Whether the end is shown and stays shown.
      def following? = @anchor.nil?

      # Whether something arrived below while the user looked further up.
      def unseen? = @unseen

      # How many distinct new blocks arrived below while scrolled up.
      def unseen_count = @unseen_blocks.size

      def page_up(count = page)
        ready(count + @height)
        first = shown.first or return
        index, row = above(first.line, first.row, count)
        hold(index, row)
      end

      def page_down(count = page)
        return if following?

        ready(count + @height + 1)
        first = shown.first or return
        target = forward(first.line, first.row, count + 1).last or return
        hold(target.line, target.row)
      end

      def top
        ready(@height + 1, 0, 0)
        hold(0, 0)
      end

      def bottom
        @anchor = nil
        @unseen = false
        @unseen_blocks.clear
      end

      # Brings character +at+ of line +line+ into view, a third down the screen
      # when it was out of it.
      def reveal(line, at)
        rows = laid(line)
        row = rows.rindex { |shown| shown.at <= at } || 0
        return if shown.any? { |there| there.line == line && there.row == row }

        index, top = above(line, row, @height / 3)
        hold(index, top)
      end

      # Whether there are rows under the last one shown. A view held at the
      # end, by a selection, has none.
      def below?
        ready(@height + 1)
        index, row = position
        !index.nil? && !row.nil? && forward(index, row, @height + 1).size > @height
      end

      private

      def page = @height > OVERLAP ? @height - OVERLAP : 1

      # Nothing kept, and nothing left to build anew.
      def empty
        # Holds no lines: it numbers the styles of all segments.
        @styles = Store.new
        @segments = [] #: Array[Segment]
        # The first line of each segment.
        @firsts = [] #: Array[Integer]
        @sealed = 0
        @pending = [] #: Array[Block]
        forget_rebuild
        @revision += 1
      end

      # The segment that holds the finished line +index+.
      def holder(index) = (@firsts.bsearch_index { |first| first > index } || @firsts.size) - 1

      def pending(id)
        sealed = sealed_blocks
        block = @pending[id - sealed] if id >= sealed
        block or raise ArgumentError, "block #{id} is sealed or unknown"
      end

      def arrived(id)
        @revision += 1
        anchor = @anchor
        if anchor && id >= anchor.block
          @unseen = true
          @unseen_blocks[id] = true
        end
      end

      def seal
        while (block = @pending.first) && !block.open
          @pending.shift
          segment = filling
          @rebuild = nil if @rebuild&.number == @segments.size - 1
          segment.starts << segment.store.size
          block.lines.each { |line| segment.store.push(line) }
          segment.store.finish if segment.starts.size == SEGMENT
          @sealed += block.lines.size
        end
      end

      def resync_offsets
        total = 0
        @firsts = @segments.map do |segment|
          start = total
          total += segment.store.size
          start
        end
        @sealed = total
        @revision += 1
      end

      # The segment the next finished block goes to.
      def filling
        last = @segments.last
        return last if last && last.starts.size < SEGMENT

        made = Segment.new(@styles.emptied, [])
        @segments << made
        @firsts << @sealed
        made
      end

      # The block that holds line +index+, and the line's place in it.
      def locate(index)
        if index < @sealed
          number = holder(index)
          within = index - @firsts.fetch(number)
          starts = @segments.fetch(number).starts
          at = (starts.bsearch_index { |start| start > within } || starts.size) - 1
          return [(number * SEGMENT) + at, within - starts.fetch(at)]
        end

        rest = index - @sealed
        sealed = sealed_blocks
        @pending.each_with_index do |block, number|
          return [sealed + number, rest] if rest < block.lines.size

          rest -= block.lines.size
        end
        raise IndexError, "no line #{index}"
      end

      # The lines of the block +id+ and whether more may come to it.
      def kept(id)
        first = first_line(id)
        open = id >= sealed_blocks && pending(id).open
        [Array.new(lines_in(id)) { |offset| line(first + offset) }, open] #: [Array[Line], bool]
      end

      # Stores +blocks+, each [lines, open], in the place of everything.
      def store_anew(blocks)
        empty
        blocks.each do |lines, open|
          append(lines, open: open) #: Integer
        end
      end

      def first_line(id)
        sealed = sealed_blocks
        return @sealed + @pending.first(id - sealed).sum { |block| block.lines.size } if id >= sealed

        number, at = id.divmod(SEGMENT)
        @firsts.fetch(number) + @segments.fetch(number).starts.fetch(at)
      end

      def lines_in(id)
        return pending(id).lines.size if id >= sealed_blocks

        number, at = id.divmod(SEGMENT)
        segment = @segments.fetch(number)
        (segment.starts[at + 1] || segment.store.size) - segment.starts.fetch(at)
      end

      # Every row of line +index+ at the width of the screen.
      def laid(index)
        kept = @kept or return wrap(index)
        # A change to any line, or another width, and all are wrapped anew.
        unless @kept_revision == @revision && @kept_width == @width
          kept.clear
          @kept_revision = @revision
          @kept_width = @width
        end
        kept[index] ||= wrap(index)
      end

      # The same lines are asked for several times in a frame and again in the
      # next. No change to the conversation outdates what is kept by content.
      def wrap(index)
        line = line(index)
        look = @look
        return wrapped(line, index) if !look || @moving.include?(line.kind)

        looked = [look.call, @width] #: [untyped, Integer] # untyped: as @looked
        unless @looked == looked
          @rows.clear
          @looked = looked
        end
        rows = @rows[line]
        unless rows
          @rows.clear if @rows.size >= KEPT_LINES
          return @rows[line] = wrapped(line, index)
        end
        first = rows.first
        return rows if !first || first.line == index

        @rows[line] = rows.map { |row| row.with(line: index) }
      end

      def wrapped(line, index)
        text = line.text
        cursor = 0
        @layout.call(line, @width).map.with_index do |runs, row|
          drawn = runs.size == 1 ? runs.fetch(0).fetch(0) : runs.map(&:first).join
          lead = drawn.index(NOT_BLANK) || drawn.length
          content = lead.zero? ? drawn : drawn[lead..].to_s
          at = text.index(NOT_BLANK, cursor) || text.length
          part = text[at, content.length].to_s
          # A row may cut its line short or put something after it.
          length = if part == content
                     content.length
                   else
                     content.each_char.zip(part.each_char).take_while { |one, two| one == two }.size
                   end
          cursor = at + length
          Shown.new(line: index, row: row, at: at, lead: lead, length: length, runs: runs)
        end
      end

      # +count+ rows from row +row+ of line +index+ on, or as many as are left.
      def forward(index, row, count)
        taken = [] #: Array[Shown]
        total = size
        while index < total && taken.size < count
          taken.concat(laid(index).drop(row))
          row = 0
          index += 1
        end
        taken.first(count)
      end

      # The last +count+ rows.
      def tail(count)
        taken = [] #: Array[Shown]
        index = size - 1
        while index >= 0 && taken.size < count
          taken.unshift(*laid(index))
          index -= 1
        end
        taken.last(count)
      end

      # The line and row +count+ rows above row +row+ of line +index+.
      def above(index, row, count)
        row -= count
        while row.negative? && index.positive?
          index -= 1
          row += laid(index).size
        end
        [index, row.negative? ? 0 : row]
      end

      # The line and row at the top of the screen, or nil at the end.
      def position
        anchor = @anchor or return
        return if size.zero?

        lines = lines_in(anchor.block)
        offset = anchor.line < lines ? anchor.line : lines - 1
        index = (first_line(anchor.block) + offset).clamp(0, size - 1)
        [index, anchor_row(laid(index), anchor)]
      end

      def anchor_row(rows, anchor)
        return anchor.row.clamp(0, rows.size - 1) if anchor.width == @width

        # The first of the rows that start where the last one not past it does.
        found = rows.reverse_each.find { |shown| shown.at <= anchor.at } or return 0
        rows.index { |shown| shown.at == found.at }.to_i
      end

      # Makes row +row+ of line +index+ the top one, or follows the end when no
      # more than a screen is left from there.
      def hold(index, row)
        return bottom if forward(index, row, @height + 1).size <= @height

        block, line = locate(index)
        # A line may take no row while the end is followed, as the banner does;
        # held from its start, it takes its rows.
        at = laid(index)[row]&.at || 0
        @anchor = Anchor.new(block: block, line: line, at: at, row: row, width: @width)
      end

      # After a new size, follows the end when it is on the screen. The anchor
      # is otherwise left as it was, so that the old size shows the old rows.
      def settle
        ready
        index, row = position
        bottom if index && row && forward(index, row, @height + 1).size <= @height
      end
    end
  end
end

require_relative "scrollback_rebuild"
