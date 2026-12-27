# frozen_string_literal: true

require "json"
require_relative "../key_mask"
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

        # What the user may answer to a call that needs permission.
        ONCE = Picker::Item.new(value: :once, title: "Once", description: "Run this call now")
        REFUSAL = Picker::Item.new(value: :deny, title: "No", description: "Do not run it; the run goes on")
        GRANTS = [
          ONCE,
          Picker::Item.new(value: :session, title: "This session", description: "The same call until you leave"),
          Picker::Item.new(value: :always, title: "Always", description: "The same call, saved in your settings"),
          REFUSAL
        ].freeze
        ONCE_ONLY = [ONCE, REFUSAL].freeze
        # What shows nothing, or is lost where a row breaks.
        UNSEEN = /[\p{Space}\p{Cc}\p{Cf}]/

        # The plugin's +question+, the tool and all it was given. A control
        # character is shown by its number: it could hide what stands after it.
        def self.text(question, call)
          given = call.arguments.map do |name, value|
            "#{name}: #{value.is_a?(String) ? value : JSON.generate(value)}"
          end
          shown = [question, "", call.name, *given, *exact(call)].map { |part| CLI.text(part) }.join("\n")
          TUI.numbered(KeyMask::SHARED.conceal(shown))
        end

        # The command of a bash call once more, as a JSON string with every
        # space and unseen character as an escape, so that two commands never
        # read alike. It is masked first: an escaped key would not be known.
        def self.exact(call)
          command = call.arguments["command"]
          return [] unless call.name == "bash" && command.is_a?(String)

          written = JSON.generate(KeyMask::SHARED.conceal(CLI.text(command))).gsub(UNSEEN) do |found|
            found.encode(Encoding::UTF_16BE).unpack("n*").map { |unit| format("\\u%04x", unit) }.join
          end
          ["Exact command: #{written}"]
        end

        def initialize(question, call, clock:, keys:, effects:, mouse: true, choices: CHOICES, dismissible: false, &answered)
          @dismissible = dismissible
          # The last choice of each list refuses, and is the one chosen at first.
          super("Approve this call?", Approval.text(question, call), choices, safe: choices.fetch(-1).value,
                keys: keys, effects: effects, mouse: mouse, &answered)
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
          # Leaving executable consent grants nothing and saves no answer.
          return :quit if @dismissible && found.include?("app.exit")
          return :close if @dismissible && @drawn && found.include?("tui.select.cancel")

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
      # Seconds a question waits before it looks at the time limit of the run.
      DEADLINE_CHECK = 0.1

      # Asks whether +call+ may run, with the +question+ of a plugin, and waits
      # for the answer. No answer refuses.
      def ask(question, call)
        put_to_user(question, call, Popup::Approval::CHOICES) == true ? true : REFUSED
      end

      # Asks what the user allows for +call+, and why it needs asking.
      def confirm_action(reason, call, once_only)
        choices = once_only ? Popup::Approval::ONCE_ONLY : Popup::Approval::GRANTS
        case put_to_user(reason, call, choices)
        when :once then :once
        when :session then :session
        when :always then :always
        else :deny
        end
      end

      private

      # Shows the approval popup and waits for the value of the choice taken;
      # nil when it was left, or the run was stopped or ran out of time.
      def put_to_user(question, call, choices)
        answer = Thread::Queue.new
        flush
        window = Popup::Approval.new(question, call, clock: @clock, choices: choices, **popup_parts) do |value|
          answer << [value]
        end
        @question = window
        push_popup(window)
        forget = @cancel&.on_abort do
          @popups.delete(window)
          answer << [nil]
        end
        begin
          await_answer(answer)
        ensure
          forget&.call
          @popups.delete(window)
          @question = waiting_question
          changed
        end
      end

      # Waits for what is put in +answer+, as a list of one. The wait wakes up
      # to give the question up, with nil, once the run is out of time.
      def await_answer(answer)
        until (settled = answer.pop(timeout: DEADLINE_CHECK))
          return if @agent&.run_expired?
        end
        settled.first
      end

      # The newest question still open, which the screen waits on again. The
      # window of the model's own questions is loaded only where it is asked.
      def waiting_question
        found = @popups.reverse.find do |open|
          open.is_a?(Popup::Approval) || (defined?(Popup::ModelQuestion) && open.is_a?(Popup::ModelQuestion))
        end
        found #: (Popup::Approval | Popup::ModelQuestion)?
      end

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
