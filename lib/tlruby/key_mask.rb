# frozen_string_literal: true

module TLRuby
  # The values of the keys the program knows. A command's output is passed
  # through it, so that no key is shown, kept or sent. There is one list for the
  # whole process: what the settings learn, every command's output is rid of.
  class KeyMask
    # A shorter value is part of too much ordinary text to be taken out.
    SHORTEST = 8
    HIDDEN = "[redacted]"
    # Terminal sequences and control characters: they are not shown, so they
    # must not keep a value from being known.
    UNSEEN = /\e\[[0-?]*[ -\/]*[@-~]|\e\][^\a\e]*(?:\a|\e\\)|[[:cntrl:]&&[^\n\t]]/
    # The control characters alone: what a terminal sequence says is kept.
    CONTROL = /[[:cntrl:]&&[^\n\t]]/

    # One output, which may give a key in two pieces.
    class Stream
      # +found+ matches any of the values; +beginnings+ are the values' own
      # first parts, the longest first.
      def initialize(found, beginnings)
        @found = found
        @beginnings = beginnings
        @held = "".b
      end

      # What can be passed on of +bytes+ and of what was held. An end that may
      # be the start of a key is held for the next piece. +bytes+ itself is
      # given back when there is nothing to do with it.
      def push(bytes)
        found = @found or return bytes

        text = @held.empty? ? bytes : @held + bytes
        text = text.gsub(found, HIDDEN) if text.match?(found)
        start = @beginnings.find { |beginning| text.end_with?(beginning) }
        return release(text) unless start

        @held = text.byteslice(text.bytesize - start.bytesize, start.bytesize).to_s
        text.byteslice(0, text.bytesize - start.bytesize).to_s
      end

      # What was held, when nothing more is coming.
      def finish = release(@held)

      private

      def release(text)
        @held = "".b unless @held.empty?
        text
      end
    end

    def initialize
      @values = [] #: Array[String]
      @found = nil #: Regexp?
      @beginnings = [] #: Array[String]
      @lock = Mutex.new
    end

    # nil and short values are passed over.
    def add(*values)
      new = values.filter_map do |value|
        text = value.to_s.strip
        text.b if text.length >= SHORTEST
      end
      @lock.synchronize do
        new -= @values
        learn(new) unless new.empty?
      end
    end

    def stream = @lock.synchronize { Stream.new(@found, @beginnings) }

    # The values known now, the longest first, as binary strings.
    def values = @lock.synchronize { @values.dup }

    # The first +size+ characters of +text+, a text that is to be shown,
    # without the values known now. No part of a value is left where it is cut.
    def excerpt(text, size)
      found, longest = @lock.synchronize { [@found, @values.first&.bytesize] }
      return text[0, size].to_s unless found && longest

      head = text[0, size + longest].to_s
      shown = head.gsub(UNSEEN, "").b.gsub(found, HIDDEN).force_encoding(text.encoding)
      # A value the head ends in the middle of is not found: its place goes.
      if head.length < text.length
        shown = shown.length > longest ? shown[0, shown.length - longest].to_s : ""
      end
      shown[0, size].to_s
    end

    # All of +text+, a text whose control characters are to be shown too,
    # without the values known now. Only the bytes of a value are hidden: a
    # control character or a terminal sequence that splits one stays.
    def conceal(text)
      known = values
      return text if known.empty?

      # A value is looked for in the text as it is, without its control
      # characters, and without its terminal sequences.
      hidden = [/(?!)/, CONTROL, UNSEEN].flat_map { |unseen| places(text, unseen, known) }.sort
      bytes = text.b
      shown = "".b
      done = 0
      hidden.each do |from, to|
        shown << bytes.byteslice(done, from - done).to_s << HIDDEN if from >= done
        done = to if to > done
      end
      shown << bytes.byteslice(done, bytes.bytesize - done).to_s
      shown.force_encoding(text.encoding).scrub
    end

    private

    # Where the +known+ values stand in +text+, read with what +unseen+ matches
    # left out: the first byte of each piece and the byte after it.
    def places(text, unseen, known)
      bytes = text.b
      view = "".b
      # The pieces read: where each starts in the view and in the text, its size.
      pieces = [] #: Array[[Integer, Integer, Integer]]
      done = 0
      keep = lambda do |upto|
        next if upto == done

        pieces << [view.bytesize, done, upto - done]
        view << bytes.byteslice(done, upto - done).to_s
      end
      text.scan(unseen) do
        from, to = Regexp.last_match&.byteoffset(0)
        next unless from && to

        keep.call(from)
        done = to
      end
      keep.call(bytes.bytesize)

      places = [] #: Array[[Integer, Integer]]
      known.each do |value|
        # Occurrences that run into each other are one.
        found = [] #: Array[[Integer, Integer]]
        # @type var at: Integer?
        at = view.index(value)
        while at
          last = found.last
          if last && at < last[1]
            last[1] = at + value.bytesize
          else
            found << [at, at + value.bytesize]
          end
          at = view.index(value, at + 1)
        end
        found.each do |from, to|
          index = pieces.bsearch_index { |start, _, size| start + size > from } || pieces.size
          while (piece = pieces[index]) && piece[0] < to
            start, place, size = piece
            places << [place + (from - start).clamp(0, size), place + (to - start).clamp(0, size)]
            index += 1
          end
        end
      end
      places
    end

    # A longer value is looked for first, so that no shorter one inside it
    # leaves the rest of it to be seen.
    def learn(new)
      @values = (@values + new).sort_by { |value| -value.bytesize }
      @found = Regexp.union(@values)
      @beginnings = @values.flat_map { |value| (1...value.bytesize).map { |size| value.byteslice(0, size).to_s } }
      @beginnings = @beginnings.uniq.sort_by { |beginning| -beginning.bytesize }
    end

    SHARED = new
  end
end
