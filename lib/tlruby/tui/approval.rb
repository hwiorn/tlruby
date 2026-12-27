# frozen_string_literal: true

require "json"
require_relative "popup"

module TLRuby
  module TUI
    class Popup
      # Whether a paste is the window's.
      def takes_paste? = true

      # Something is typed that goes by the window to the input box.
      def note_typing = nil

      # The window is on top again, and has to be seen anew.
      def shown_anew = nil

      # The question that approves a call of a tool. It comes while the user may
      # be typing: what is typed then goes into the input box, and no key
      # answers until the window has been on the screen, with nothing typed, for
      # QUIET seconds. It starts at No, and no letter answers.
      class Approval < Question
        QUIET = 0.5
        ANSWERING = ["tui.select.up", "tui.select.down", "tui.select.confirm", *CLOSING].freeze
        CHOICES = [
          Picker::Item.new(value: true, title: "Yes", description: "Run this call once"),
          Picker::Item.new(value: false, title: "No", description: "Do not run it; the run goes on")
        ].freeze

        # The plugin's +question+, the tool and all it was given. A control
        # character is shown by its number: it could hide what stands after it.
        def self.text(question, call)
          given = call.arguments.map do |name, value|
            "#{name}: #{value.is_a?(String) ? value : JSON.generate(value)}"
          end
          TUI.numbered([question, "", call.name, *given].map { |part| CLI.text(part) }.join("\n"))
        end

        def initialize(question, call, clock:, keys:, effects:, mouse: true, &answered)
          super("Approve this call?", Approval.text(question, call), CHOICES, safe: false, keys: keys,
                effects: effects, mouse: mouse, &answered)
          @clock = clock
          # Since when the window is on the screen with nothing typed.
          @since = nil #: Float?
        end

        def draw(frame, height)
          super
          @since ||= @clock.call if @drawn
        end

        def note_typing
          @since &&= @clock.call
        end

        def shown_anew
          @since = nil
        end

        def takes_paste? = @conversation.searching?

        def key(name, modifiers, typed)
          if @conversation.searching?
            taken = super
            # Back at the choices, the quiet starts anew.
            note_typing unless @conversation.searching?
            return taken
          end

          found = @keys.actions(name, modifiers, :list)
          if found.intersect?(ANSWERING)
            since = @since or return :handled
            return @clock.call - since < QUIET ? :handled : super
          end
          return super if found.intersect?(CONTENT)
          return :handled unless typed || found.any? { |action| Editor::ACTIONS.key?(action) } ||
                                 @keys.actions(name, modifiers, :box).include?("app.clipboard.pasteImage")

          note_typing
          :box
        end

        private

        def hints
          scroll = hint("scroll", key_names("tui.altScreen.pageUp", "tui.altScreen.pageDown", joined: "/"))
          move = hint("choose", key_names("tui.select.up", "tui.select.down"))
          confirm = hint("confirm", key_names("tui.select.confirm"))
          refuse = hint("refuse", key_names("tui.select.cancel"))
          forms([scroll, move, confirm, refuse], [scroll, move, confirm], [scroll, confirm], [refuse])
        end
      end
    end

    class App
      # Asks whether +call+ may run, with the +question+ of a plugin, and waits
      # for the answer. No answer refuses.
      def ask(question, call)
        answer = Thread::Queue.new
        flush
        window = Popup::Approval.new(question, call, clock: @clock, **popup_parts) { |value| answer << (value == true) }
        @question = window
        push_popup(window)
        forget = @cancel&.on_abort do
          @popups.delete(window)
          answer << false
        end
        begin
          answer.pop == true ? true : REFUSED
        ensure
          forget&.call
          @popups.delete(window)
          @question = @popups.filter_map { |open| open if open.is_a?(Popup::Approval) }.last
          changed
        end
      end

      private

      # A key that a question leaves to what is under it. What is typed goes
      # where it went before the question came: into the search or the line of an
      # open list, the conversation search, or the input box.
      def typed_below(name, modifiers)
        action = bound(name, modifiers, :box)
        return paste_clipboard if action == "app.clipboard.pasteImage"

        typed = typed_text(name, modifiers)
        return if write_listed(action, typed)
        return @conversation.key(@keys.actions(name, modifiers, :search), typed) if @conversation.searching?

        if action && Editor::ACTIONS.key?(action) then @editor.perform(action)
        elsif typed then @editor.type(typed)
        end
      end

      # Gives the open list +typed+, or has it rub out, when it takes text, and
      # says whether it does.
      def write_listed(action, typed)
        window = @window or return false
        picker = window.picker
        return false unless picker.takes_text?

        if typed then picker.is_a?(SkillsWindow) ? picker.fill(typed) : picker.type(typed)
        elsif action == "tui.editor.deleteCharBackward"
          picker.is_a?(SessionBrowser) ? picker.key([action], nil) : picker.perform(action)
        end
        read_browser(picker) if picker.is_a?(SessionBrowser)
        true
      end
    end
  end
end
