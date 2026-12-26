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
    # +layout+ answers call(line, width) with the rows of a Line, one at least,
    # each a list of [text, style].
    class Scrollback
      # Lines to a compressed chunk.
      CHUNK = 256
      # Rows of a page that stay on the next one, as in Pi.
      OVERLAP = 4
      # What a row holds besides the margin in front of it, a space or the bar
      # beside a message of the user.
      NOT_BLANK = /[^ ▌]/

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

        def text = runs.size == 1 ? runs.fetch(0).fetch(0).dup : runs.map(&:first).join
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

        def initialize(codes = {}, values = [])
          @packed = [] #: Array[[String, String]]
          @texts = [] #: Array[String]
          @metas = [] #: Array[[Symbol, Integer, Array[Integer]]]
          @codes = codes
          @values = values
          @opened = {} #: Hash[Integer, chunk]
        end

        # An empty store that numbers the styles as this one does, so that lines
        # can be copied to it as they are kept.
        def emptied = Store.new(@codes, @values)

        def size = (@packed.size * CHUNK) + @texts.size

        def push(line)
          runs = line.runs.flat_map { |text, style| [code(style), text.bytesize] }
          add(line.text, [line.kind, line.indent, runs])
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
          texts, metas = number < @packed.size ? open(number) : [@texts, @metas]
          [texts.fetch(offset), metas.fetch(offset)]
        end

        def line(index)
          text, meta = raw(index)
          kind, indent, pairs = meta
          start = 0
          runs = pairs.each_slice(2).map do |pair|
            bytes = pair.fetch(1)
            part = text.byteslice(start, bytes).to_s
            start += bytes
            [part, @values.fetch(pair.fetch(0))] #: run
          end
          Line.new(runs: runs, kind: kind, indent: indent)
        end

        # The text of up to +count+ lines from +first+ on. Chunks read for it
        # do not stay inflated.
        def texts(first, count)
          taken = [] #: Array[String]
          index = first
          last = first + count < size ? first + count : size
          while index < last
            number, offset = index.divmod(CHUNK)
            blob = @packed[number]&.first
            lines = blob ? @opened[number]&.first || inflate_texts(blob) : @texts
            part = lines[offset, last - index].to_a
            taken.concat(part)
            index += part.size
          end
          taken
        end

        def packed_bytes = @packed.sum { |text, meta| text.bytesize + meta.bytesize }

        # How many chunks are inflated now.
        def opened = @opened.size

        private

        def add(text, meta)
          @texts << text
          @metas << meta
          pack if @texts.size == CHUNK
        end

        def pack
          @packed << [deflate(@texts.join("\n")), deflate(Marshal.dump(@metas))]
          @texts = []
          @metas = []
        end

        def open(number)
          chunk = @opened.delete(number)
          unless chunk
            text, meta = @packed.fetch(number)
            # Loads only what #pack dumped in this process.
            chunk = [inflate_texts(text), Marshal.load(Zlib::Inflate.inflate(meta))] #: chunk
          end
          @opened[number] = chunk
          @opened.shift if @opened.size > OPENED
          chunk
        end

        # The fastest level: the best one saves a tenth and no more.
        def deflate(blob) = Zlib::Deflate.deflate(blob, Zlib::BEST_SPEED)

        def inflate_texts(blob) = Zlib::Inflate.inflate(blob).force_encoding(Encoding::UTF_8).split("\n", -1)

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
      private_constant :Anchor, :Block, :NOT_BLANK

      # Grows with every change to the lines.
      attr_reader :revision

      def initialize(layout)
        @layout = layout
        @width = 80
        @height = 24
        @revision = 0
        @kept = nil #: Hash[Integer, Array[Shown]]?
        @kept_revision = @kept_width = 0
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
        @store = Store.new
        @starts = [] #: Array[Integer]
        @pending = [] #: Array[Block]
        @anchor = nil #: Anchor?
        @unseen = false
        @revision += 1
      end

      # Adds a block of lines at the end and returns its number. An +open+ block
      # may still change.
      def append(lines, open: false)
        @pending << Block.new(lines.map { |line| Line.of(line) }, open)
        id = @starts.size + @pending.size - 1
        arrived(id) unless lines.empty?
        seal
        id
      end

      # Gives the block +id+, which must not be sealed yet, these lines instead,
      # from its line +from+ on. Those before stay as they are and cost nothing.
      def update(id, lines, from: 0)
        block = pending(id)
        made = lines.map { |line| Line.of(line) }
        kept = from.clamp(0, block.lines.size)
        before = block.lines.drop(kept)
        return if made == before

        # A change of style alone, as of a moving marker, is not new content.
        same = made.map(&:text) == before.map(&:text)
        block.lines.slice!(kept, before.size)
        block.lines.concat(made)
        same ? @revision += 1 : arrived(id)
      end

      # Puts +blocks+ where the first block was, as the greeting takes the place
      # of the line that named the program. Everything is stored again, so it is
      # for a conversation that is still short. The numbers of the blocks after
      # the first move by one less than there are +blocks+.
      def replace_first(*blocks)
        rest = (1...(@starts.size + @pending.size)).map { |id| kept(id) }
        @anchor = nil
        @unseen = false
        store_anew([*blocks.map { |lines| [lines, false] }, *rest])
      end

      # Each block +ids+ includes now has the lines the given block makes for
      # its id, closed blocks too. All else stays, and so does the place that is
      # read. The lines are made one block at a time, so that those of a long
      # conversation are never all held at once.
      def replace(ids)
        store, starts, pending = @store, @starts, @pending
        anchor, unseen = @anchor, @unseen
        @store = store.emptied
        @starts = []
        @pending = []
        @anchor = nil
        @revision += 1
        starts.each_with_index do |first, id|
          next append(yield(id)) if ids.include?(id)

          # A finished block that stays is copied as it is kept, without its
          # lines being built: all before it are finished, so it is too.
          @starts << @store.size
          first.upto((starts[id + 1] || store.size) - 1) { |index| @store.copy(store, index) }
        end
        pending.each_with_index do |block, at|
          id = starts.size + at
          append(ids.include?(id) ? yield(id) : block.lines, open: block.open)
        end
        @anchor = anchor
        @unseen = unseen
      end

      # The rows line +index+ takes at the width of the screen.
      def height_of(index) = laid(index).size

      # Ends the changes to the block +id+, with these lines when given.
      def close(id, lines = nil)
        update(id, lines) if lines
        pending(id).open = false
        seal
      end

      # Lines in the conversation.
      def size = @store.size + @pending.sum { |block| block.lines.size }

      # Lines at the start that are compressed or about to be, and can no longer
      # change.
      def sealed = @store.size

      def line(index)
        return @store.line(index) if index < @store.size

        block, offset = locate(index)
        pending(block).lines.fetch(offset)
      end

      # The text of up to +count+ lines from +first+ on.
      def texts(first, count)
        taken = @store.texts(first, count)
        start = @store.size
        @pending.each do |block|
          from = (first - start).clamp(0, block.lines.size)
          upto = (first + count - start).clamp(0, block.lines.size)
          block.lines[from...upto].to_a.each { |line| taken << line.text }
          start += block.lines.size
        end
        taken
      end

      def packed_bytes = @store.packed_bytes

      def opened = @store.opened

      def resize(width, height)
        return if width == @width && height == @height

        @width = width
        @height = height
        settle
      end

      # The rows on the screen, the top one first.
      def shown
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

      def page_up(count = page)
        first = shown.first or return
        index, row = above(first.line, first.row, count)
        hold(index, row)
      end

      def page_down(count = page)
        return if following?

        first = shown.first or return
        target = forward(first.line, first.row, count + 1).last or return
        hold(target.line, target.row)
      end

      def top = hold(0, 0)

      def bottom
        @anchor = nil
        @unseen = false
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

      private

      def page = @height > OVERLAP ? @height - OVERLAP : 1

      def pending(id)
        block = @pending[id - @starts.size] if id >= @starts.size
        block or raise ArgumentError, "block #{id} is sealed or unknown"
      end

      def arrived(id)
        @revision += 1
        anchor = @anchor
        @unseen = true if anchor && id >= anchor.block
      end

      def seal
        while (block = @pending.first) && !block.open
          @pending.shift
          @starts << @store.size
          block.lines.each { |line| @store.push(line) }
        end
      end

      # The block that holds line +index+, and the line's place in it.
      def locate(index)
        if index < @store.size
          id = (@starts.bsearch_index { |start| start > index } || @starts.size) - 1
          return [id, index - @starts.fetch(id)]
        end

        rest = index - @store.size
        @pending.each_with_index do |block, number|
          return [@starts.size + number, rest] if rest < block.lines.size

          rest -= block.lines.size
        end
        raise IndexError, "no line #{index}"
      end

      # The lines of the block +id+ and whether more may come to it.
      def kept(id)
        first = first_line(id)
        open = id >= @starts.size && @pending.fetch(id - @starts.size).open
        [Array.new(lines_in(id)) { |offset| line(first + offset) }, open] #: [Array[Line], bool]
      end

      # Stores +blocks+, each [lines, open], in the place of everything.
      def store_anew(blocks)
        @store = Store.new
        @starts.clear
        @pending.clear
        @revision += 1
        blocks.each do |lines, open|
          append(lines, open: open) #: Integer
        end
      end

      def first_line(id)
        @starts[id] || (@store.size + @pending.first(id - @starts.size).sum { |block| block.lines.size })
      end

      def lines_in(id)
        start = @starts[id] or return pending(id).lines.size

        (@starts[id + 1] || @store.size) - start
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

      def wrap(index)
        line = line(index)
        text = line.text
        cursor = 0
        @layout.call(line, @width).map.with_index do |runs, row|
          drawn = runs.map(&:first).join
          lead = drawn.index(NOT_BLANK) || drawn.length
          content = drawn[lead..].to_s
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
        @anchor = Anchor.new(block: block, line: line, at: laid(index).fetch(row).at, row: row, width: @width)
      end

      # After a new size, follows the end when it is on the screen. The anchor
      # is otherwise left as it was, so that the old size shows the old rows.
      def settle
        index, row = position
        bottom if index && row && forward(index, row, @height + 1).size <= @height
      end
    end
  end
end
