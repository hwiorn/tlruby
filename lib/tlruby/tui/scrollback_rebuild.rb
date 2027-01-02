# frozen_string_literal: true

# Loaded by scrollback.rb, at its end.
module TLRuby
  module TUI
    # Replacing blocks of a long conversation, as when all tool output is opened:
    # the segments the screen shows are built at once, the rest a little at a
    # time, the nearest first. Until then the lines of a segment that waits are
    # as they were, and every global line number below it may still move; the
    # place read is kept by its block and does not.
    class Scrollback
      # A segment that is being built: the blocks done so far.
      Rebuild = Struct.new(:number, :store, :starts)
      # The blocks of two replacings, of the earlier only what waited still.
      class Both
        def initialize(ids, before, waiting)
          @ids = ids
          @before = before
          @waiting = waiting
        end

        def include?(id) = @ids.include?(id) || (@waiting.include?(id / SEGMENT) && @before.include?(id))
      end
      private_constant :Rebuild, :Both

      # Each block +ids+ includes now has the lines +make+ makes for its id,
      # closed blocks too. All else stays, and so does the place that is read.
      # The lines of a finished block are asked for when its segment is built,
      # so +make+ must answer for as long as #settled? is false.
      def replace(ids, &make)
        # What still waits of the replacing before is made as that one said,
        # where +ids+ do not hold it: a few blocks may move in between.
        waiting = @stale
        ids_before = @ids
        make_before = @make
        forget_rebuild
        @ids = ids
        @make = make
        if waiting.any? && ids_before && make_before
          @stale = waiting
          @ids = Both.new(ids, ids_before, waiting)
          @make = ->(id) { ids.include?(id) ? make.call(id) : make_before.call(id) }
        end
        sealed = sealed_blocks
        @pending.each_with_index do |block, at|
          block.lines = make.call(sealed + at).map { |line| Line.of(line) } if ids.include?(sealed + at)
        end
        @segments.each_with_index do |segment, number|
          first = number * SEGMENT
          @stale << number if segment.starts.each_index.any? { |at| ids.include?(first + at) }
        end
        @revision += 1
      end

      # Whether every block has the lines it should.
      def settled? = @stale.empty?

      # Builds what waits: all of it, or for about +seconds+, a block at least.
      def catch_up(seconds = nil)
        deadline = monotonic + seconds if seconds
        ready
        until settled?
          build(@rebuild&.number || nearest, deadline)
          break if deadline && monotonic >= deadline
        end
      end

      # Builds now what waits of the blocks +first+ to +last+, for one who reads
      # their lines off the screen.
      def renew(first, last = first)
        return if settled?

        (first / SEGMENT).upto(last / SEGMENT) { |number| build(number) if @stale.include?(number) }
      end

      private

      def forget_rebuild
        # The segments that wait.
        @stale = Set.new #: Set[Integer]
        @ids = nil #: _Ids?
        @make = nil #: (^(Integer) -> Array[String | Line])?
        @rebuild = nil #: Rebuild?
      end

      # Builds what the screen may read before it is read: +count+ lines on each
      # side of line +line+ of block +block+, or the last +count+ of all when
      # there is no such block.
      def ready(count = @height, block = @anchor&.block, line = @anchor&.line)
        return if settled?

        number = @segments.size
        before = 0
        after = count
        if block && line && block < sealed_blocks
          number, at = block.divmod(SEGMENT)
          segment = built(number)
          first = segment.starts.fetch(at)
          before = first + line.clamp(0, (segment.starts[at + 1] || segment.store.size) - first)
          after = segment.store.size - before
        elsif !block
          before = size - @sealed
        end
        reach(number, -1, count - before)
        reach(number, 1, count - after)
      end

      # Builds segments from +number+ on in the direction +way+ until they hold
      # +wanted+ lines or there are no more.
      def reach(number, way, wanted)
        while wanted.positive?
          number += way
          break if number.negative? || number >= @segments.size

          wanted -= built(number).store.size
        end
      end

      def built(number)
        build(number) if @stale.include?(number)
        @segments.fetch(number)
      end

      # The waiting segment nearest to what is looked at.
      def nearest
        anchor = @anchor
        focus = anchor ? anchor.block / SEGMENT : @segments.size
        @stale.min_by { |number| (number - focus).abs }.to_i
      end

      # Builds segment +number+ anew, or goes on with it, until +deadline+.
      def build(number, deadline = nil)
        old = @segments.fetch(number)
        rebuild = @rebuild
        rebuild = Rebuild.new(number, @styles.emptied, []) unless rebuild && rebuild.number == number
        while rebuild.starts.size < old.starts.size
          add_block(rebuild, old)
          return @rebuild = rebuild if deadline && monotonic >= deadline && rebuild.starts.size < old.starts.size
        end
        take(rebuild, old)
      end

      # Adds the next block of +old+ to +rebuild+: made anew, or as it is kept,
      # without its lines being built.
      def add_block(rebuild, old)
        at = rebuild.starts.size
        id = (rebuild.number * SEGMENT) + at
        rebuild.starts << rebuild.store.size
        if @ids&.include?(id)
          @make&.call(id)&.each { |line| rebuild.store.push(Line.of(line)) }
        else
          old.starts.fetch(at).upto((old.starts[at + 1] || old.store.size) - 1) do |index|
            rebuild.store.copy(old.store, index)
          end
        end
      end

      # Puts the finished +rebuild+ in the place of +old+.
      def take(rebuild, old)
        number = rebuild.number
        rebuild.store.finish if rebuild.starts.size == SEGMENT
        @segments[number] = Segment.new(rebuild.store, rebuild.starts)
        grown = rebuild.store.size - old.store.size
        (number + 1).upto(@firsts.size - 1) { |later| @firsts[later] = @firsts.fetch(later) + grown }
        @sealed += grown
        @revision += 1
        @stale.delete(number)
        @rebuild = nil if @rebuild&.number == number
        # What makes the lines holds on to what it makes them from.
        forget_rebuild if settled?
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
