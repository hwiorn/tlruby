# frozen_string_literal: true

# The list window's moving, filtering and columns follow Pi's select list
# (packages/tui/src/components/select-list.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../fuzzy"
require_relative "explanation"
require_relative "transcript"

module TLRuby
  module TUI
    # The state of a window that lets the user choose: what is listed, what is
    # searched for and what is chosen. It gives the rows to show as runs of
    # text with the names of their styles, and does not draw them.
    class Picker
      # One thing to choose.
      class Item
        # @dynamic value, title, description, marks, key, search, lead, about
        attr_reader :value, :title, :description, :marks, :key, :search, :lead

        # What is told under a list while the item is the chosen one.
        attr_reader :about

        # +value+ is what the caller gets back. +marks+ are short words after
        # the title, +key+ a character that chooses the item in a list without
        # a search, +search+ what is searched when not the title and the
        # description, and +lead+ what stands before the title while nothing is
        # searched for.
        def initialize(value:, title:, description: "", marks: [], key: nil, search: nil, lead: "", about: nil)
          @value = value
          @title = Picker.line(title)
          @description = Picker.line(description)
          @marks = marks.map { |mark| Picker.line(mark) }
          @key = key
          @search = search && Picker.safe(search)
          @lead = Picker.line(lead)
          @about = about
        end

        def searched = @search || "#{@title} #{@description}"
      end

      # One line with nothing in it that a terminal obeys, as the screen shows it.
      def self.line(text) = TUI.clean(text).gsub("\n", " ")

      # As .line, for what is kept, sent or searched: nothing else changes.
      def self.safe(text) = TUI.safe(text).gsub("\n", " ")

      # A question with a few answers, each an Item.
      def self.question(heading, choices, selected: 0)
        new(choices, heading: heading, search: false, selected: selected)
      end

      def self.yes_no(heading)
        question(heading, [Item.new(value: true, title: "Yes", key: "y"), Item.new(value: false, title: "No", key: "n")])
      end

      # The most items shown at once.
      MOST = 10
      # Where the descriptions start, as in Pi.
      COLUMN = (12..32)

      # Whether more items are still to come, and what is said under the list.
      # +detail+ is the rows shown under the chosen item, as of an entry that
      # was opened.
      # @dynamic loading, loading=, note=, detail=
      attr_accessor :loading
      attr_writer :note, :detail

      # +side+ is where the descriptions go, :column after the titles or :right
      # at the edge. +highlight+ marks what the caller has searched for itself
      # in a list without a search of its own. +empty+ is said of a list that
      # holds nothing, and +note+ under the list.
      def initialize(items = [], heading: "", search: true, side: :column, empty: "Nothing here",
                     highlight: "", selected: 0, most: MOST, loading: false, note: "", finder: nil, preview: nil)
        @all = items.dup
        @heading = TUI.clean(heading)
        @search = search
        @side = side
        @empty = empty
        @highlight = highlight
        @most = most
        @loading = loading
        @note = note
        @detail = [] #: Array[Array[run]]
        @query = +""
        @width = 80
        @height = 24
        @finder = nil #: Fuzzy::Search[Item]?
        # What #widest_start found for a text.
        @starts = {} #: Hash[String, Integer]
        # Who searches in place of the fuzzy search of the items' own text.
        @matcher = finder
        @preview = preview
        @preview_cache = {} #: Hash[String, Array[String]]
        refilter
        @selected = selected.clamp(0, Cells.at_least(@matches.size - 1, 0))
      end

      # The items the list holds now, those searched for when something is.
      def items = @matches.map(&:first)

      def selected = @matches[@selected]&.first

      # Whether something is typed into the search line.
      def searched? = !@query.empty?

      # Whether the chosen item's row, as wide as the list is now, ends with the
      # whole of +text+.
      def said?(text)
        item, found = @matches[@selected]
        return false unless item && !text.strip.empty?

        row(item, found, true).map(&:first).join.end_with?(Picker.line(text))
      end

      # Takes in more items, keeping the one that is chosen.
      def add(items)
        @all.concat(items)
        @finder = nil
        # With no ranking the old rows, including the selection, stay in place.
        if @query.strip.empty?
          @matcher&.filter(@all, @query)
          @starts.clear if @starts.size >= 4096
          items.each do |item|
            @matches << [item, nil]
            width = label_width(item)
            @widest = width if width > @widest
          end
          return
        end

        kept = selected
        refilter
        @selected = @matches.index { |item, _| item.equal?(kept) } || 0
      end

      # Whether what is typed is searched for, and answers nothing.
      def takes_text? = @search

      # A typed character or a paste. :chosen when it is an item's key.
      def type(text)
        return answer(text) unless @search

        @query << Picker.safe(text)
        search_again
      end

      # What the key named +action+ does: :chosen, :cancelled, :handled, or nil
      # when it is not the list's.
      def perform(action)
        case action
        when "tui.select.up" then step(-1)
        when "tui.select.down" then step(1)
        when "tui.select.pageUp" then go(@selected - page)
        when "tui.select.pageDown" then go(@selected + page)
        when "tui.editor.cursorLineStart" then go(0)
        when "tui.editor.cursorLineEnd" then go(@matches.size - 1)
        when "tui.editor.deleteCharBackward" then erase
        when "tui.select.confirm" then selected ? :chosen : :handled
        when "tui.select.cancel" then :cancelled
        end
      end

      # The size of the window from now on.
      def resize(width, height)
        @width = width
        @height = height
      end

      # The rows of the window, each an Array of [text, style]. The styles are
      # :text, :dim, :note, :selected and :match.
      def rows
        head = heading_rows
        shown, under = shares(head.size)
        rows = head.dup
        @item_row_map = Array.new(head.size, nil) #: Array[Integer?]
        if search_row?
          rows << clip([["> ", :dim], [typed, :text]], @width)
          @item_row_map << nil
        end
        item_lines, item_map = item_rows_with_map(shown, under)
        rows.concat(item_lines)
        @item_row_map.concat(item_map)
        status = status_row(shown)
        if status
          rows << status
          @item_row_map << nil
        end
        @item_row_map = @item_row_map.first(@height)
        rows.first(@height)
      end

      # Selects the item rendered at +row_offset+ (0-based in #rows) and returns
      # :chosen when an item row was clicked.
      def click_row(row_offset)
        return nil unless @item_row_map && row_offset >= 0

        idx = @item_row_map[row_offset]
        return nil unless idx && idx < @matches.size

        @selected = idx
        :chosen
      end

      # Puts +items+ in place of those listed; the chosen one stays chosen.
      def replace(items)
        kept = selected&.value
        @all = items.dup
        @finder = nil
        refilter
        @selected = 0
        select(kept)
      end

      # Chooses the item of +value+, if it is listed, and says whether it is.
      def select(value)
        at = @matches.index { |item, _| item.value == value }
        @selected = at if at
        !at.nil?
      end

      # The column and row of the cursor in the search line, where an input
      # method composes; nil in a list without a search.
      def cursor
        return unless search_row?

        [(2 + Cells.sum(typed.grapheme_clusters)).clamp(0, Cells.at_least(@width - 1, 0)), heading_rows.size]
      end

      private

      def search_row? = @search && @height >= 2

      # The end of what is searched for, which fits after "> " with the cursor.
      def typed
        clusters = @query.grapheme_clusters
        used = Cells.sum(clusters)
        used -= Cells.width(clusters.shift.to_s) while used > Cells.at_least(@width - 3, 0)
        clusters.join
      end

      # As much of the heading as leaves one item to be seen.
      def heading_rows
        return [] if @heading.empty?

        rows = @heading.split("\n").flat_map do |line|
          blank = [["", :note]] #: Array[run]
          line.empty? ? [blank] : Cells.wrap([[line, :note]], Cells.at_least(@width, 1))
        end #: Array[Array[run]]
        rows.first(Cells.at_least(@height - (search_row? ? 2 : 1), 0)).map { |row| clip(row, @width) }
      end

      # How many items are shown under +head+ rows of heading.
      def room(head)
        free = @height - head - (search_row? ? 1 : 0)
        status = @loading || !@note.empty? || @matches.size > capped(free)
        Cells.at_least(capped(free - (status ? 1 : 0)), 1)
      end

      def capped(count) = count < @most ? count : @most

      def page = room(heading_rows.size)

      # How many items are shown, and the rows under the chosen one: those take
      # what is left, but always leave that item to be seen.
      def shares(head)
        shown_detail = active_detail
        return [room(head), []] if shown_detail.empty? || @matches.empty?

        free = @height - head - (search_row? ? 1 : 0)
        under = shown_detail.first(Cells.at_least(free - 2, 0))
        status = @loading || !@note.empty? || @matches.size > capped(free - under.size)
        [Cells.at_least(capped(free - under.size - (status ? 1 : 0)), 1), under]
      end

      def active_detail
        return @detail unless @detail.empty?

        preview_fn = @preview
        return [] unless preview_fn && @width >= 60

        item = selected
        return [] unless item

        cache_key = item.title
        lines = @preview_cache[cache_key]
        unless lines
          raw = preview_fn.call(item)
          lines = (raw || []).first(4).map { |line| Picker.line(line.to_s) }.reject(&:empty?)
          @preview_cache.clear if @preview_cache.size >= 256
          @preview_cache[cache_key] = lines
        end
        lines.map { |line| [["    #{line}", :dim]] }
      end

      def item_rows_with_map(shown, under)
        if @matches.empty?
          empty_rows = [clip([["  #{nothing}", :dim]], @width)] #: Array[Array[run]]
          empty_map = [nil] #: Array[Integer?]
          return [empty_rows, empty_map]
        end

        first = (@selected - (shown / 2)).clamp(0, Cells.at_least(@matches.size - shown, 0))
        visible = @matches[first, shown].to_a
        @page_widest = visible.map { |item, _| label_width(item) }.max.to_i
        lines = [] #: Array[Array[run]]
        map = [] #: Array[Integer?]
        visible.each_with_index do |(item, found), offset|
          place = first + offset
          lines << row(item, found, place == @selected)
          map << place
          next unless place == @selected

          under.each do |runs|
            lines << clip(runs, @width)
            map << nil
          end
        end
        result = [lines, map] #: [Array[Array[run]], Array[Integer?]]
        result
      ensure
        @page_widest = nil
      end

      def nothing
        return "loading…" if @loading

        @query.strip.empty? ? @empty : "No matches"
      end

      def status_row(shown)
        parts = [] #: Array[String]
        parts << "(#{@selected + 1}/#{@matches.size})" if @matches.size > shown
        parts << "loading…" if @loading && !@matches.empty?
        parts << Picker.line(@note) unless @note.empty?
        clip([["  #{parts.join(" · ")}", :dim]], @width) unless parts.empty?
      end

      def row(item, found, chosen)
        style = chosen ? :selected : :text
        in_title, in_description = places(item, found)
        lead = @query.strip.empty? ? item.lead : ""
        label = [] #: Array[[String, Symbol]]
        label << [lead, :dim] unless lead.empty?
        label.concat(marked(item.title, in_title, style))
        item.marks.each { |mark| label << [" #{mark}", :note] }
        prefix = [[chosen ? "→ " : "  ", style]] #: Array[[String, Symbol]]
        description = marked(item.description, in_description, :dim)
        clip(prefix + beside(label, description), @width)
      end

      # +label+ with +description+ in its column or at the right edge.
      def beside(label, description)
        wide = @width - 2
        # A description of no width is none.
        return clip(label, wide) if fits?(description, 0)

        if @side == :right
          taken = cells(description)
          return clip(label, wide) if taken + 2 > wide / 2

          padded(clip(label, wide - taken - 2), wide - taken) + description
        else
          widest = @page_widest || @widest
          two_fifths = wide * 2 / 5
          cap = COLUMN.end < two_fifths ? COLUMN.end : two_fifths
          floor = COLUMN.begin < cap ? COLUMN.begin : cap
          column = (widest + 2).clamp(floor, cap > floor ? cap : floor)
          desc_room = wide - column
          if desc_room < 8
            half = (wide / 2) - 2
            label_w = cells(label)
            column = (label_w < half ? label_w : half) + 2
            desc_room = wide - column
          end
          return clip(label, wide) unless desc_room >= 6

          padded(clip(label, column - 2), column) + clip(description, desc_room)
        end
      end

      def padded(runs, width)
        space = [" " * Cells.at_least(width - cells(runs), 0), :text] #: run
        runs + [space]
      end

      def cells(runs) = runs.sum { |text, _| Cells.of(text) }

      # Whether +runs+ take no more than +wide+ cells. A long text, which every
      # key would otherwise read to its end, is read no further than tells.
      def fits?(runs, wide)
        wide >= 0 && runs.all? do |text, _|
          next (wide -= text.length) >= 0 if text.ascii_only?

          text.each_grapheme_cluster.all? { |cluster| (wide -= Cells.width(cluster)) >= 0 }
        end
      end

      # The most of +runs+ that fits in +wide+ cells, marked when something is
      # left out.
      def clip(runs, wide)
        return runs if fits?(runs, wide)

        kept = [] #: Array[[String, Symbol]]
        left = wide - 1
        runs.each do |text, style|
          part = +""
          full = text.each_grapheme_cluster.any? do |cluster|
            left -= Cells.width(cluster)
            next true if left.negative?

            part << cluster
            false
          end
          kept << [part, style] unless part.empty?
          return wide.positive? ? kept << ["…", style] : [] if full
        end
        kept
      end

      # The places of what was found in the title and in the description, as
      # indexes of their characters.
      def places(item, found)
        if found && !item.search
          at = found.positions
          skip = item.title.length + 1
          [at.select { |place| place < item.title.length }, at.filter_map { |place| place - skip if place >= skip }]
        else
          wanted = found ? @query : @highlight
          return [[], []] if wanted.strip.empty?

          [Fuzzy.match(wanted, item.title)&.positions || [], []]
        end
      end

      # +text+ in runs of +style+, with the characters at +places+ marked.
      def marked(text, places, style)
        return [] if text.empty?
        return [[text, style]] if places.empty?

        at = 0
        runs = [] #: Array[[String, Symbol]]
        text.each_grapheme_cluster do |cluster|
          as = places.any? { |place| place >= at && place < at + cluster.length } ? :match : style
          last = runs.last
          if last && last[1] == as
            runs[-1] = [last[0] + cluster, as]
          else
            runs << [cluster, as]
          end
          at += cluster.length
        end
        runs
      end

      def answer(text)
        at = @matches.index { |item, _| item.key&.casecmp?(text) }
        if !at && text.match?(/\A[1-9]\z/)
          idx = text.to_i - 1
          at = idx if idx < @matches.size
        end
        return :handled unless at

        @selected = at
        :chosen
      end

      def erase
        return :handled if @query.empty?

        @query = +@query.grapheme_clusters[0...-1].to_a.join
        search_again
      end

      def search_again
        refilter
        @selected = 0
        :handled
      end

      def refilter
        # A matcher is told of every change, a blank query among them.
        matched = @matcher&.filter(@all, @query)
        @matches =
          if @query.strip.empty?
            @all.map { |item| [item, nil] }
          else
            matched ||= (@finder ||= Fuzzy::Search.new(@all) { |item| item.searched }).filter(@query)
            matched.map { |found| [found.item, found] }
          end #: Array[[Item, Fuzzy::Found[Item]?]]
        widest = 0
        limit = COLUMN.end
        @matches.each do |item, _|
          w = label_width(item)
          if w >= limit
            widest = limit
            break
          end
          widest = w if w > widest
        end
        @widest = widest
      end

      def label_width(item)
        widest_start(item.title) + item.marks.sum { |mark| widest_start(mark) + 1 }
      end

      # The cells of as much of +text+ as can widen the column, which has at
      # most COLUMN.end of them: a long mark costs a key no more than a short one.
      # Every item is asked on every key, so each text is measured once.
      def widest_start(text)
        return text.length > COLUMN.end ? COLUMN.end : text.length if text.ascii_only?

        @starts[text] ||= Cells.of(text[0, COLUMN.end].to_s)
      end

      def step(by)
        @selected = (@selected + by) % @matches.size unless @matches.empty?
        :handled
      end

      def go(place)
        @selected = place.clamp(0, Cells.at_least(@matches.size - 1, 0))
        :handled
      end
    end
  end
end
