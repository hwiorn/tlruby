# frozen_string_literal: true

# The full screen. What it does with keys, a run, a queued message and the
# signals of the terminal follows Pi's interactive mode
# (packages/coding-agent/src/modes/interactive at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require "io/console"
require "json"
require "ratatui"
require_relative "../agent/cancel"
require_relative "../agent/events"
require_relative "../cli"
require_relative "../cli/first_run"
require_relative "../clipboard"
require_relative "../llm/message"
require_relative "../modes/print"
require_relative "../tools/pipeline"
require_relative "builtin_commands"
require_relative "commands"
require_relative "completion"
require_relative "conversation"
require_relative "editor"
require_relative "effects"
require_relative "escape"
require_relative "history"
require_relative "keybindings"
require_relative "logo"
require_relative "error_watch"
require_relative "limits"
require_relative "menus"
require_relative "motion"
require_relative "screen"
require_relative "status_line"

module TLRuby
  module TUI
    # Where warnings go while tlruby runs a screen: into the conversation while
    # it is open, else to +err+, cleaned.
    class Notices
      def initialize(err)
        @err = err
        @app = nil #: App?
        @early = [] #: Array[String]
      end

      # Sends what comes from now on to +app+, with what came before it.
      def show_in(app)
        @app = app
        return unless app

        @early.each { |text| app.notice(text) }
        @early.clear
      end

      def puts(*lines) = lines.each { |line| say(line.to_s) }

      def write(*texts) = texts.each { |text| say(text.to_s) }

      # Nothing is held back; Ruby asks before it forks or starts a program.
      def flush = self

      private

      def say(text)
        said = TUI.clean(text).chomp
        return if said.empty?

        app = @app
        return app.notice(said) if app

        @early << said
        @err.puts(said)
      end
    end

    # The conversation on a full screen: it draws, reads keys and runs the
    # agent, all in one event loop.
    class App
      # A question of a plugin that waits for an answer.
      # +choices+ is the window of the answers, and +moved+ says that the arrows
      # were used on it.
      Question = Struct.new(:text, :call, :answer, :choices, :moved)

      # A narrower screen has no room for the ruby beside the words.
      ICON_COLUMNS = 30
      # How often the keys are looked at when nothing comes: rarely, since each
      # look wakes an idle program.
      KEY_WAIT_SECONDS = 0.5
      # How long an answer that keeps coming may hold the event loop.
      YIELD_SECONDS = 0.004
      REFUSED = "Not run: the user did not approve it."
      HINTS = "enter send · shift+enter or ctrl+j new line · esc interrupt · ctrl+c twice quit"
      # The keys that quit and show the keys act on an empty input box only.
      EMPTY_ONLY = %w[app.exit app.help.show].freeze
      # The keys whose second press does something the first did not.
      PRESSED_TWICE = %w[app.interrupt app.clear].freeze
      # What the bottom row says of a second press: seen without colour too.
      HINT_STYLE = Ratatui::Style.new.add_modifier(:bold).add_modifier(:reversed)
      NO_MODIFIERS = [] #: Array[Symbol]
      # The keys that pick an answer of a question.
      ANSWER_KEYS = %w[tui.select.up tui.select.down].freeze
      COPIED = "Copied last agent message to clipboard"
      # What the status row says of a run that ended as its last answer did.
      OUTCOMES = { "stop" => %i[done Done], "error" => %i[failed Failed],
                   "length" => %i[failed Failed] }.freeze #: Hash[String, [Symbol, Symbol]]
      # What an App that is told nothing of its terminal knows of it.
      NO_ENVIRONMENT = { "TERM" => "dumb" }.freeze

      def initialize(cwd:, model:, thinking:, home: nil, keys: Keybindings.new, motion: Motion.new(NO_ENVIRONMENT),
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, mouse: true,
                     clipboard: Clipboard.new, reporter: nil)
        @reporter = reporter
        @watch = nil #: HangWatch?
        @motion = motion
        @clock = clock
        @effects = Effects.new(motion)
        @conversation = Conversation.new(@effects, mouse: mouse)
        @transcript = @conversation.transcript
        @clipboard = clipboard
        # What the clipboard answered and is not said yet, and the copy that runs.
        @copied = Thread::Queue.new
        @copying = nil #: Agent::Cancel?
        @copier = nil #: Thread?
        @status = StatusLine.new(cwd: cwd, model: model, thinking: thinking, home: home)
        @home = home.to_s
        @keys = keys
        @history = History.new
        @editor = Editor.new(history: @history)
        @search = nil #: History::Search?
        # The entries of the answer being received, by the place of the block.
        @parts = {} #: Hash[Integer, Transcript::Said]
        @tools = {} #: Hash[String, Transcript::Tool]
        @busy = {} #: Hash[String, String]
        @steering = [] #: Array[String]
        # What is sent once the run is over.
        @follow_ups = [] #: Array[String]
        @user = nil #: LLM::UserMessage?
        @question = nil #: Question?
        @window = nil #: Window?
        @live = nil #: CLI::Live?
        @picking = nil #: Array[Array[LLM::Text | LLM::Image]]?
        @unpicked = false
        @sessions = nil #: Array[Session::List::Info]?
        @commands = Commands.new(failed: ->(error) { logged_at("tui.command", error) }) do |text, kind|
          notice(text, kind)
        end
        @completion = Completion.new(@commands)
        # Compaction is not here yet.
        BuiltinCommands.register(@commands, self, without: %w[compact])
        @running = @retrying = @dirty = @typed = @writing = false
        @retried = nil #: Agent::Event?
        @retry_due = 0.0
        @limit_until = nil #: Time?
        @drawn = @yielded = @shown = @cost = @flashed = 0.0
        @escape = Escape.new(clock: clock)
        # The name and modifiers of the press that waits.
        @held = [] #: Array[untyped] # untyped: the arguments of key
        # What the status row says, how the last answer ended, and the newest
        # characters of the answer that is arriving.
        @activity = nil #: Effects::Activity?
        @outcome = nil #: [Symbol, Symbol]?
        @glow = [] #: Array[Effects::arrival]
        @glowing = nil #: Transcript::Said?
        @wake = Thread::Queue.new
        @quit = Thread::Queue.new
        @screen = nil #: Screen?
        @agent = nil #: Agent::Loop?
        @session = nil #: Session::Store?
        @cancel = nil #: Agent::Cancel?
        @run = nil #: Async::Task?
        @failure = nil #: StandardError?
        # What the banner of a new conversation names.
        @banner = nil #: Logo::Banner?
        @model = TUI.clean(model)
        @folder = TUI.clean(home && !home.empty? && "#{cwd}/".start_with?("#{home}/") ? "~#{cwd.delete_prefix(home)}" : cwd)
        @transcript.said(:dim, "tlruby #{VERSION} · #{HINTS}")
        keys.problems.each { |problem| notice(problem) }
      end

      # Opens a new conversation: the banner stands first, and the keys follow
      # it without naming the program again.
      def greet
        banner = @banner = Logo::Banner.new(motion: @motion, version: VERSION, model: @model, folder: @folder, at: now)
        @transcript.open_with(banner, HINTS)
        changed
      end

      # Takes the background the terminal turns out to have, :dark or :light,
      # and draws everything anew with it.
      def background(value)
        @motion.background = value
        @effects.repaint
        @transcript.repaint
        changed
      end

      # Runs the screen until the user leaves it or a signal ends it, and
      # returns the exit status. +history+ is the conversation gone on with,
      # +prompts+ what to send at once.
      def run(screen, input, agent:, session:, history:, prompts:, notices:, first_run:, context: nil, live: nil,
              pick_session: false)
        @screen = screen
        @agent = agent
        @session = session
        @live = live
        # The prompts wait for the session that is still to be chosen.
        @picking = (prompts if pick_session)
        replay(history)
        greet if history.empty?
        # The instruction files that went into the system prompt.
        notice(context, :dim) if context
        @history.load(session.branch)
        status = 0
        stderr = $stderr
        begin
          # What anything else says must not land in the middle of a frame.
          # untyped: $stderr takes anything that can write, as Notices can.
          $stderr = notices #: untyped
          screen.trapping { |signals| status = drive(screen, input, signals, prompts, notices, first_run) }
        ensure
          $stderr = stderr
          notices.show_in(nil)
        end
        # A terminal that is gone ends this as its hang-up signal does, and what
        # failed on the way is no news.
        return 128 + Signal.list.fetch("HUP") if screen.lost?

        failure = @failure
        raise failure if failure

        status
      end

      # Takes one event of the loop.
      def receive(event)
        case event.type
        when "message_start" then started(event.message)
        when "message_update" then said(event.message, live: true)
        when "message_end" then ended(event.message)
        when "tool_execution_start"
          calling(event.tool_call_id.to_s, event.tool_name.to_s, event.args, began: now)
        when "tool_execution_update" then partly(event.tool_call_id.to_s, event.partial_result)
        when "tool_execution_end"
          called(event.tool_call_id.to_s, event.result, event.is_error == true, ended: now)
        when "auto_retry_start"
          waiting_for(event)
          notice(Modes::Print.retry_line(event))
        when "auto_retry_end", "limit_wait_start", "limit_wait_end" then waiting_for(event)
        end
        changed
      end

      # Takes one event of the terminal.
      def handle(event)
        act_on_waiting
        case event[:type]
        when :key then pressed(event) unless event[:kind] == :release
        when :paste
          @banner&.key(now)
          act_on_waiting(now: true)
          @escape.admit(nil)
          @escape.forget
          paste(event[:text]) unless @question
        when :mouse then return point(event)
        end
        changed(typed: true)
      end

      # Puts +text+ on the clipboard in a thread of its own, so that a program
      # that is slow or hangs holds up no key and no frame. Only the newest copy
      # matters, so one that still runs is ended. How it went is said on the
      # button of +press+; without one, +said+ tells of success.
      def copy(text, press = nil, said = COPIED)
        @copying&.abort!
        cancel = @copying = Agent::Cancel.new
        @copier = Thread.new do
          written = @clipboard.write(text, signal: cancel)
          if written
            @copied << [written, press, said]
            @wake << true
          end
        rescue StandardError => error
          @reporter&.record("tui.copy", error, handled: "showed the error")
          @copied << [Clipboard::Written.new(failure: "Clipboard unavailable: #{error.message}"), press, said]
          @wake << true
        end
      end

      def notice(text, kind = :note)
        @transcript.said(kind, "#{TUI.clean(text)}\n")
        changed
      end

      # Puts a question of a plugin on the screen and waits for the answer,
      # which no answer refuses.
      def ask(question, call)
        answer = Thread::Queue.new
        @question = Question.new(question, call, answer, Picker.yes_no(""), false)
        forget = @cancel&.on_abort { answer << false }
        begin
          changed
          answer.pop == true ? true : REFUSED
        ensure
          forget&.call
          @question = nil
          changed
        end
      end

      def quit(status = 0) = @quit << status

      # Whether the screen was left with no session chosen for --resume.
      def unpicked? = @unpicked

      def draw(terminal)
        act_on_waiting
        report_copies
        @dirty = @typed = false
        began = now
        @conversation.tick(began)
        count_down
        terminal.draw(synchronized: true) { |frame| render(frame, began) }
        @shown = began
        @drawn = now
        @cost = @drawn - began
      end

      # When the next frame is due: soon after a change and later for an effect,
      # or nil when nothing has changed and nothing moves.
      def due
        return now unless @copied.empty?
        return @drawn + (@typed ? Motion::FRAME_SECONDS : @motion.change_seconds) if @dirty

        [effect_due, banner_due, hint_due, countdown_due, @escape.waits_until, @conversation.due(now)].compact.min
      end

      private

      def effect_due
        @drawn + @motion.frame_seconds(@cost) if @shown < @effects.settles(@activity, @glow, @flashed)
      end

      # The frame that takes the hint of a second press away, once.
      def hint_due
        at = @escape.expires
        at if at && @shown < at
      end

      # The next frame of the banner's light, not before the last one has had
      # its time, or nil.
      def banner_due
        at = @banner&.due(@shown) or return
        gap = @motion.frame_seconds(@cost)
        soonest = @drawn + (gap > Logo::Banner::STEP_SECONDS ? gap : Logo::Banner::STEP_SECONDS)
        at < soonest ? soonest : at
      end

      def now = @clock.call

      def changed(typed: false)
        follow
        @typed ||= typed
        # A key does not wait for the slower pace of what the run shows.
        return if @dirty && !typed

        @dirty = true
        @wake << true
      end

      # Keeps what is running and since when, so that a change of it shows.
      def follow
        phase, phrase, key = doing
        return @activity = nil unless phase && phrase

        kept = @activity
        return if kept && kept.phase == phase && kept.phrase == phrase

        at = now
        since = kept && %i[working waiting].include?(kept.phase) ? kept.since : at
        @activity = Effects::Activity.new(phase: phase, phrase: phrase, key: key, since: since, changed: at,
                                          before: kept&.phrase)
      end

      # The phase, the words and the key that stops it, or nil with nothing to say.
      def doing
        return [:waiting, "Waiting for your answer", nil] if @question
        waiting = waiting_row
        return waiting if waiting

        return [:working, "Running #{@busy.values.uniq.join(", ")}", "esc to interrupt"] unless @busy.empty?
        return [:working, @writing ? "Writing" : "Thinking", "esc to interrupt"] if @running

        phase, word = @outcome
        [phase, word.to_s, nil] if phase
      end

      def drive(screen, input, signals, prompts, notices, first_run)
        Sync do |task|
          tasks = [] #: Array[Async::Task]
          begin
            screen.open
            take_up(screen)
            notices.show_in(self)
            introduce(screen, first_run)
            @task = task
            tasks = [task.async { watched { read(input) } }, task.async { watched { paint(screen) } },
                     task.async { watched { hear(signals) } }, task.async { watched { still_if_asked } }]
            beating = watch_for_hangs(task)
            tasks << beating if beating
            if @picking then attempt { open_sessions }
            elsif !prompts.empty? then start(prompts)
            else attempt { offer_to_go_on }
            end
            changed
            @quit.pop
          ensure
            @watch&.stop
            stop_run(task)
            tasks.each(&:stop)
            stop_copying
            screen.close
          end
        end
      end

      # An error anywhere ends the screen, and is raised once the terminal is
      # restored.
      def watched
        yield
      rescue StandardError => error
        # The first is raised and written where it is caught.
        @reporter&.record("tui.loop", error, handled: "closed the screen") if @failure
        @failure ||= error
        quit(1)
      end

      # What the screen learnt while it opened: the background, and what was
      # typed meanwhile, which goes into the input box.
      def take_up(screen)
        @escape.plain_repeats = !screen.enhanced?
        found = screen.background
        background(found) if found
        typed = screen.take_typed
        @editor.insert_paste(typed) unless typed.empty?
      end

      # The first run says that tools run without asking, and records that only
      # after it was on the screen.
      def introduce(screen, first_run)
        return unless first_run.due?

        notice(CLI::FirstRun::NOTICE)
        draw(screen)
        failed = first_run.record
        notice(failed) if failed
      end

      def read(input)
        screen = @screen or return
        loop do
          # A resize makes nothing readable. Its signal draws the new size at
          # once, and the wait has a limit for what else the terminal holds.
          ready = input.wait_readable(KEY_WAIT_SECONDS)
          taken = 0
          while screen.open? && Ratatui::Events.poll(0)
            handle(Ratatui::Events.read)
            taken += 1
          end
          # A terminal that is gone stays readable.
          sleep(0.01) if ready && taken.zero?
        end
      end

      # Draws what has changed and what moves. With neither there is no timer.
      def paint(screen)
        loop do
          due = self.due
          wait = due - now if due
          next @wake.pop(timeout: wait) if !wait || wait.positive?

          draw(screen)
        end
      end

      # Asks whether the system wants less motion, beside what else starts.
      def still_if_asked
        @motion.ask_system
        changed
      end

      def hear(signals)
        screen = @screen or return
        # A read on the reactor warns about IO::Buffer, even one that does not
        # wait.
        while signals.wait_readable
          Fiber.blocking { signals.read_nonblock(256) }.each_line(chomp: true) do |name|
            case name
            when "TSTP" then unwatched { screen.suspend }
            when "CONT" then screen.reopen
            when "WINCH" then next changed(typed: true)
            else quit(128 + Signal.list.fetch(name))
            end
            changed
          end
        end
      end

      # Lets the keys and frames through while an answer keeps coming.
      def breathe
        return if now - @yielded < YIELD_SECONDS

        sleep(0)
        @yielded = now
      end

      # A key that went down, or one that the terminal says is held.
      def pressed(event)
        name, modifiers = event.values_at(:key, :modifiers)
        action = bound(name, modifiers)
        twice = action if PRESSED_TWICE.include?(action)
        # A held Ctrl+C or Esc is one press.
        return if twice && event[:kind] == :repeat

        @banner&.key(now)
        unless @escape.admit(twice)
          @held = [name, modifiers]
          return
        end

        act_on_waiting(now: true)
        key(name, modifiers)
      end

      # Acts on the press that waits, once its wait is over, or at once for
      # +now+: what waits was pressed before what comes.
      def act_on_waiting(now: false)
        @escape.release(now: now) { key(@held[0], @held[1]) }
      end

      def key(name, modifiers)
        return reply(name, modifiers) if @question

        typed = typed_text(name, modifiers)
        action = bound(name, modifiers)
        @escape.forget unless PRESSED_TWICE.include?(action)
        return window_key(name, modifiers, typed) if @window && !PRESSED_TWICE.include?(action)
        return if suggestion_key?(name, modifiers) || conversed(name, modifiers, typed)
        # A jump waits for a character, whatever that key does otherwise.
        return @editor.type(typed) if typed && @editor.jumping? && !@search
        return if searched(action, typed)

        if action then perform(action, name, modifiers)
        elsif typed then @editor.type(typed)
        end
        suggest_again(action)
      end

      # Whether the key was for the conversation: scrolling, its search,
      # copying. A search of the history keeps every key while it is open.
      def conversed(name, modifiers, typed)
        return false if @search

        request = @conversation.key(@keys.actions(name, modifiers), typed) or return false
        take(request, COPIED)
        true
      end

      # A pointer that changes nothing draws nothing. A selection stays marked,
      # and nothing is added under it unless copying it went wrong.
      def point(event)
        request = @conversation.mouse(event, now) or return
        take(request, nil)
        changed(typed: true)
      end

      def take(request, said)
        copy(request.value.to_s, request.press, said) if request.kind == :copy
      end

      # How the copies that have ended went.
      def report_copies
        until @copied.empty?
          written, press, said = @copied.pop
          sequence = written.sequence
          @screen&.write(sequence) if sequence
          problem = written.failure || written.note
          if problem then notice(problem, written.failure ? :error : :note)
          elsif said && !press then notice(said)
          end
          @conversation.copied(press, now, reason: written.failure && "copy failed") if press
        end
      end

      # A copy still on its way out is ended with its program.
      def stop_copying
        @copying&.abort!
        @copier&.join(1)
      end

      # The text the key puts in, if it puts any in.
      def typed_text(name, modifiers)
        return unless name.is_a?(String) && (modifiers - [:shift]).empty?

        text = TUI.clean(name)
        text unless text.empty?
      end

      # The first action of the key that does something now.
      def bound(name, modifiers)
        # Those of the conversation were offered to it, and mean nothing here.
        found = @keys.actions(name, modifiers) - Conversation::ACTIONS
        found -= EMPTY_ONLY unless @editor.empty?
        found.first
      end

      def paste(text)
        line = Editor.normalize(text).tr("\n", " ")
        window = @window
        return window.picker.type(line) if window

        search = @search
        return search.type(line) if search
        return if @conversation.paste(line)

        @editor.insert_paste(text)
        @completion.update(@editor)
      end

      # y and n answer, and Esc refuses. Enter answers only with a choice the
      # arrows were used on, so that one typed ahead approves nothing.
      def reply(name, modifiers)
        question = @question or return
        @escape.forget
        case [name, modifiers]
        when ["y", NO_MODIFIERS] then question.answer << true
        when ["n", NO_MODIFIERS] then question.answer << false
        else choose_answer(question, @keys.actions(name, modifiers))
        end
      end

      def choose_answer(question, found)
        # An Esc closes the question as it does any window, and the run goes on.
        return question.answer << false if found.intersect?(PRESSED_TWICE)

        if (action = found.find { |one| ANSWER_KEYS.include?(one) })
          question.choices.perform(action)
          question.moved = true
        elsif question.moved && found.include?("tui.select.confirm")
          question.answer << (question.choices.selected&.value == true)
        end
      end

      def perform(action, name, modifiers)
        @editor.cancel_jump unless Editor::ACTIONS.key?(action)
        case action
        when "tui.input.submit" then submit
        when "tui.input.newLine" then new_line(name, modifiers)
        when "app.message.followUp" then follow_up
        when "app.message.dequeue" then dequeue
        when "app.interrupt" then interrupt
        when "app.clear" then clear
        when "app.exit" then quit(0)
        when "app.editor.external" then edit
        when "app.suspend" then unwatched { @screen&.suspend }
        when "app.history.search" then @search = History::Search.new(@history)
        when "app.help.show" then show_hotkeys
        when "app.model.select" then attempt { open_models("") }
        when "app.model.cycleForward" then cycle_model(1)
        when "app.model.cycleBackward" then cycle_model(-1)
        # A key of a list alone, as Tab, does nothing without one.
        else @editor.perform(action) if Editor::ACTIONS.key?(action)
        end
      end

      # Whether the key was for the search that is open. Keys that are not take
      # what was found first, but Enter only takes it, so nothing is sent unseen.
      def searched(action, typed)
        search = @search or return false
        if typed
          search.type(typed)
          return true
        end

        case action
        when "app.history.search" then search.older
        when "tui.editor.deleteCharBackward" then search.erase
        when "app.interrupt", "app.clear" then return false
        when String
          found = search.found
          @editor.replace(found) if found
          @search = nil
          return action == "tui.input.submit"
        end
        true
      end

      def new_line(name, modifiers)
        unless @keys.submits_after_backslash?(name, modifiers) && @editor.after_backslash?
          return @editor.perform("tui.input.newLine")
        end

        @editor.perform("tui.editor.deleteCharBackward")
        submit
      end

      # Does the one thing an Esc does now.
      def interrupt
        going_on = Escape::State.new(menu: menu_open? || @conversation.open?, retrying: @retrying, working: @running,
                                     draft: @editor.text, branches: true)
        case @escape.next_action(going_on)
        when :close_menu then close_menu
        when :open_branches then attempt { open_branches }
        when :cancel_retry, :interrupt
          @agent&.decline
          @cancel&.abort!
        when :clear_draft then Escape.clear_draft(@editor, @history)
        end
      end

      # Ctrl+C clears the input box, and twice in a row quits.
      def clear
        case @escape.clear_action(menu: menu_open? || @conversation.searching?, draft: @editor.text)
        when :quit then quit(0)
        when :close_menu then close_menu
        else Escape.clear_draft(@editor, @history)
        end
      end

      def edit
        screen = @screen or return
        text, failed = unwatched { screen.edit(@editor.text) }
        text ? @editor.replace(text) : notice(failed.to_s, :error)
      end

      def submit
        return unless @agent

        text = @editor.submit
        @completion.close
        @sessions = nil
        return if !text || text.empty?

        send_off(text) unless @commands.dispatch(text, running: @running)
      end

      # Sends the text, or during a run queues it to steer, as in Pi.
      def send_off(text)
        agent = @agent or return
        @history.add(text)
        return start([[LLM::Text.new(text)]]) unless @running

        @steering << text
        agent.steer(LLM::UserMessage.new(content: [LLM::Text.new(text)]))
      end

      # As in Pi, during a run the text waits until the run is over, and
      # otherwise it is sent at once.
      def follow_up
        text = History.trim(@editor.text)
        return if text.empty? || !@agent

        @editor.replace("")
        return if @commands.dispatch(text, running: @running)
        return send_off(text) unless @running

        @history.add(text)
        @follow_ups << text
      end

      # Takes back what waits to be sent, as Pi does.
      def dequeue
        agent = @agent or return
        steering = agent.unqueue.map do |message|
          message.content #: Array[LLM::Text | LLM::Image]
        end
        steering.each { |content| unqueued(words(content)) }
        taken = steering + @follow_ups.shift(@follow_ups.size)
        return notice("No queued messages to restore") if taken.empty?

        give_back(taken)
      end

      def unqueued(text)
        at = @steering.index(text)
        @steering.delete_at(at) if at
      end

      def start(contents, not_before: nil)
        task = @task or return
        @running = true
        @outcome = nil
        cancel = @cancel = Agent::Cancel.new
        @run = task.async { watched { converse(contents, cancel, not_before) } }
      end

      # Sends each of +contents+ in turn, and what was queued meanwhile.
      # An empty content adds no message: the conversation goes on from where it
      # stopped, at +not_before+ when a limit has not lifted yet.
      def converse(contents, cancel, not_before)
        agent = @agent or return
        session = @session or return
        while (content = contents.shift || next_follow_up)
          size = agent.messages.size
          resumed = content.empty?
          Modes::Print.ask(agent, session, (content unless resumed), signal: cancel,
                                                                     not_before: (not_before if resumed)) do |event|
            receive(event)
            breathe
          end
          unsent = agent.unqueue.map do |message|
            message.content #: Array[LLM::Text | LLM::Image]
          end
          verdict = agent.verdict
          if cancel.aborted? || verdict&.stops?
            unsent.unshift(content) if agent.messages.size == size && !resumed
            give_back(unsent + contents + @follow_ups.shift(@follow_ups.size))
            contents.clear
            stopped(cancel, verdict)
          else
            contents.unshift(*unsent)
          end
        end
      ensure
        @running = false
        @limit_until = nil
        @transcript.settle
        @steering.clear
        changed
      end

      def next_follow_up
        text = @follow_ups.shift
        [LLM::Text.new(text)] if text
      end

      def stopped(cancel, verdict)
        if cancel.aborted? then notice("Operation aborted", :error)
        elsif verdict && (verdict.kind == :limit || @agent&.paused&.limit?) then notice(verdict.reason, :error)
        end
      end

      # What was not sent goes back to the input box, before what is there.
      def give_back(contents)
        restored = Escape.restore(contents, @editor.text)
        @editor.replace(restored.text)
        @completion.close
        left_behind(restored.images)
      end

      # The input box cannot hold an image until task 14, so those of what was
      # not sent are said to be left behind.
      def left_behind(count)
        return if count.zero?

        said = count == 1 ? "image was not sent. Attach it again." : "images were not sent. Attach them again."
        notice("#{count} attached #{said}", :error)
      end

      def words(content)
        return content if content.is_a?(String)

        content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join
      end

      # Cancels what is running and waits for it, so that the conversation is
      # kept as it ended.
      def stop_run(task)
        run = @run or return
        return unless task

        @cancel&.abort!
        task.with_timeout(2) { run.wait }
      rescue Async::TimeoutError
        run&.stop
      end

      def started(message)
        @parts = {}
        @writing = false
        return unless message.is_a?(LLM::UserMessage)

        @user = message
        # The first message ends the banner's light.
        @banner&.sent
        text = words(message.content)
        @transcript.said(:user, "#{text}\n")
        unqueued(text)
      end

      def ended(message)
        case message
        when LLM::UserMessage then started(message) unless message.equal?(@user)
        when LLM::AssistantMessage
          said(message)
          # What can be copied is the answer as the model wrote it.
          @transcript.finish_reply do
            message.content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join.strip
          end
          @parts = {}
          @writing = false
          @status.add(message.usage)
          outcome(message)
        end
      end

      # +live+ says that the message is arriving now.
      def said(message, live: false)
        return unless message.is_a?(LLM::AssistantMessage)

        message.content.each_with_index do |block, place|
          case block
          when LLM::Text
            entry = part(place, :assistant)
            added = entry.update(block.text)
            arrived(entry, added) if live
          when LLM::Thinking
            @writing = false unless part(place, :thinking).update(block.thinking).empty?
          end
        end
      end

      def arrived(entry, text)
        count = text.scrub.each_grapheme_cluster.count { |cluster| !cluster.match?(/\A\s/) }
        return if count.zero?

        at = now
        @writing = true
        @glow.clear unless entry.equal?(@glowing)
        @glow.reject! { |came, _| at - came >= Effects::GLOW_SECONDS }
        @glowing = entry
        @glow << [at, count]
      end

      def part(place, kind) = @parts[place] ||= @transcript.said(kind)

      def outcome(message)
        @outcome = OUTCOMES[message.stop_reason]
        case message.stop_reason
        when "error" then notice("Error: #{message.error_message || "the request failed"}", :error)
        when "length" then notice(Agent::Controller::TRUNCATED, :error)
        end
      end

      # +began+ and +ended+ are nil for a call read from a saved conversation.
      def calling(id, name, arguments, began: nil)
        @writing = false
        @busy[id] = name
        @tools[id] = @transcript.tool(name, arguments || {}, began: began)
      end

      def partly(id, result)
        @tools[id]&.show(result) if result
      end

      def called(id, result, failed, ended: nil)
        @busy.delete(id)
        tool = @tools.delete(id)
        return unless tool && result

        tool.finish(result, failed, ended: ended)
        @flashed = ended + Effects::FLASH_SECONDS if ended
      end

      # Puts a conversation gone on with on the screen.
      def replay(history)
        history.each do |message|
          if message.is_a?(LLM::ToolResultMessage)
            result = Tools::Result.new(message.content, is_error: message.is_error)
            called(message.tool_call_id, result, message.is_error)
          else
            ended(message)
            recall(message) if message.is_a?(LLM::AssistantMessage)
          end
        end
        @busy.clear
        # How a run of the saved conversation ended is no news.
        @outcome = nil
      end

      def recall(message)
        message.content.each { |block| calling(block.id, block.name, block.arguments) if block.is_a?(LLM::ToolCall) }
        notice("Operation aborted", :error) if message.stop_reason == "aborted"
      end

      def render(frame, at)
        area = frame.area
        width = area.width
        height = area.height
        # A terminal may report no size at all, as one does while it closes.
        return if width.zero? || height.zero?

        foot_rows = foot(width, at).last(height)
        under = height - foot_rows.size
        foot_rows.each_with_index { |row, y| frame.render_widget(row, Ratatui::Rect.new(0, under + y, width, 1)) }
        bottom = box(frame, width, under)
        banner = @banner
        banner.height = height if banner
        waiting = @steering.map { |text| " Steering: #{text}" } + @follow_ups.map { |text| " Follow-up: #{text}" }
        queued = waiting.map { |text| Cells.line([[Cells.fit(text.tr("\n", " "), width), :dim]]) }
        # While a question waits the calls above it stand still.
        said = @conversation.rows(width, Cells.at_least(bottom - queued.size, 0), at: (at unless @question))
        rows = said.map { |runs| Cells.line(runs) } + queued
        shown = rows.last(bottom)
        shown.each_with_index { |row, y| frame.render_widget(row, Ratatui::Rect.new(0, y, width, 1)) }
        freshen(frame, width, shown.size - queued.size, at)
      end

      # The rows under the input box: the status, and what a second press does
      # where there is that to tell. The latter takes the place of the folder,
      # the model and the tokens, never of what the run says of itself.
      def foot(width, at)
        lead = lead(width, at)
        forms = @escape.hint(@keys, at) or return [@status.line(width, lead)]

        room = Cells.at_least(width - 2, 0)
        text = forms.find { |form| Cells.sum(form.grapheme_clusters) <= room } || Cells.fit(forms.last.to_s, room)
        hint = Ratatui::Span.styled(" #{text} ", HINT_STYLE)
        return [Ratatui::Line.new([hint])] if lead.empty?

        beside = [Ratatui::Span.raw(" "), *lead, Ratatui::Span.raw("  "), hint]
        return [Ratatui::Line.new(beside)] if beside.sum(&:width) <= width

        [@status.line(width, lead), Ratatui::Line.new([hint])]
      end

      # The spans of the status row that say what is running or how it ended.
      def lead(width, at)
        activity = @activity
        return Array.new unless activity

        @effects.frame(activity, at: at, icon: width >= ICON_COLUMNS)
      end

      # Keeps the newest characters of the answer that is arriving bright for a
      # moment. Its rows end at row +ending+.
      def freshen(frame, width, ending, at)
        entry = @glowing
        return unless entry && ending.positive? && entry.equal?(@transcript.newest)

        glow = @effects.glow(@glow, at: at)
        return if glow.empty?

        first = ending - entry.last(width, ending).size
        @effects.light(frame, glow, rows: first..(ending - 1), width: width)
      end

      # Draws the input box with its suggestions, the list window, or the
      # question that waits, above row +under+ and returns its first row.
      def box(frame, width, under)
        ruled = under >= 3
        room = Cells.at_least(under - (ruled ? 2 : 0), 0)
        lines, cursor = content(width, under, room)
        lines = lines.last(room)
        below = suggestion_rows(width, room - lines.size)
        top = under - below.size - lines.size - (ruled ? 2 : 0)
        first = top + (ruled ? 1 : 0)
        if ruled
          rule = Cells.line([["─" * width, :dim]])
          [top, first + lines.size].each { |y| frame.render_widget(rule, Ratatui::Rect.new(0, y, width, 1)) }
        end
        lines.each_with_index { |line, row| frame.render_widget(line, Ratatui::Rect.new(0, first + row, width, 1)) }
        below.each_with_index do |line, row|
          frame.render_widget(line, Ratatui::Rect.new(0, under - below.size + row, width, 1))
        end
        frame.set_cursor_position(cursor[0], first + cursor[1]) if cursor && !lines.empty?
        Cells.at_least(top, 0)
      end

      # What stands between the rules, and where the cursor is in it.
      def content(width, under, room)
        return [question_rows(width, room), nil] if @question

        window = @window
        return input_rows(width, under) unless window

        window.picker.resize(width, room)
        [window.picker.rows.map { |row| Cells.line(row) }, window.picker.cursor]
      end

      # The suggestions under the input box, in at most +room+ rows.
      def suggestion_rows(width, room)
        picker = @completion.picker
        return Array.new unless picker && room.positive? && !@question && !@window

        @completion.resize(width, room)
        picker.rows.map { |row| Cells.line(row) }
      end

      # The rows of the input box around the cursor, and where it is in them.
      def input_rows(width, under)
        most = (under / 3).clamp(1, 8)
        search = @search
        return search_rows(search, width, most) if search

        @editor.resize(width, under + 1)
        rows, cursor = @editor.window(most)
        [rows.map { |text| Cells.line([[text, :text]]) }, cursor]
      end

      # What is searched for, with the cursor after it, and what was found.
      def search_rows(search, width, most)
        label = Cells.fit("search: #{search.query}", Cells.at_least(width - 1, 1))
        found = Editor.normalize(search.found.to_s).split("\n").first(most - 1)
        rows = found.map { |text| Cells.line([[Cells.fit(text, width), :text]]) }
        [[Cells.line([[label, :note]]), *rows], [Cells.sum(label.grapheme_clusters), 0]]
      end

      def question_rows(width, room)
        question = @question or return []
        hint = Cells.line([[Cells.fit("y = yes, n or esc = no", width), :note]])
        # The answers are left out where the question itself has no room.
        question.choices.resize(width, 2)
        answers = room >= 5 ? question.choices.rows.map { |row| Cells.line(row) } : Array.new
        room -= answers.size
        each = Cells.at_least((room - 1) / 2, 1)
        arguments = "#{question.call.name} #{JSON.generate(question.call.arguments)}"
        shortened("? #{question.text}", width, each.clamp(1, 4), :tool) +
          shortened("  #{arguments}", width, (room - 1 - each).clamp(1, 4), :output) + answers + [hint]
      end

      # +text+ on at most +most+ rows, saying how much is left out.
      def shortened(text, width, most, style)
        clean = TUI.clean(text).tr("\n", " ")
        # Enough to fill the rows, however long the text is.
        rows = Cells.wrap([[clean[0, width * (most + 1)].to_s, style]], width)
        return rows.map { |row| Cells.line(row) } if rows.size <= most && clean.length <= width * (most + 1)

        kept = rows.first(most - 1)
        left = clean.length - kept.sum { |row| row.sum { |part, _| part.length } }
        kept.map { |row| Cells.line(row) } + [Cells.line([[Cells.fit("… #{left} characters not shown", width), :note]])]
      end
    end
  end
end
