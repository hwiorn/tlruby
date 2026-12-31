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
          Picker::Item.new(value: true, title: "Yes", description: "Allow this call once"),
          Picker::Item.new(value: false, title: "No", description: "Decline and continue")
        ].freeze

        # What the user may answer to a call that needs permission.
        ONCE = Picker::Item.new(value: :once, title: "Once", description: "Allow this call once")
        REFUSAL = Picker::Item.new(value: :deny, title: "No", description: "Decline and continue")
        GRANTS = [
          ONCE,
          Picker::Item.new(value: :session, title: "This session", description: "Allow for this session"),
          Picker::Item.new(value: :always, title: "Always", description: "Always allow and remember"),
          REFUSAL
        ].freeze
        ONCE_ONLY = [ONCE, REFUSAL].freeze
        # What shows nothing, or is lost where a row breaks.
        UNSEEN = /[\p{Space}\p{Cc}\p{Cf}]/

        # Metadata labels shown in the approval panel.
        META_LABELS = %w[Program Argument Executable\ file Working\ folder Scope Exact\ command].freeze

        # The plugin's +question+, the tool and all it was given. A control
        # character is shown by its number: it could hide what stands after it.
        def self.text(question, call)
          given = call.arguments.map do |name, value|
            "#{name}: #{value.is_a?(String) ? value : JSON.generate(value)}"
          end
          shown = [question, "", call.name, *given, *exact(call)].map { |part| CLI.text(part) }.join("\n")
          TUI.numbered(KeyMask::SHARED.conceal(shown))
        end

        # Styled runs for each line of the approval panel.
        def self.rows(question, call)
          lines = text(question, call).split("\n", -1)
          tool_line = false
          in_call = false
          arg_role = :body
          lines.map do |line|
            if line.empty?
              in_call = true
              tool_line = true
              arg_role = :body
              next [[line, :text]]
            end
            if tool_line
              tool_line = false
              next [[line, :ruby_strong]]
            end
            runs, next_role = style_line(line, in_call: in_call, arg_role: arg_role)
            arg_role = next_role
            runs
          end
        end

        def self.style_line(line, in_call:, arg_role: :body)
          if line.start_with?("Reason: ")
            [[["Reason: ", :warning_strong], [line.delete_prefix("Reason: "), :warning]], :body]
          elsif line.start_with?("Judge: ")
            [[["Judge: ", :note], [line.delete_prefix("Judge: "), :body]], :body]
          elsif line.start_with?("Exact command: ")
            val = line.delete_prefix("Exact command: ")
            [[["Exact command: ", :muted], *highlight_escapes(val)], :body]
          elsif (label = META_LABELS.find { |name| line.start_with?("#{name}: ") })
            prefix = "#{label}: "
            val_role = case label
                       when "Program", "Executable file" then :inline
                       when "Argument" then :code
                       when "Working folder" then :bullet
                       when "Scope" then :dim
                       else :body
                       end
            [[[prefix, :muted], [line.delete_prefix(prefix), val_role]], :body]
          elsif in_call && (colon = line.index(": "))
            key = line[0, colon].to_s
            val = line[(colon + 2)..].to_s
            val_role = value_role_for(key, val)
            [[["#{key}: ", :accent_strong], [val, val_role]], val_role]
          elsif in_call
            [[[line, arg_role]], arg_role]
          else
            [[[line, :body]], :body]
          end
        end

        def self.value_role_for(key, val)
          case key
          when "command" then :code
          when "path", "file_path", "cwd" then :inline
          when "old_string", "oldText" then :removed
          when "new_string", "newText" then :added
          else
            val.match?(/\A(?:-?\d+(?:\.\d+)?|true|false|null)\z/) ? :bullet : :body
          end
        end

        def self.highlight_escapes(text)
          parts = text.split(/(\\u[0-9a-fA-F]{4}|<U\+[0-9A-F]{4,6}>)/).reject(&:empty?)
          return [[text, :dim]] if parts.empty?

          parts.map do |part|
            role = part.match?(/\A(?:\\u[0-9a-fA-F]{4}|<U\+[0-9A-F]{4,6}>)\z/) ? :warning : :dim
            [part, role]
          end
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
          super("Approve this call?", Approval.rows(question, call), choices, safe: choices.fetch(-1).value,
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

          digit_choice = typed && modifiers.empty? && typed.match?(/\A[1-9]\z/) && typed.to_i <= @choices.items.size
          if found.intersect?(ANSWERING) || digit_choice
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

        # Docks the approval panel at the bottom (Pi-style) above the input box
        # instead of floating in the middle of the conversation.
        def lay(width, height)
          full = width < NARROW || height < LOW
          wide = width
          inner = Cells.at_least(wide - 2, 0)
          limit = height < CHROME + 4 ? height : CHROME + 4
          most = full ? height : Cells.at_least(height * 4 / 5, limit)
          chrome = most > 3 ? 3 : 2
          foot = below_rule(inner, Cells.at_least(most - chrome, 0))
          room = Cells.at_least(most - chrome - foot.size, 0)
          across = Cells.at_least(inner, 3)
          fit(across, room)
          body = @needed ||= needed(room)
          tall = Popup.at_most(chrome + body + foot.size, height)
          x = 0
          y = height - tall
          content = body.zero? ? Array.new : @conversation.rows(across, body)
          @top = y
          @tall = tall
          @body = [1, y + 1, inner, body]
          @foot_top = y + 1 + body + (chrome == 3 ? 1 : 0)
          @foot_height = foot.size
          @scrollbar_col = x + wide - 1
          bar = (metrics = body_scroll_metrics) && Scrollbar.glyphs(total: metrics[0], visible: metrics[1], offset: metrics[2])
          first = @view.shown.first
          above = !body.zero? && first && (first.line.positive? || first.row.positive?)
          below = !body.zero? && !@view.following?
          rows = [
            docked_rule(wide, @title, (" ↑ more " if above), role: :ruby),
            *Array.new(body) { |row| pad_row(content[row] || [], inner, border_right: bar&.fetch(row)) },
            (docked_rule(wide, "", (" ↓ more " if below), role: :dim) if chrome == 3),
            *foot.map { |runs| pad_row(runs, inner) },
            pad_row(footer(inner), inner)
          ].compact
          [x, y, wide, tall, rows.first(tall)]
        end

        def docked_rule(width, title = "", mark = nil, role: :accent)
          note = mark && cells([[mark, :note]]) <= width ? mark : ""
          free = width - cells([[note, :note]])
          runs = [] #: Array[Cells::run]
          if !title.empty? && free > 6
            shown = Cells.fit(title, free - 6)
            title_role = role == :ruby ? :ruby_strong : :accent_strong
            runs.push(["── ", role], [shown, title_role], [" ", role])
            free -= Cells.sum(shown.grapheme_clusters) + 4
          end
          runs.push(["─" * Cells.at_least(free, 0), role], [note, :note])
        end

        def pad_row(runs, inner, border_right: nil)
          fitted = Cells.fit_runs(runs, inner)
          rest = Cells.at_least(inner - cells(fitted), 0)
          if border_right
            [[" ", :text], *fitted, [" " * rest, :text], border_right]
          else
            [[" ", :text], *fitted, [" " * (rest + 1), :text]]
          end
        end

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
