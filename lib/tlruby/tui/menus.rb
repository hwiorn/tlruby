# frozen_string_literal: true

# What the slash commands and the list windows do follows Pi's interactive mode
# (packages/coding-agent/src/modes/interactive/interactive-mode.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../note"
require_relative "../session/branches"
require_relative "../skill_call"
require_relative "completion"
require_relative "escape"
require_relative "picker"
require_relative "pickers"
require_relative "windows"

module TLRuby
  module TUI
    # The part of App with the list windows, the suggestions under the input box
    # and what the slash commands do there.
    class App
      # A list that stands in place of the input box, and what choosing in it
      # does; +left+ is what leaving it with nothing chosen does, and +moved+
      # what a move in it shows.
      class Window
        # @dynamic picker, choose, again, left, moved
        attr_reader :picker, :choose, :again, :left, :moved

        def initialize(picker, choose, again, left, moved = nil)
          @picker = picker
          @choose = choose
          @again = again
          @left = left
          @moved = moved
        end
      end

      # What a key does in a list window, and under the input box.
      WINDOW_KEYS = %w[tui.select.up tui.select.down tui.select.pageUp tui.select.pageDown tui.select.confirm
                       tui.select.cancel tui.editor.cursorLineStart tui.editor.cursorLineEnd
                       tui.editor.deleteCharBackward tui.editor.deleteCharForward].freeze
      SUGGESTION_KEYS = %w[tui.input.tab tui.select.up tui.select.down tui.select.pageUp tui.select.pageDown
                           tui.select.confirm].freeze
      ENDS = %w[tui.altScreen.top tui.altScreen.bottom].freeze
      # What stands for the message that has no record yet in the list of
      # /rewind: no record has an empty id.
      UNSAVED = ""

      # What the slash commands ask of the program.

      def session = @session #: Session::Store

      def profile = @profile

      def models
        live = @live
        live ? live.models : []
      end

      def use_model(model)
        live = @live or return
        live.use_model(model)
        show_model
        notice("Model: #{model.provider}/#{model.id}")
        warn_of_images(@editor.text)
      end

      def open_models(query)
        live = @live or return
        live.reread
        models = live.models
        return tell_no_model(live) if models.empty?

        choose(Pickers.models(models, current: live.model, query: query)) { |model| use_model(model) }
      end

      def tell_no_model(live) = notice("No model to choose. #{live.no_key}", :error)

      # Whether a message can be sent. Without a key it says how to give one,
      # and asks for a model when other providers have one. +again+ is for a
      # message the user sends now.
      def sendable?(again: false)
        live = @live or return true
        attempt do
          before = live.model
          if live.ready?(again: again)
            show_model unless Pickers.same?(live.model, before)
            return true
          end
          notice(live.no_key, :error)
          open_models("") if live.several?
        end
        false
      end

      # At the start, when several providers have a key and the user named no
      # model: the list of models, and then what the start still has to do.
      def choose_first_model(prompts)
        live = @live or return
        left = lambda do
          notice(live.no_key, :error)
          give_back(prompts.map { |parts| opened(parts) })
        end
        choose(Pickers.models(live.models, current: live.model), left: left) do |model|
          use_model(model)
          offer_to_go_on(prompts)
        end
      end

      def thinking_levels
        live = @live
        live ? live.thinking_levels : []
      end

      def use_thinking(level)
        live = @live or return
        live.use_thinking(level)
        show_model
        notice("Thinking level: #{live.thinking}")
      end

      def open_thinking
        live = @live or return
        choose(Pickers.thinking(live.thinking_levels, current: live.thinking)) { |level| use_thinking(level) }
      end

      def new_session
        live = @live or return
        return if switch_cancelled?("new")

        go_to_session("new") { live.fresh }
        notice("New session started")
      end

      def resume_session(named)
        live = @live or return
        attempt { resume_at(live.find(named)) }
      end

      # The other sessions of this folder, read once while a line is typed.
      def sessions
        @sessions ||= begin
          mine = @session&.path
          live = @live
          found = live ? live.sessions : Array.new
          found.reject { |info| mine && File.identical?(mine, info.path) }
        end
      end

      def open_tasks(filter: nil)
        owner = @live&.tasks or return notice("No tasks")
        require_relative "tasks_window"
        push_popup(TasksWindow.new(owner, filter: filter, **popup_parts) { |detail| push_popup(detail) })
      end

      def schedule_timer(seconds, task)
        owner = @live&.tasks or return nil
        owner.schedule(seconds, task)
      end

      def open_sessions
        source = ->(everywhere, order) { @live&.saved(everywhere: everywhere, order: order) }
        free = ->(provider, id, usage) { @live&.free_reply?(provider, id, usage) }
        browser = SessionBrowser.new(source, effects: @effects, keys: @keys, current: @session&.path, home: @home,
                                             free: free, mouse: @pointer, leaves: @waiting.held?, woken: ->(waiting) { read_browser(waiting) })
        choose(browser) { |path| resume_at(path) }
        read_browser(browser)
      end

      def open_forks
        messages = Session::Branches.user_messages(session.entries)
        return notice("No messages to fork from") if messages.empty?

        choose(Pickers.forks(messages)) { |id| fork_from(id) }
      end

      def open_branches
        rows = Session::Branches.rows(session.entries, leaf: session.leaf_id, home: @home)
        return notice("No entries in session") if rows.empty?

        current = rows.reverse_each.find(&:on_path)&.id
        choose(Pickers.branches(rows)) { |id| go_back_to(id, current) }
      end

      # The user's messages the model is still told, the newest first, with the
      # one just sent also while the session has no record of it yet. Choosing
      # one goes back to before it was sent, as choosing it in the tree does.
      def open_rewind
        kept = Session::Entry.context_entries(session.branch)
        current = session.leaf_id
        said = Session::Branches.user_messages(kept)
        going = unsaved_message
        typed = going && @waiting.typed(going)
        said << [UNSAVED, Waiting.words(going)] if going
        entries = said.reverse
        preview = lambda do |id|
          pos = entries.index { |eid, _| eid == id }
          entry = pos ? entries[pos] : nil
          text = entry ? entry[1] : nil
          line = text ? @transcript.user_block_line(text, from_end_index: pos) : nil
          @rewind_line = line
          @transcript.view.reveal(line, 0) if line
          changed
        end
        clear_preview = lambda do
          @rewind_line = nil
          @transcript.view.bottom
          changed
        end
        choose(Pickers.rewind(entries), moved: preview, left: clear_preview) do |id|
          @rewind_line = nil
          next go_back_to(id, current, rewinding: true) unless going && typed && id == UNSAVED

          take_back(going, typed, current)
        end
        first_entry = entries.first
        preview.call(first_entry[0]) if first_entry
      end

      def about = @live&.about

      def free_reply?(provider, id, usage) = !!@live&.free_reply?(provider, id, usage)

      def show_hotkeys = open_popup("Keys", @keys.help.join("\n"))

      private

      def menu_open? = !!(@window || @completion.picker)

      def close_menu
        if @window then (close_window unless todo_back?)
        elsif @completion.picker then @completion.perform("tui.select.cancel", @editor)
        # The search of the conversation, or what is selected in it.
        else @conversation.dismiss
        end
      end

      # A view inside the list of sessions is left before the list is.
      def close_window
        browser = @window&.picker
        return leave_window unless browser.is_a?(SessionBrowser) && browser.back

        changed(typed: true)
      end

      # --resume asks for a session before anything else: without one there is
      # nothing to do.
      def leave_window
        left = @window&.left
        @window = nil
        return attempt { left.call } if left
        return unless @waiting.held?

        @unpicked = true
        quit(0)
      end

      # Ctrl+R: the earlier input, to put one of them into the input box. It is
      # not sent, and Esc leaves the box as it was.
      def open_history
        list = Pickers.history(@history.entries) { |entry| @editor.shown(entry) }
        choose(list, again: "app.history.search") { |text| @editor.replace(text) }
      end

      # +again+ is the key that opened the list and moves down it when pressed
      # once more. +moved+ is told the value the list was moved to; what it showed
      # is then taken back by +left+ should another list take the place of this
      # one.
      def choose(picker, again: nil, left: nil, moved: nil, &choose)
        @completion.close
        before = @window
        before.left&.call if before&.moved
        @window = Window.new(picker, choose, again, left, moved)
        changed
      end

      def quit_from_window
        @unpicked = true if @waiting.held?
        @window = nil
        quit(0)
      end

      # A press while a list window is open. Esc and Ctrl+C come by way of
      # close_menu.
      def window_key(name, modifiers, typed)
        window = @window or return
        found = @keys.actions(name, modifiers, :list)
        return suspend_screen if found.include?("app.suspend")
        return leave_window if @waiting.held? && found.include?("app.exit")
        picker = window.picker
        return browse(window, picker, found, typed) if picker.is_a?(SessionBrowser)

        action = found.include?(window.again) ? "tui.select.down" : found.find { |one| WINDOW_KEYS.include?(one) }
        return scroll_behind(name, modifiers) unless action || typed

        result = if action then picker.perform(action)
                 elsif typed then picker.type(typed)
                 end
        case result
        when :chosen then chosen(window)
        when :cancelled then leave_window
        when SkillsWindow::Card then open_card(result)
        when SkillsWindow::Ask then ask_popup(result.title, result.text, result.choices, safe: result.safe, &result.answer)
        else
          listed = picker #: Picker
          window.moved&.call(listed.selected&.value)
        end
      end
      def browse(window, browser, found, typed)
        case (outcome = browser.key(found, typed))
        when :chosen then chosen(window)
        when :cancelled then leave_window
        when SessionDetails::Card then open_card(outcome)
        when SessionBrowser::Delete then delete_asked(browser, outcome)
        when SessionBrowser::Rename then rename_asked(browser, outcome)
        # A copy in the transcript: no notice in the running conversation.
        when Conversation::Request then take(outcome, nil)
        end
        read_browser(browser) if @window.equal?(window)
        changed(typed: true)
      end

      # A list in the place of the input box leaves the conversation in view:
      # the keys to its two ends still reach it.
      def scroll_behind(name, modifiers)
        @conversation.key(@keys.actions(name, modifiers, :box) & ENDS, nil)
      end

      def chosen(window)
        picker = window.picker #: Picker
        item = picker.selected or return
        @window = nil
        attempt { window.choose.call(item.value) }
        # A session that could not be opened leaves the choice still to make.
        attempt { open_sessions } if @waiting.held? && !@window
      end

      # A failure of what was asked for is shown, and the program goes on. One
      # of the class +passing+ is for the caller.
      def attempt(passing: nil)
        yield
      rescue StandardError => error
        raise if passing && error.is_a?(passing)

        notice("#{error.message}#{logged_at("tui.attempt", error)}", :error)
      end

      # Whether the open suggestions took the press. Esc and Ctrl+C close them
      # by way of close_menu.
      def suggestion_key?(name, modifiers)
        found = @keys.actions(name, modifiers, :list)
        return false if found.intersect?(App::PRESSED_TWICE)

        action = found.find { |one| SUGGESTION_KEYS.include?(one) } or return false
        case @completion.perform(action, @editor)
        when :handled then true
        when :submit
          submit
          true
        else false
        end
      end

      # The suggestions follow what is typed and erased, and end with any other
      # action.
      def suggest_again(action)
        return if App::PRESSED_TWICE.include?(action)

        if !action || action.start_with?("tui.editor.delete") then @completion.update(@editor)
        else @completion.close
        end
      end

      def cycle_model(by)
        live = @live or return
        attempt do
          live.reread
          models = live.models
          next tell_no_model(live) if models.empty?

          model = Pickers.cycle(models, live.model, by)
          next notice("Only one model available") if !model || Pickers.same?(model, live.model)

          live.use_model(model, source: "cycle")
          show_model
          level = live.thinking
          notice("Switched to #{model.id}#{" (thinking: #{level})" if level && level != "off"}")
          warn_of_images(@editor.text)
        end
      end

      def show_model
        live = @live or return
        @status.show(model: live.model.id, thinking: live.thinking)
      end

      # The list is shown at once, and filled while the screen goes on; so is
      # what one of its views reads. With the fiber blocking, as in Live: reading
      # must not warn on the screen.
      def read_browser(browser)
        return if @browsing.equal?(browser) || !browser.busy?

        Fiber.blocking { browser.step }
        task = @task
        return unless browser.busy? && task

        @browsing = browser
        task.async do
          watched do
            while browser.busy? && @window&.picker.equal?(browser)
              sleep(0)
              Fiber.blocking { browser.step }
              changed
            end
          ensure
            @browsing = nil if @browsing.equal?(browser)
          end
        end
      end

      def resume_at(path)
        live = @live or return
        mine = @session&.path
        return notice("Already in this session") if mine && File.identical?(mine, path)
        return if switch_cancelled?("resume", path)

        return unless go_to_session("resume") { live.open(path) }

        notice("Resumed session")
        # The pause is asked about before what the command line said goes out.
        offer_to_go_on(@waiting.release)
      end

      def fork_from(id)
        live = @live or return
        return if fork_cancelled?(id)

        said = "" #: String
        gone = go_to_session("fork") do
          store, said = live.fork(id)
          store
        end
        return unless gone

        shelve(@editor.text)
        @editor.replace(said)
        notice("Forked to new session")
      end

      def go_back_to(id, current, rewinding: false)
        leaf, said = Session::Branches.target(session.entries, id)
        return notice("Already at this point") if id == current && !said
        return if tree_cancelled?(id, current)

        move_back(leaf, current, said, rewinding: rewinding)
      end

      # The message on its way to the session, when it has words to be offered.
      def unsaved_message
        going = @waiting.going
        going unless going.nil? || Note.note?(going) || Waiting.words(going).strip.empty?
      end

      # Goes back to +leaf+, after which +content+ was sent while it had no
      # record: it is not sent, or its record is left behind.
      def take_back(content, typed, leaf)
        current = session.leaf_id
        return if tree_cancelled?(leaf.to_s, current)

        @waiting.withdraw(content)
        move_back(leaf, current, Escape.restore([typed], "").text, rewinding: true)
      end

      def move_back(leaf, current, said, rewinding:)
        live = @live or return
        leave_run
        draft = @editor.text
        session, _, agent = live.go_back(leaf)
        take_up_session(session, agent, [])
        tell_moved(leaf, current)
        # /rewind is asked for the message in the box; the tree keeps a draft.
        if said && (rewinding || draft.strip.empty?)
          shelve(draft)
          @editor.replace(SkillCall.read(said)&.typed(long_only) || said)
        end
        notice("Navigated to selected point")
      end

      # Opens a session with the block, ends the run and goes on with that
      # session, and answers whether it did. What was said while opening it
      # stays in view. What waited to be sent comes back to the box.
      def go_to_session(reason)
        live = @live or return
        mark = @transcript.mark
        store = yield
        if reason == "resume" && of_another_folder?(store)
          store.close
          return
        end
        warned = @transcript.since(mark)
        leave_run
        previous = @session&.path
        tell_leaving(reason, store.path)
        mark = @transcript.mark
        lock_paths = [previous, store.path].compact
        timeout = @input_lock_timeout || Session::InputLock::DEFAULT_TIMEOUT
        switched = false
        begin
          Session::InputLock.with_locks(lock_paths, timeout: timeout) do
            session, _, agent = live.switch(store)
            switched = true
            take_up_session(session, agent, warned + @transcript.since(mark))
            tell_arrived(reason, previous, session: session)
          end
        rescue Session::Error
          store.close unless switched
          raise
        end
        true
      end

      def take_up_session(session, agent, kept)
        @session = session
        @auto_session_id = session.id
        @auto_session_name = session.name
        @agent = agent
        @mend = false
        unsaved_lines = forget_conversation
        replay(session.branch)
        @history.load(session.branch)
        @transcript.add(kept)
        tell_not_saved(unsaved_lines)
        show_model
        changed
      end
    end
  end
end
