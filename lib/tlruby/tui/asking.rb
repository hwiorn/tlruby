# frozen_string_literal: true

require_relative "app"
require_relative "../on_demand"
require_relative "keybindings"
require_relative "picker"
require_relative "screen"
require_relative "transcript"

module TLRuby
  module TUI
    # Asks questions on the screen before a conversation starts, one window at a
    # time. A signal that ends the run ends it here too.
    class Asking
      WAIT_SECONDS = 0.5

      # Yields an Asking while +screen+ is open, and closes it after.
      def self.open(screen, input, keys:)
        screen.trapping do |signals|
          screen.open
          yield new(screen, input, signals, keys)
        ensure
          screen.close
        end
      end

      def initialize(screen, input, signals, keys)
        @screen = screen
        @input = input
        @signals = signals
        @keys = keys
      end

      # Starts at No.
      def yes?(heading)
        picker = Picker.question(heading, Picker.yes_no("").items, selected: 1)
        chosen?(picker) && picker.selected&.value == true
      end

      # The value of the chosen [title, value], or nil when the list was left.
      def choose(heading, choices)
        items = choices.map { |title, value| Picker::Item.new(value: value, title: title) }
        picker = Picker.question(heading, items)
        picker.selected&.value if chosen?(picker)
      end

      # The values marked among [title, value, marked], or nil when the list was
      # left.
      def several(heading, choices)
        list = Checklist.new(heading, choices)
        list.marked if chosen?(list)
      end

      private

      def chosen?(window)
        loop do
          draw(window)
          # A signal is seen within one wait, as the app waits for keys.
          ready = @input.wait_readable(WAIT_SECONDS)
          signalled if @signals.wait_readable(0)
          taken = 0
          while Ratatui::Events.poll(0)
            taken += 1
            outcome = take(window, Ratatui::Events.read)
            return outcome == :chosen if outcome == :chosen || outcome == :cancelled
          end
          # A terminal that is gone stays readable.
          sleep(0.01) if ready && taken.zero?
        end
      end

      def take(window, event)
        if event[:type] == :mouse
          action = event[:action]
          if action == :scroll_up
            window.perform("tui.select.up")
          elsif action == :scroll_down
            window.perform("tui.select.down")
          elsif action == :down && event[:button] == :left && (top = @last_top) && (tall = @last_rows) && window.is_a?(Picker)
            row = event[:row]
            if row && row >= top && row < top + tall
              return :chosen if window.click_row(row - top) == :chosen
            end
          end
          return
        end
        return unless event[:type] == :key && event[:kind] != :release

        name, modifiers = event.values_at(:key, :modifiers)
        # The keys of the lists in the conversation.
        action = @keys.actions(name, modifiers, :list).find { App::WINDOW_KEYS.include?(_1) }
        if action then window.perform(action)
        elsif name.is_a?(String) && (modifiers - [:shift]).empty? then window.type(name)
        end
      end

      def draw(window)
        @screen.draw do |frame|
          width = frame.area.width
          height = frame.area.height
          window.resize(width, Cells.at_least(height - 1, 1))
          rows = window.rows
          top = Cells.at_least(height - rows.size, 0)
          @last_top = top
          @last_rows = rows.size
          frame.render_widget(Cells.line([["─" * width, :dim]]), Ratatui::Rect.new(0, top - 1, width, 1)) if top.positive?
          rows.each_with_index do |runs, idx|
            frame.render_widget(Cells.line(runs), Ratatui::Rect.new(0, top + idx, width, 1))
          end
        end
      end

      def signalled
        @signals.read_nonblock(256).each_line(chomp: true) do |name|
          case name
          when "TSTP" then @screen.suspend
          when "CONT" then @screen.reopen
          when "INT" then raise Interrupt
          when "TERM", "HUP" then raise SignalException, name
          end
        end
      end
    end
  end
end
