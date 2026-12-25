# frozen_string_literal: true

require_relative "../watch"
require_relative "runs"
require_relative "tool_shown"

module TLRuby
  module TUI
    # The places of the screen that plugins fill. Each entry is a function of a
    # small read-only state, a width and a room, giving rows of runs. It is run
    # again only when something it read has changed or the time it asked for
    # has come.
    class Slots
      # What entries may read. Nothing of it can be written.
      State = Data.define(:model, :cwd, :thinking, :running, :tools, :turns, :seconds, :tokens_in, :tokens_out)

      # The places; in status_items the entries share one row, everywhere else
      # they stand under each other and share the rows.
      PLACES = %i[above_input below_input status_items side_panel notices tool_result banner].freeze
      # The seconds an entry may take to draw.
      LIMIT = 0.002
      # No entry is drawn again sooner than this for a time it asked for.
      SOONEST = 0.1
      # The tool calls an entry under results keeps a picture for.
      KEPT_MOST = 256

      # The state as one entry sees it, noting what it read.
      class View
        # What was read, and in how many seconds to draw again.
        # @dynamic read, wanted
        attr_reader :read, :wanted

        def initialize(state)
          @state = state
          @read = {} #: Hash[Symbol, untyped] # the values of State's members
          @wanted = nil #: Float?
        end

        # State's members, each noted when read.
        def model = note(:model)
        def cwd = note(:cwd)
        def thinking = note(:thinking)
        def running = note(:running)
        def tools = note(:tools)
        def turns = note(:turns)
        def seconds = note(:seconds)
        def tokens_in = note(:tokens_in)
        def tokens_out = note(:tokens_out)

        # Asks to be drawn again in +seconds+, as a clock would.
        def again_in(seconds)
          @wanted = seconds.to_f
        end

        private

        def note(field) = @read[field] = @state.public_send(field)
      end

      Item = Data.define(:place, :plugin, :order, :serial, :limit, :draw)

      # What a plugin holds of a place it filled.
      class Handle
        # @dynamic item
        attr_reader :item

        def initialize(slots, item)
          @slots = slots
          @item = item
        end

        # Says that the plugin's own data changed: the entry is drawn again.
        # Once the plugin is unloaded this does nothing.
        def changed = @slots.changed(item)
      end
      Kept = Data.define(:rows, :read, :width, :room, :due)

      def initialize(watch)
        @watch = watch
        @items = {} #: Hash[Symbol, Array[Item]]
        kept = {} #: Hash[Item, Hash[ToolShown?, Kept]]
        @kept = kept.compare_by_identity
        @serial = 0
        @listener = nil #: (^() -> void)?
        @drawing = nil #: Item?
      end

      # The block is called when the screen has to be drawn again because of
      # something a plugin did: added, removed or changed a place.
      def on_change(&listener)
        @listener = listener
      end

      # Puts +draw+ into +place+; lower +order+ comes first. An entry under a
      # tool result is also told which one. Returns the plugin's handle.
      def add(place, plugin:, order: 0, limit: LIMIT, &draw)
        raise ArgumentError, "there is no place #{place}: use #{PLACES.join(", ")}" unless PLACES.include?(place)

        item = Item.new(place: place, plugin: plugin, order: order, serial: @serial += 1, limit: limit, draw: draw)
        @items[place] = [*@items.fetch(place) { [] }, item].sort_by { |held| [held.order, held.serial] }.freeze
        @listener&.call
        Handle.new(self, item)
      end

      # Takes away what +handle+ stands for.
      def remove(handle)
        item = handle.item
        return unless there?(item)

        @kept.delete(item)
        rest = @items.fetch(item.place) { [] }.reject { |held| held.equal?(item) }
        rest.empty? ? @items.delete(item.place) : @items[item.place] = rest.freeze
        @listener&.call
      end

      # Forgets what was drawn of +item+, unless it was taken away. An entry
      # that says so while it is drawn is not heard: its frame would ask for the
      # next one without end.
      def changed(item)
        return if item.equal?(@drawing) || !there?(item)

        @kept.delete(item)
        @listener&.call
      end

      # The rows of +place+ for +state+, at most +room+ of them and +width+
      # cells wide, at +now+ seconds.
      def draw(place, state, width:, room:, now:, tool: nil)
        items = @items[place]
        return Runs::EMPTY unless items
        return across(items, state, width, now) if place == :status_items

        rows = [] #: Array[untyped] # rows of runs, checked as they are drawn
        live = items.reject { |item| @watch.off?(item.plugin, place) }
        live.each_with_index do |item, index|
          share = (room - rows.size) / (live.size - index)
          rows.concat(picture(item, state, width, share, now, tool)) if share.positive?
        end
        rows.freeze
      end

      # Whether anything is registered for +place+.
      def any?(place) = @items.key?(place)

      # When the next entry wants to be drawn again after the frame drawn at
      # +shown+ seconds, or nil. A time that passed and was not taken up by that
      # frame belongs to a place that is no longer drawn.
      def due(shown) = @kept.values.flat_map(&:values).filter_map(&:due).select { |at| at > shown }.min

      # Every entry as [place, plugin, order].
      def who = @items.values.flat_map { |items| items.map { |i| [i.place, i.plugin, i.order] } }

      private

      def there?(item) = @items.fetch(item.place) { [] }.any? { |held| held.equal?(item) }

      # The entries of the status row stand beside each other, each with an even
      # part of what is left.
      def across(items, state, width, now)
        row = [] #: Array[untyped] # runs of several entries, checked as they are drawn
        live = items.reject { |item| @watch.off?(item.plugin, :status_items) }
        live.each_with_index do |item, index|
          gap = row.empty? ? 0 : 2
          share = (width - Runs.cells(row) - gap) / (live.size - index)
          next unless share.positive?

          part = picture(item, state, share, 1, now, nil).first
          next unless part && !part.empty?

          row << ["  ", :text].freeze if gap.positive?
          row.concat(part)
        end
        row.empty? ? Runs::EMPTY : [row.freeze].freeze
      end

      def picture(item, state, width, room, now, tool)
        pictures = (@kept[item] ||= {})
        kept = pictures[tool]
        return kept.rows if kept && kept.width == width && kept.room == room && !(kept.due && now >= kept.due) &&
                            kept.read.all? { |field, value| state.public_send(field) == value }

        view = View.new(state)
        @drawing = item
        fine, rows = @watch.run(item.plugin, item.place, item.limit) { item.draw.call(view, width, room, tool) }
        @drawing = nil
        rows = fine ? checked(item, rows, width, room) : Runs::EMPTY
        wanted = view.wanted
        due = now + (wanted > SOONEST ? wanted : SOONEST) if wanted && fine
        pictures.clear if pictures.size >= KEPT_MOST && !pictures.key?(tool)
        pictures[tool] = Kept.new(rows: rows, read: view.read, width: width, room: room, due: due)
        rows
      end

      def checked(item, rows, width, room)
        problem = Runs.problem(rows, width, room)
        return rows.map { |row| Runs.clean(row) }.freeze unless problem

        @watch.failed(item.plugin, item.place, problem, off: true)
        Runs::EMPTY
      end
    end
  end
end
