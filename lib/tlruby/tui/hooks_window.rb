# frozen_string_literal: true

require_relative "../pi_hooks"
require_relative "picker"

module TLRuby
  module TUI
    # /hooks: the hooks that are set, to be looked at and nothing else. Pure
    # state on the Picker: what it lists is read from the hooks again each time,
    # so that a plugin unloaded meanwhile is gone from it. A hook that is chosen
    # is shown in a window over the list, which follows it in the same way.
    class HooksWindow
      ALL = "All events"
      NONE = "No hooks are set."
      NONE_HERE = "No hooks are set for this event."
      GONE = "This hook is gone: its plugin was unloaded."
      OFF = "All hooks of plugins are off: disableAllHooks is set in your settings."

      # One screen: its heading, its list and what it says of an empty list.
      Screen = Data.define(:heading, :items, :empty)

      # +hooks+ is the kernel's, +log+ the file errors are written to, and +show+
      # takes the title of a hook that is looked at and what gives its text.
      def initialize(hooks:, log:, show:)
        @hooks = hooks
        @log = log
        @show = show
        # The screens gone through, the one shown last: [:top, nil], [:all, nil]
        # or [:event, name].
        @path = [[:top, nil]] #: Array[[Symbol, String | Integer | nil]]
        # Where the choice stood on each.
        @places = [0]
        @width = 80
        @height = 24
        @shown = nil #: Screen?
        @picker = Picker.new
        refresh
      end

      def selected
        refresh
        @picker.selected
      end

      def perform(action)
        refresh
        case action
        when "tui.select.cancel" then back
        when "tui.select.confirm" then open
        else @picker.perform(action)
        end
      end

      # The window has no search: what is typed changes nothing.
      def takes_text? = false

      def type(_text) = :handled

      def resize(width, height)
        @width = width
        @height = height
        @picker.resize(width, height)
      end

      def rows
        refresh
        @picker.rows
      end

      def cursor = @picker.cursor

      private

      def back
        return :cancelled if @path.size == 1

        @path.pop
        @places.pop
        @shown = nil
        refresh
        :handled
      end

      def open
        chosen = @picker.selected
        return :handled unless chosen

        kind, subject = chosen.value
        if kind == :hook
          show_hook(subject.to_i)
          return :handled
        end
        @places[-1] = place
        @path << chosen.value
        @places << 0
        @shown = nil
        refresh
        :handled
      end

      def place
        chosen = @picker.selected
        @picker.items.index { |item| item.equal?(chosen) }.to_i
      end

      # Builds the picker anew when what it would show has changed.
      def refresh
        kind, subject = @path.fetch(-1)
        screen = screen_of(kind, subject)
        shown = @shown
        return if shown && same?(shown, screen)

        at = shown ? place : @places.fetch(-1)
        @shown = screen
        last = screen.items.size - 1
        @picker = Picker.new(screen.items, heading: screen.heading, search: false, empty: screen.empty,
                                           selected: last.negative? ? 0 : at.clamp(0, last))
        @picker.resize(@width, @height)
      end

      def same?(one, other)
        told = ->(screen) { [screen.heading, screen.empty, screen.items.map { |i| [i.title, i.description, i.marks] }] }
        told.call(one) == told.call(other)
      end

      def screen_of(kind, subject)
        case kind
        when :top then top
        when :all then all
        else event(subject.to_s)
        end
      end

      def heading(title) = @hooks.disabled? ? "#{title}\n#{OFF}" : title

      # The events that have hooks, by name, each with them in the order they
      # run: the older hooks of an event before those under Pi's name.
      def by_event
        older, wrapping = @hooks.catalog.partition { |held| !held.point.start_with?("on:") }
        (older + wrapping).group_by { |held| held.point.delete_prefix("on:").delete_prefix("command:") }
      end

      def top
        items = by_event.map { |name, held| item(name, count(held.size), [:event, name]) }
        title = items.empty? ? "Hooks\n#{NONE}" : "Hooks"
        Screen.new(heading: heading(title), items: [*items, item(ALL, "", [:all, nil])], empty: NONE)
      end

      def all
        set = by_event
        items = PiHooks::Events::ALL.values.map do |spec|
          what = spec.feature ? "comes with #{spec.feature}" : count(set.fetch(spec.name, []).size)
          item(spec.name, what, [:event, spec.name])
        end
        Screen.new(heading: heading(ALL), items: items, empty: NONE)
      end

      def event(name)
        spec = PiHooks::Events::ALL[name]
        title = spec ? "#{name}: #{spec.fires}" : name
        items = by_event.fetch(name, []).map.with_index(1) do |held, number|
          what = [held.at, ("blocks" if held.guard)].compact.join(" · ")
          label = held.plugin
          if held.point.start_with?("command:")
            command = label.delete_prefix("Hook: ")
            label = File.basename(command.split.first.to_s)
          end
          item("#{number}. #{label}", what, [:hook, held.serial], marks: [held.off].compact)
        end
        empty = spec&.feature ? "Not available yet: it comes with #{spec.feature}." : NONE_HERE
        Screen.new(heading: heading(title), items: items, empty: empty)
      end

      # Shows the hook of +serial+, one of the list on the screen.
      def show_hook(serial)
        by_event.each do |name, held|
          next unless held.any? { |one| one.serial == serial }

          @show.call("Hook: #{name}", -> { hook_text(serial) })
        end
      end

      def hook_text(serial)
        by_event.each_value do |held|
          found = held.find { |one| one.serial == serial } or next
          return heading(detail(found, held))
        end
        GONE
      end

      def detail(found, held)
        seconds = found.seconds
        lines = [
          "Plugin: #{found.plugin}#{" (built-in)" if found.built_in}",
          "Defined at: #{found.at}",
          "Order: #{held.index(found).to_i + 1} of #{held.size}",
          "Blocks: #{found.guard ? "yes" : "no"}",
          ("Tools: #{found.only&.join(", ")}" if found.only),
          "Last run: #{seconds ? format("%.1f ms", seconds * 1000) : "not run yet"}",
          "Last error: #{found.error || "none"}",
          "Error log: #{@log}",
          "State: #{found.off || "on"}"
        ]
        # A name or an error must not add a line of its own.
        lines.compact.map { |line| Picker.line(line) }.join("\n")
      end

      def count(number) = number == 1 ? "1 hook" : "#{number} hooks"

      def item(title, description, value, marks: [])
        Picker::Item.new(value: value, title: title, description: description, marks: marks)
      end
    end
  end
end
