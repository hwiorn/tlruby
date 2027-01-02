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
require "securerandom"
require_relative "../session/entry"
require_relative "../session/input_lock"
require_relative "../shell_line"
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
require_relative "error_watch"
require_relative "leaving"
require_relative "limits"
require_relative "mcp_screen"
require_relative "menus"
require_relative "motion"
require_relative "paced"
require_relative "plugged"
require_relative "subagent_tray"
require_relative "popup"
require_relative "scrollbar"
require_relative "screen"
require_relative "session_actions"
require_relative "skills_screen"
require_relative "status_line"
require_relative "status_values"
require_relative "summaries"
require_relative "theme_menu"
require_relative "todo_command"
require_relative "todos"
require_relative "../on_demand"
require_relative "waiting"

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

      # Console asks $stderr whether it is a terminal when an Async task warns.
      def tty? = false

      # @dynamic isatty
      alias isatty tty?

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
      # A narrower screen has no room for the ruby beside the words.
      ICON_COLUMNS = 30
      # How often the keys are looked at when nothing comes: rarely, since each
      # look wakes an idle program.
      KEY_WAIT_SECONDS = 0.5
      # How long an answer that keeps coming may hold the event loop.
      YIELD_SECONDS = 0.004
      REFUSED = "Not run: the user did not approve it."
      # The keys that quit and show the keys act on an empty input box only.
      EMPTY_ONLY = %w[app.exit app.help.show].freeze
      # The keys whose second press does something the first did not.
      PRESSED_TWICE = %w[app.interrupt app.clear].freeze
      COPIED = "Copied to clipboard"
      HELD = "Attaching… press esc to cancel"
      # What the status row says of a run that ended as its last answer did.
      OUTCOMES = { "stop" => %i[done Done], "error" => %i[failed Failed],
                   "length" => %i[failed Failed], "aborted" => %i[failed Interrupted] }.freeze #: Hash[String, [Symbol, Symbol]]
      # What an App that is told nothing of its terminal knows of it.
      NO_ENVIRONMENT = { "TERM" => "dumb" }.freeze

      def initialize(cwd:, model:, thinking:, home: nil, keys: Keybindings.new, motion: Motion.new(NO_ENVIRONMENT),
                     clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, mouse: true,
                     clipboard: Clipboard.new, profile: nil, join_pasted_lines: true, reporter: nil,
                     progress: TerminalProgress.new(NO_ENVIRONMENT), registry: nil, theme: Theme::Choice.new,
                     banner: true, auto_fold_tools: true)
        # What plugins put on the screen, see plugged.rb.
        @registry = registry
        @reporter = reporter
        # What the terminal is told of the work.
        @progress = progress
        @watch = nil #: HangWatch?
        # The name of a profile that is not the default, for /status.
        @profile = profile
        @cwd = cwd
        @join = join_pasted_lines
        # Made at the first shell line; what it runs and what waits to be told.
        @shell = nil #: ShellLine::Runner?
        @shell_run = nil #: Async::Task?
        @shell_cancel = nil #: Agent::Cancel?
        # Its block, which the end of a run leaves open.
        @shell_tool = nil #: Transcript::Tool?
        @pending_shell = ShellLine::Pending.new { |execution| remember_shell(execution) } #: ShellLine::Pending
        @motion = motion
        @clock = clock
        # Before anything is drawn: the theme gives every colour.
        @appearance = Appearance.new(motion, theme)
        # A late answer of the terminal about its background.
        @answers = OscAnswer.new(clock)
        @replaying = false
        # Whether a saved conversation is being put on the screen.
        @reopening = false
        @effects = Effects.new(motion)
        # Whether the pointer is asked for, for the views of other sessions.
        @pointer = mouse
        @conversation = Conversation.new(@effects, mouse: mouse, keys: keys, auto_fold_tools: auto_fold_tools, cwd: cwd)
        @transcript = @conversation.transcript
        @transcript.expand_hint = keys.expand_hint
        # The block that appears at an even pace, and its pace.
        @paced = nil #: [Transcript::Said, Pacing]?
        @transcript.before_next { flush }
        @clipboard = clipboard
        # What the clipboard answered and is not said yet, and the copy that runs.
        @copied = Thread::Queue.new
        @copying = nil #: Agent::Cancel?
        @copier = nil #: Thread?
        @status = StatusLine.new(cwd: cwd, model: model, thinking: thinking, home: home, profile: profile)
        @home = home.to_s
        @keys = keys
        @history = History.new(long_only)
        @editor = Editor.new(history: @history)
        # The entries of the answer being received, by the place of the block.
        @parts = {} #: Hash[Integer, Transcript::Said]
        @tools = {} #: Hash[String, Transcript::Tool]
        @tool_depth = {} #: Hash[String, Integer]
        @busy = {} #: Hash[String, String]
        @busy_details = {} #: Hash[String, String]
        @waiting = Waiting.new
        @human_prompts = {} #: Hash[Integer, String]
        @queue_op_refs = {} #: Hash[Integer, [String, Integer]]
        # Whether the loop takes a message now, which is while it runs or a
        # summary is made, and whether this run stopped, so that what waits goes
        # back to the input box.
        @taking = @halted = @leaving = false
        # A record of the last run could not be written: the next one is made
        # with a loop built anew from the session.
        @mend = false
        # What --profile a command that opens a session needs, or nil.
        @profile_option = ("--profile #{profile}" if profile) #: String?
        # What cancels the reading of something to paste, and what is said of it.
        @reading = nil #: Agent::Cancel?
        @reading_says = nil #: String?
        @user = nil #: LLM::UserMessage?
        @echoed_user = nil #: String?
        @question = nil #: (Popup::Approval | Popup::ModelQuestion)?
        @consents = [] #: Array[^() -> void]
        @window = nil #: Window?
        # The windows over the conversation, the one on top last; see popup.rb.
        @popups = [] #: Array[Popup]
        @mcp_reconnects = {} #: Hash[String, Session::Store?]
        # The first row of the input box, or of what stands in its place.
        @box_top = nil #: Integer?
        @box_bottom = nil #: Integer?
        @subagent_top = nil #: Integer?
        @subagent_bottom = nil #: Integer?
        @subagents = SubagentTray.new(children: -> { @live&.children })
        @live = nil #: CLI::Live?
        @unpicked = false
        @sessions = nil #: Array[Session::List::Info]?
        @commands = Commands.new(failed: ->(error) { logged_at("tui.command", error) }) do |text, kind|
          notice(text, kind)
        end
        @plugin_commands = {} #: Hash[String, CommandNames::Entry]
        @command_revision = 0
        @completion = Completion.new(@commands, cwd: cwd)
        BuiltinCommands.register(@commands, self)
        TodoCommand.register(@commands, self)
        @todo_folded = false
        @todo_expanded = false
        @todo_board = nil #: Todo::Board?
        # What /compact asked for, and whether a summary is being made.
        @summary_asked = nil #: Array[String?]?
        @summarizing = false
        @compacting_since = nil #: Float?
        @ruby_extracted_at = nil #: Float?
        @ruby_extracted_label = nil #: String?
        @compaction_failed = false
        @editor_scrollbar_col = nil #: Integer?
        @dragging_editor_scrollbar = false
        # The "/" names of skills and templates, see skills_screen.rb.
        @offered = [] #: Array[^() -> void]
        @shadowed = [] #: Array[CommandNames::Clash]
        @first_run = nil #: CLI::FirstRun?
        @unrecorded = [] #: Array[CLI::FirstRun]
        @running = @retrying = @dirty = @typed = @writing = false
        @retried = nil #: Agent::Event?
        @retry_due = 0.0
        @limit_until = nil #: Time?
        @drawn = @yielded = @shown = @cost = @flashed = 0.0
        @row_rects_width = -1 #: Integer
        @row_rects = [] #: Array[Ratatui::Rect?]
        @drawn_theme = nil #: Theme::Set?
        @dim_rule_width = -1 #: Integer
        @dim_rule_line = nil #: Ratatui::Line?
        @last_said_ref = nil #: Object?
        @last_shown_bottom = nil #: Integer?
        @last_shown_lines = nil #: Array[Ratatui::Line]?
        @built_lines = no_lines
        @last_paragraph_lines = nil #: Array[Ratatui::Line]?
        @last_paragraph_width = -1 #: Integer
        @last_paragraph = nil #: Ratatui::Widgets::Paragraph?
        @last_paragraph_rect = nil #: Ratatui::Rect?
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
        @auto_session_name = nil #: String?
        @auto_session_id = nil #: String?
        @clear_next_frame = false
        @cancel = nil #: Agent::Cancel?
        @run = nil #: Async::Task?
        @failure = nil #: StandardError?
        # What was not sent when the screen closed for an error.
        @unsent = [] #: Array[String | Array[LLM::Text | LLM::Image]]
        # Whether a new conversation gets a banner, and what the banner names.
        @bannered = banner
        @banner = nil #: Logo::Banner?
        @model = TUI.clean(model)
        @folder = TUI.clean(home && !home.empty? && "#{cwd}/".start_with?("#{home}/") ? "~#{cwd.delete_prefix(home)}" : cwd)
        @transcript.said(:dim, "tlruby #{VERSION} · #{keys.hint}")
        [*keys.problems, keys.clash].compact.each { |problem| notice(problem) }
        plug_in
      end

      # Opens a new conversation: the banner stands first, unless the run has
      # none, and the keys follow without naming the program again.
      def greet
        if @bannered
          banner = @banner = Logo::Banner.new(motion: @motion, version: VERSION, model: @model, folder: @folder, at: now)
          banner.plugins = @effects.plugins
        end
        @transcript.open_with(@banner, @keys.hint)
        changed
      end

      # Runs the screen until the user leaves it or a signal ends it, and
      # returns the exit status. +history+ is the conversation gone on with,
      # +prompts+ what to send at once.
      def run(screen, input, agent:, session:, history:, prompts:, notices:, first_run:, context: nil, live: nil,
              pick_session: false)
        @screen = screen
        screen.inline&.transcript = @transcript
        @agent = agent
        @session = session
        @auto_session_id = session.id
        @auto_session_name = session.name
        @live = live
        # What a part that only takes something to warn is given.
        @warnings = notices
        watch_todo
        # The prompts wait for the session that is still to be chosen.
        @waiting.hold(pick_session ? prompts : nil)
        replay(session.branch)
        greet if history.empty?
        # The instruction files that went into the system prompt.
        notice(context, :dim) if context
        @first_run = first_run
        offer_resources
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
        if failure
          tell_unsent(notices)
          raise failure
        end

        status
      end

      # Takes one event of the loop.
      def receive(event)
        case event.type
        when "turn_start" then @turns += 1
        when "message_start" then started(event.message)
        when "message_update" then said(event.message, live: true)
        # A message of the user's is shown as it starts; a hook may have put
        # another in its place since. At its end its record is made.
        when "message_end"
          said = event.message
          said.is_a?(LLM::UserMessage) ? recorded(said) : ended(said)
          auto_name_session if said.is_a?(LLM::AssistantMessage)
        when "tool_execution_start"
          calling(event.tool_call_id.to_s, event.tool_name.to_s, event.args, began: now)
        when "tool_execution_update" then partly(event.tool_call_id.to_s, event.partial_result)
        when "tool_execution_end"
          called(event.tool_call_id.to_s, event.result, event.is_error == true, ended: now)
        when "auto_retry_start"
          waiting_for(event)
          notice(Modes::Print.retry_line(event))
        when "auto_retry_end", "limit_wait_start", "limit_wait_end" then waiting_for(event)
        when "compaction_start", "compaction_end" then summarizing(event)
        when "summarization_retry_scheduled" then notice(Modes::Print.retry_line(event))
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
          paste(event[:text])
        when :terminal_report
          @screen&.terminal_report(event.fetch(:kind), event.fetch(:body))
          @escape.plain_repeats = false if @screen&.enhanced?
          return
        when :background then return answered(event[:ground])
        when :background_color
          ground = BackgroundQuery.shade(format("11;rgb:%02x/%02x/%02x", event[:r].to_i, event[:g].to_i, event[:b].to_i))
          return answered(ground) if ground
          return
        when :mouse then return point(event)
        when :color_scheme_changed then return scheme_told(event[:scheme])
        end
        changed(typed: true)
      end

      # Puts +text+ on the clipboard in a thread of its own, so that a program
      # that is slow or hangs holds up no key and no frame. Only the newest copy
      # matters, so one that still runs is ended. How it went is said on the
      # button of +press+; without one, +said+ tells of success.
      def copy(text, press = nil, said = COPIED)
        payload = Markdown.to_markdown(text)
        @copying&.abort!
        cancel = @copying = Agent::Cancel.new
        @copier = Thread.new do
          written = @clipboard.write(payload, signal: cancel)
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
        held = @held_notices
        return held << [text, kind] if held

        @transcript.said(kind, "#{TUI.clean(text)}\n")
        changed
      end

      def send_prompt(text) = send_prompts([[text]])
      def running? = @running

      def quit(status = 0) = @quit << status

      # Whether the screen was left with no session chosen for --resume.
      def unpicked? = @unpicked

      def draw(terminal)
        refresh_commands
        act_on_waiting
        report_copies
        tell_status_values
        @dirty = @typed = false
        began = now
        @conversation.tick(began)
        popup&.tick(began)
        count_down
        session_view&.tick(began)
        reveal_paced(began)
        if @clear_next_frame
          @clear_next_frame = false
          @screen&.clear
        end
        terminal.draw(synchronized: true) do |frame|
          holding_notices { render(frame, began) }
          draw_popups(frame)
          if @screen&.recovering? && frame.area.height.positive? && frame.area.width.positive?
            hint = Ratatui::Line.new([Ratatui::Span.styled(" Ctrl+G to resume typing ", STYLES.fetch(:hint))])
            frame.render_widget(hint, Ratatui::Rect.new(0, frame.area.height - 1, frame.area.width, 1))
          end
        end
        changed if @screen&.inline&.more?
        record_clashes
        tell_terminal(began)
        @shown = began
        @drawn = now
        raw_cost = @drawn - began
        @cost = @cost.zero? ? raw_cost : (@cost * 0.7) + (raw_cost * 0.3)
      end

      # When the next frame is due: soon after a change and later for an effect,
      # or nil when nothing has changed and nothing moves.
      def due
        return now unless @copied.empty?
        return @drawn + (@typed ? Motion::FRAME_SECONDS : @motion.change_seconds) if @dirty

        [effect_due, paced_due, banner_due, hint_due, countdown_due, progress_due, compaction_due, plugged_due, @escape.waits_until,
         @conversation.due(now), @subagents.due(now), session_view&.due(now),
         popup&.due(now)].compact.min
      end

      private

      def effect_due
        settles = @effects.settles(@activity, @glow, @flashed)
        return @drawn + @motion.frame_seconds(@cost) if settles == Float::INFINITY || @shown < settles
        return @shown + 1.0 if @activity&.phase == :working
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
                                          before: kept&.phrase, late: !kept.nil? && kept.key != key)
      end

      # The phase, the words and the key that stops it, or nil with nothing to say.
      def doing
        return [:waiting, "Awaiting approval", nil] if @question
        return [:working, @reading_says.to_s, "esc to cancel"] if @reading
        return [:working, "Running shell", "esc to stop"] if shell_running? && !@running
        waiting = waiting_row
        return waiting if waiting

        if @summarizing
          return [:working, compacting_phrase(now - (@compacting_since || now)), "esc to cancel"]
        end
        return [:working, busy_phrase, "esc to interrupt"] unless @busy.empty?
        return [:working, @writing ? "Composing" : "Thinking", "esc to interrupt"] if @running

        extracted_at = @ruby_extracted_at
        if extracted_at && (now - extracted_at) < EXTRACT_SECONDS
          return [:done, ruby_extracted_phrase(now - extracted_at), nil]
        end

        phase, word = @outcome
        [phase, word.to_s, nil] if phase
      end

      def drive(screen, input, signals, prompts, notices, first_run)
        Sync do |task|
          tasks = [] #: Array[Async::Task]
          status = 1
          begin
            screen.farewell = -> { @progress.leave }
            screen.use_remote_input
            screen.open
            take_up(screen)
            notices.show_in(self)
            introduce(screen, first_run)
            @task = task
            tasks = [task.async { watched { read(input) } }, task.async { watched { paint(screen) } },
                     task.async { watched { hear(signals) } }, task.async { watched { still_if_asked } }]
            manager = @live&.mcp
            if manager
              manager.drain_warnings.each { |line| notice(line, :error) }
              tasks << task.async { watched { watch_mcp(manager) } } unless manager.statuses.empty?
            end
            beating = watch_for_hangs(task)
            tasks << beating if beating
            ask_executables { go_on(prompts) unless ask_trust(prompts) }
            owner = @live&.tasks
            tasks << task.async { watched { await_tasks(owner) } } if owner
            changed
            status = @quit.pop
          ensure
            @watch&.stop
            @reading&.abort!
            stop_run(task)
            @live&.children&.cancel_all(reason: "quit")
            @live&.tasks&.close
            finish_shell(task)
            @shell&.close
            tasks.each(&:stop)
            stop_copying
            begin
              screen.graphics.clear if screen.inline
              screen.inline&.finish if status == 0 && !@failure
            ensure
              screen.close
            end
          end
        end
      end

      # An error anywhere ends the screen, and is raised once the terminal is
      # restored.
      def await_tasks(owner)
        loop do
          owner.wait
          while owner.wake?
            if @running || @window || popup || @shell_cancel || @reading
              sleep(0.05)
            elsif owner.timers&.capped?
              owner.block_wakes
              notice("20 unattended wakes reached. Send a message to continue.", :error)
            else
              start([[]])
              sleep(0)
            end
          end
        end
      end

      def watched
        yield
      rescue StandardError => error
        # The first is raised and written where it is caught.
        @reporter&.record("tui.loop", error, handled: "closed the screen") if @failure
        @failure ||= error
        keep_unsent
        quit(1)
      end

      # What the screen learnt while it opened: the background, and what was
      # typed meanwhile, which goes into the input box.
      def take_up(screen)
        @escape.plain_repeats = !screen.enhanced?
        take_theme(screen)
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
          if screen.remote?
            queued = false
            recovering = screen.recovering?
            screen.remote_events do |event|
              @escape.queued = queued
              handle(event)
              queued = true
            end
            changed if recovering != screen.recovering?
            breathe
            next
          end

          # A resize makes nothing readable. Its signal draws the new size at
          # once, and the wait has a limit for what else the terminal holds.
          ready = input.wait_readable(KEY_WAIT_SECONDS)
          taken = 0
          while screen.open? && Ratatui::Events.poll(0)
            @escape.queued = taken.positive?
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
            when "TSTP" then suspend_screen
            when "CONT"
              screen.reopen
              take_up(screen)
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
        return if answer_key?(name, modifiers)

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
        attempt(passing: Inline::Failure) { key(name, modifiers) }
      end

      # Acts on the press that waits, once its wait is over, or at once for
      # +now+: what waits was pressed before what comes.
      def act_on_waiting(now: false)
        @escape.release(now: now) { attempt(passing: Inline::Failure) { key(@held[0], @held[1]) } }
      end

      def key(name, modifiers)
        refresh_commands
        return popup_key(name, modifiers) if popup

        typed = typed_text(name, modifiers)
        action = bound(name, modifiers)
        @escape.forget unless PRESSED_TWICE.include?(action)
        # With no window the question would load the editor of the list.
        window = @window
        listed = window && window.picker.is_a?(TodoEditor)
        return todo_key(name, modifiers, typed) if listed && !PRESSED_TWICE.include?(action)
        return window_key(name, modifiers, typed) if @window && !PRESSED_TWICE.include?(action)
        return subagent_tray_key(name, modifiers, typed) if @subagents.focused? && !PRESSED_TWICE.include?(action)
        return if suggestion_key?(name, modifiers) || conversed(name, modifiers, typed)
        return if key_taken?(name, modifiers)
        if name == "c" && (modifiers.include?(:super) || (modifiers.include?(:ctrl) && modifiers.include?(:shift)))
          if (selected = @conversation.selection_text)
            copy(selected, nil, COPIED)
            @conversation.dismiss
            return
          end
        end
        if name == "b" && modifiers == [:ctrl]
          id = @busy.keys.reverse_each.find { |key| @busy[key] == "bash" }
          return if id && @live&.tasks&.promote(id)
        end
        if name == :enter && modifiers.include?(:ctrl) && @waiting.queued?
          send_queued_now
          return
        end
        # A jump waits for a character, whatever that key does otherwise.
        return @editor.type(typed) if typed && @editor.jumping?

        if action then perform(action, name, modifiers)
        elsif typed then @editor.type(typed)
        end
        suggest_again(action)
      end

      # Whether the key was for the conversation: scrolling, its search,
      # copying.
      def conversed(name, modifiers, typed)
        actions = @keys.actions(name, modifiers, key_place)
        if @subagents.viewing? && !typed
          if actions.include?("tui.altScreen.pageUp")
            @subagents.scroll_session(10)
            return true
          elsif actions.include?("tui.altScreen.pageDown")
            @subagents.scroll_session(-10)
            return true
          elsif actions.include?("tui.altScreen.bottom")
            @subagents.scroll_session_bottom
            return true
          end
        end
        screen = @screen
        if screen && screen.primary? && !typed && actions.intersect?(Conversation::SCROLLING.keys + ["tui.altScreen.search"])
          screen.viewer = true
          draw(screen)
        end
        request = @conversation.key(actions, typed) or return false
        take(request, COPIED)
        true
      end

      # A pointer that changes nothing draws nothing. A selection stays marked,
      # and nothing is added under it unless copying it went wrong.
      def point(event)
        if (window = popup) && event[:type] == :mouse
          row = event[:row]
          action = event[:action]
          if row && !window.covers?(row) &&
             (%i[scroll_up scroll_down].include?(action) ||
              (window.is_a?(Popup::Question) && %i[down drag up].include?(action)))
            request = (session_view || @conversation).mouse(event, now)
            if request
              take(request, COPIED)
              changed(typed: true)
            end
            return
          end

          res = window.mouse(event, now)
          if res == :close
            @popups.pop
            attempt { window.closed }
            popup&.shown_anew
            changed(typed: true)
          elsif res
            take(res, nil)
            changed(typed: true)
          elsif %i[scroll_up scroll_down].include?(action)
            request = (session_view || @conversation).mouse(event.merge(row: 0), now)
            if request
              take(request, nil)
              changed(typed: true)
            end
          end
          return
        end

        if !session_view && event[:type] == :mouse
          row = event[:row]
          action = event[:action]
          if @window && row && @box_top && @box_bottom && row >= @box_top && row < @box_bottom
            handle_window_mouse(row, action, event[:button])
            return
          end
          if !@window && row && @subagent_top && @subagent_bottom && row >= @subagent_top && row < @subagent_bottom
            handle_subagent_mouse(row, action, event[:button])
            return
          end
          if !@window && row && @todo_top && @todo_bottom && row >= @todo_top && row < @todo_bottom
            handle_todo_mouse(row, action, event[:button])
            return
          end
          if !@window && @completion.picker && row && (below_top = @below_top) && (below_rows = @below_rows) && below_rows.positive? &&
             row >= below_top && row < below_top + below_rows
            handle_completion_mouse(row, action, event[:button])
            return
          end
          if !@window && @dragging_editor_scrollbar && %i[drag up].include?(action)
            if action == :up
              @dragging_editor_scrollbar = false
            elsif (ct = @content_top) && (metrics = @editor.scroll_metrics)
              target = Scrollbar.offset_for_row(row: row.to_i - ct, total: metrics[0], visible: metrics[1])
              @editor.scroll_to(target)
            end
            changed(typed: true)
            return
          end
          if !@window && @editor.dragging? && %i[drag up].include?(action)
            vrow = @content_top ? row.to_i - @content_top : 0
            if action == :drag
              @editor.scroll_view(-1) if (ct = @content_top) && row && row < ct
              @editor.scroll_view(1) if (ct = @content_top) && (cr = @content_rows) && row && row >= ct + cr
              changed(typed: true) if @editor.drag_move(event[:column].to_i, vrow)
            else
              selected = @editor.drag_end
              copy(selected, nil, "Copied prompt selection") if selected && !selected.empty?
              changed(typed: true)
            end
            return
          end
          if !@window && row && @box_top && @box_bottom && row >= @box_top && row < @box_bottom
            if action == :scroll_up || action == :scroll_down
              step = event[:modifiers]&.include?(:alt) ? 5 : 2
              delta = action == :scroll_up ? -step : step
              changed(typed: true) if @editor.scroll_view(delta)
            elsif action == :down && event[:button] == :left
              @subagents.blur! if @subagents.focused?
              ct = @content_top
              cr = @content_rows
              if ct && cr && (sc = @editor_scrollbar_col) && event[:column].to_i == sc &&
                 row >= ct && row < ct + cr && (metrics = @editor.scroll_metrics)
                @dragging_editor_scrollbar = true
                target = Scrollbar.offset_for_row(row: row - ct, total: metrics[0], visible: metrics[1])
                @editor.scroll_to(target)
                changed(typed: true)
                return
              end
              vrow = ct ? row - ct : 0
              changed(typed: true) if @editor.drag_start(event[:column].to_i, vrow)
            end
            return
          elsif !@window && row && @box_top && row < @box_top && @subagents.viewing? &&
                (action == :scroll_up || action == :scroll_down)
            step = event[:modifiers]&.include?(:alt) ? 10 : 3
            @subagents.scroll_session(action == :scroll_up ? step : -step)
            changed(typed: true)
            return
          elsif row && @box_bottom && row >= @box_bottom && (action == :scroll_up || action == :scroll_down)
            return
          end
        end
        request = (session_view || @conversation).mouse(event, now) or return
        take(request, nil)
        changed(typed: true)
      end

      def handle_window_mouse(row, action, button)
        window = @window or return
        picker = window.picker
        if action == :scroll_up && picker.is_a?(Picker)
          picker.perform("tui.select.up")
          window.moved&.call(picker.selected&.value)
          changed(typed: true)
        elsif action == :scroll_down && picker.is_a?(Picker)
          picker.perform("tui.select.down")
          window.moved&.call(picker.selected&.value)
          changed(typed: true)
        elsif action == :down && button == :left && (ct = @content_top) && picker.is_a?(Picker)
          if picker.click_row(row - ct) == :chosen
            chosen(window)
            changed(typed: true)
          end
        end
      end

      def handle_completion_mouse(row, action, button)
        picker = @completion.picker or return
        if action == :scroll_up
          @completion.perform("tui.select.up", @editor)
          changed(typed: true)
        elsif action == :scroll_down
          @completion.perform("tui.select.down", @editor)
          changed(typed: true)
        elsif action == :down && button == :left && (bt = @below_top) && picker.click_row(row - bt) == :chosen
          @completion.perform("tui.select.confirm", @editor)
          changed(typed: true)
        end
      end

      def handle_subagent_mouse(row, action, button)
        if action == :down && button == :left
          if @subagents.focused? || @subagents.viewing?
            top = @subagent_top or return
            offset = row - top - 1
            if offset >= 0 && (entry = @subagents.select_visible_row(offset))
              open_subagent_log(entry)
            end
          else
            @subagents.focus!
          end
          changed(typed: true)
        elsif @subagents.focused? && (action == :scroll_up || action == :scroll_down)
          @subagents.move(action == :scroll_up ? -1 : 1)
          changed(typed: true)
        end
      end

      def subagent_tray_key(name, modifiers, typed)
        action = bound(name, modifiers)
        if action == "tui.editor.cursorUp" || name == :up || typed == "k"
          @subagents.move(-1)
        elsif action == "tui.editor.cursorDown" || name == :down || typed == "j"
          @subagents.move(1)
        elsif action == "tui.input.submit" || name == :enter || typed == " "
          entry = @subagents.selected_entry
          open_subagent_log(entry) if entry
        elsif typed == "x"
          entry = @subagents.selected_entry
          if entry && entry.id != SubagentTray::MAIN_ID
            if entry.state == :running || entry.state == :queued
              @subagents.stop(entry.id)
            else
              @subagents.dismiss(entry.id)
              sync_subagent_status(now)
            end
          end
        elsif typed == "d" || name == :delete || name == :backspace
          entry = @subagents.selected_entry
          if entry && entry.id != SubagentTray::MAIN_ID
            @subagents.dismiss(entry.id)
            sync_subagent_status(now)
          end
        elsif typed == "c"
          @subagents.dismiss_completed
          sync_subagent_status(now)
        elsif action == "tui.select.cancel" || name == :esc
          if @subagents.viewing?
            @subagents.leave_session!
            @status.clear_override
          else
            @subagents.blur!
          end
        else
          @subagents.blur!
        end
      end

      def open_subagent_log(entry)
        return unless entry

        @subagents.open_session(entry.id)
        sync_subagent_status(now)
      end

      def sync_subagent_status(at)
        entry = @subagents.viewing_entry(at: at)
        unless entry
          @status.clear_override
          return
        end

        ctx_win = @live&.spec&.context_window
        @status.override(
          model: entry.model,
          thinking: entry.thinking,
          context: @subagents.status_context(entry, context_window: ctx_win),
          session: "sub:#{entry.id.to_s.slice(0, 8)}"
        )
      end

      def take(request, said)
        case request.kind
        when :copy then copy(request.value.to_s, request.press, said)
        when :open_link then open_link(request.value.to_s)
        end
      end

      def open_link(target)
        return if target.empty?

        if BugCommand.open_browser(target)
          notice("Opened #{target}")
        else
          copy(target, nil, "Copied link: #{target}")
        end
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
          (session_view || @conversation).copied(press, now, reason: written.failure && "copy failed") if press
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

        text = TUI.safe(name)
        text unless text.empty?
      end

      # The first action of the key that does something now.
      def bound(name, modifiers, place = key_place)
        # Those of the conversation were offered to it, and mean nothing here.
        found = @keys.actions(name, modifiers, place) - Conversation::ACTIONS
        found -= EMPTY_ONLY unless @editor.empty?
        # A key of a list alone does nothing here, whoever set it.
        found.find { |action| !Keybindings::Claims.list_only?(action) } || found.first
      end

      # Where a key is read now, for the keys that keybindings.json gives one of
      # the places alone.
      def key_place
        return :list if popup || @window

        @conversation.searching? ? :search : :box
      end

      def paste(text)
        line = Editor.normalize(text).tr("\n", " ")
        over = popup
        return over.paste(line) if over&.takes_paste?

        over&.note_typing
        window = @window
        if window && !over
          picker = window.picker
          return picker.is_a?(TodoEditor) ? picker.paste(line) : picker.type(line)
        end
        # Under a question, a list that takes text comes first.
        return if (over && write_listed(nil, line)) || @conversation.paste(line)

        # The files or images a drop names are attached as references / images.
        dropped = Paste.dropped_paths(text, cwd: @cwd)
        if dropped
          if @task
            return attach("Attaching the dropped files") { |cancel| Paste.load_dropped(dropped, signal: cancel) }
          else
            taken = Paste.load_dropped(dropped)
            Paste.put(@editor, taken).each { |msg, kind| notice(msg, kind) }
            @completion.update(@editor)
            return
          end
        end

        insert_paste(text)
        @completion.update(@editor)
      end

      # Puts pasted text into the box, with the lines that a screen's width cut
      # joined again; one undo brings them back as they were.
      def insert_paste(text)
        clean = Paste.clean(text)
        joined = Unwrap.join(clean, command: !ShellLine.state(@editor.head).nil?) if @join
        return @editor.insert_paste(text) unless joined

        @editor.insert_joined(clean, joined.text)
        notice(Unwrap.notice(joined.breaks, @keys.keys("tui.editor.undo").first || "undo"))
      end

      # Puts what the clipboard holds into the input box.
      def paste_clipboard
        screen = @screen
        attach("Reading the clipboard") do |cancel|
          source = if screen&.remote? && @clipboard.terminal_reader?
                     screen.read_picture(cancel)
                   else
                     @clipboard.read(signal: cancel)
                   end
          Paste.take(source, signal: cancel)
        end
      end

      # Puts what the block reads into the input box, and says +says+ meanwhile.
      def attach(says)
        reading(says) do |cancel|
          session = @session
          generation = @screen&.returns
          taken = yield cancel
          next if cancel.aborted? || !@session.equal?(session) || generation != @screen&.returns

          text = taken.pieces.first if taken.pieces.size == 1
          text.is_a?(String) ? insert_paste(text) : Paste.put(@editor, taken)
          taken.notices.each { |said, kind| notice(said, kind) }
          @completion.update(@editor)
          warn_of_images(@editor.text)
        end
      end

      # Runs the block beside the screen, so that it goes on drawing and taking
      # keys, with what cancels it on Esc. One reading at a time.
      def reading(says)
        task = @task or return
        return notice(HELD) if (active = @reading) && !active.aborted?

        cancel = @reading = Agent::Cancel.new
        @reading_says = says
        changed
        task.async do
          attempt { yield cancel }
        ensure
          @reading = nil if @reading.equal?(cancel)
          changed
        end
      end

      # A model that reads no images is named as soon as a message holds one.
      def warn_of_images(marked)
        said = Paste.warning(@editor, marked, @live&.spec)
        notice(said, :error) if said
      end

      # Sends what the command line said. The pictures of its first message are
      # prepared while the screen is open; Esc sends nothing and leaves the
      # messages in the input box.
      # +first+ goes before them: an empty content, with +not_before+, goes on
      # from where the session stopped.
      def send_prompts(prompts, first: [], not_before: nil)
        return give_back(prompts.map { |parts| opened(parts) }) unless sendable?

        unless prompts.first&.any?(Array)
          contents = prompts.filter_map do |parts|
            content = content_of(opened(parts))
            content && hooked_content(content, nil)
          end
          return start(first + contents, not_before: not_before)
        end

        reading("Preparing the attached images") do |cancel|
          marked = prompts.map { |parts| opened(parts, cancel) }
          warn_of_images(marked.join)
          next give_back(marked) if cancel.aborted?

          start(first + marked.filter_map { |text| (content = content_of(text)) && hooked_content(content, nil) },
                not_before: not_before)
        end
      end

      # The parts of a message of the command line as marked text.
      def opened(parts, cancel = nil)
        marked, notices = Paste.opening(@editor, parts, signal: cancel)
        notices.each { |text, kind| notice(text, kind) }
        marked
      end

      # The message +marked+ stands for, remembered so that one that was not
      # sent comes back to the box with its markers. A skill or a template it
      # names is filled in; the pictures are those of what was typed. Nil when
      # nothing is to be sent.
      def content_of(marked)
        sent = expanded(marked) or return
        content = Paste.message(@editor, marked)
        content[0] = LLM::Text.new(History.trim(@editor.expanded(sent))) unless sent.equal?(marked)
        @waiting.mark(content, marked)
        content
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
        when "app.exit" then request_quit(0)
        when "app.editor.external" then edit
        when "app.suspend" then suspend_screen
        when "app.history.search" then open_history
        when "app.clipboard.pasteImage" then paste_clipboard
        when "app.todo.toggle" then toggle_todo
        when "app.children.list"
          if @subagents.any?
            @subagents.focused? ? open_subagent_log(@subagents.selected_entry) : @subagents.focus!
          else
            open_tasks(filter: :children)
          end
        when "app.help.show" then show_hotkeys
        when "app.model.select" then attempt { open_models("") }
        when "app.model.cycleForward" then cycle_model(1)
        when "app.model.cycleBackward" then cycle_model(-1)
        when "tui.input.tab" then toggle_permission_mode
        when "tui.editor.cursorUp"
          @editor.empty? && @waiting.queued? ? dequeue : @editor.perform(action)
        when "tui.editor.cursorDown"
          !@editor.browsing? && @editor.at_bottom? && @subagents.any? ? @subagents.focus! : @editor.perform(action)
        else @editor.perform(action) if Editor::ACTIONS.key?(action)
        end
      end

      def toggle_permission_mode
        policy = @live&.policy or return
        policy.bypass = !policy.bypass?
        if policy.bypass?
          notice("◆Bypass · calls run without asking", :accent)
        else
          notice("◇Guarded · asking before calls")
        end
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
        screen = @screen
        if screen && screen.inline&.viewer? && !menu_open? && !@conversation.open?
          screen.viewer = false
          @transcript.view.bottom
          @escape.forget
          return
        end
        # With nothing to stop, Esc leaves the shell by clearing the box, as Pi.
        return Escape.clear_draft(@editor, @history) if idle_shell_draft?
        if @editor.browsing? && !menu_open? && !@conversation.open?
          @editor.cancel_history
          @escape.forget
          return
        end
        if @subagents.focused? && !menu_open? && !@conversation.open?
          if @subagents.viewing?
            @subagents.leave_session!
            @status.clear_override
          else
            @subagents.blur!
          end
          return
        end

        going_on = Escape::State.new(menu: menu_open? || @conversation.open?,
                                     subagent: @subagents.viewing?,
                                     retrying: @retrying,
                                     compacting: @summarizing, queued: @waiting.queued?,
                                     working: @running || !@reading.nil? || shell_running?, draft: @editor.text,
                                     branches: true)
        case @escape.next_action(going_on)
        when :close_menu then close_menu
        when :leave_subagent
          @subagents.leave_session!
          @status.clear_override
        when :dequeue then dequeue
        when :open_branches then attempt { open_branches }
        when :cancel_compaction, :cancel_retry, :interrupt then stop_one
        when :clear_draft then Escape.clear_draft(@editor, @history)
        end
      end

      def idle_shell_draft?
        return false if menu_open? || @conversation.open? || @running || @reading || shell_running?

        !ShellLine.state(@editor.head).nil?
      end

      # What one Esc stops: what is being read first, then the run, then the
      # command of a shell line.
      def stoppable = @reading || (@running ? @cancel : @shell_cancel)

      # Stops that one. A run stopped this way has its wait for a provider given
      # up too, so that it is not asked about again.
      def stop_one
        target = stoppable or return
        @agent&.decline if target.equal?(@cancel)
        target.abort!
      end

      # Ctrl+C copies an active selection, else clears the input box, and twice in a row quits.
      def clear
        if (selected = @conversation.selection_text)
          copy(selected, nil, COPIED)
          @conversation.dismiss
          return
        end
        if @editor.browsing? && !menu_open? && !@conversation.searching?
          @editor.cancel_history
          @escape.forget
          return
        end

        case @escape.clear_action(menu: menu_open? || @conversation.searching?, draft: @editor.text)
        when :quit then request_quit(0)
        when :close_menu then close_menu
        else Escape.clear_draft(@editor, @history)
        end
      end

      def request_quit(status = 0)
        active = @subagents.active_entries
        return quit(status) if active.empty?

        word = active.size == 1 ? "subagent is" : "subagents are"
        names = active.first(3).map(&:assignment).join(", ")
        text = "#{active.size} background #{word} still running (#{names}).\nQuit anyway?"
        choices = [
          Picker::Item.new(value: :stay, title: "Stay", description: "Keep waiting for running subagents"),
          Picker::Item.new(value: :quit, title: "Quit", description: "Exit now and interrupt running subagents")
        ]
        ask_popup("Subagents running", text, choices, safe: :stay, quits: false) do |choice|
          quit(status) if choice == :quit
        end
      end

      def edit
        screen = @screen or return
        text, failed = unwatched { screen.edit(@editor.exported) }
        text ? @editor.import(text) : notice(failed.to_s, :error)
        # After the text, so that what was typed meanwhile is not replaced.
        take_up(screen)
      end

      def submit
        if @subagents.viewing?
          text = @editor.submit
          @completion.close
          if text && !text.empty?
            if text.start_with?("/")
              sort_out(text)
            elsif @subagents.send_message(text)
              entry = @subagents.viewing_entry(at: now)
              id = entry&.id || @subagents.viewing_id
              if id
                attempt(passing: Session::Error) do
                  @session&.record_subagent(action: :steer, id: id,
                                            assignment: entry&.assignment, text: text)
                end
              end
              changed(typed: true)
            end
          end
          return
        end
        return unless @agent
        return if held_back?(@editor.text)

        text = @editor.submit
        @completion.close
        @sessions = nil
        sort_out(text) if text && !text.empty?
      end

      # Whether +text+ cannot be sent now, which is then said.
      def held_back?(text)
        if @reading then notice(HELD)
        elsif shell_running? && ShellLine.parse(text) then notice(ShellLine::BUSY, :error)
        else return false
        end
        true
      end

      # What typed +text+ is, for Enter and Alt+Enter alike: a shell line, which
      # runs at once, a command, or a message, which with +waits+ is sent when
      # the run is over.
      def sort_out(text, waits: false)
        line = ShellLine.parse(text)
        return run_shell(text, line) if line
        if command?(text)
          @history.add(text)
          return
        end
        return send_off(text) unless waits

        @history.add(text)
        op_id, seq = enqueued(text, text)
        send_after(text, queue_op_id: op_id, queue_seq: seq)
      end

      # Runs a shell line beside the screen, shown as it comes. What it gave
      # joins the conversation at once, or after the run that goes on.
      def run_shell(marked, line)
        task = @task or return
        @transcript.view.bottom
        @history.add(marked)
        line = line.with(command: @editor.expanded(line.command))
        cancel = @shell_cancel = Agent::Cancel.new
        tool = @shell_tool = @transcript.tool("bash", { "command" => line.command }, began: now)
        @shell_run = task.async { run_command(line, tool, cancel) }
        changed
      end

      def run_command(line, tool, cancel)
        execution = hooked_execution(line, cancel) || runner.run(line, signal: cancel) do |partial|
          tool.show(Tools::Result.new([LLM::Text.new(partial)]))
          changed
        end
        show_shell(execution, tool, ended: now)
        record_shell(execution)
      rescue ShellLine::Error => error
        tool.finish(Tools::Result.new([LLM::Text.new(error.message)], is_error: true), true, ended: now)
      ensure
        if @shell_cancel.equal?(cancel)
          @shell_cancel = nil
          @shell_run = nil
          @shell_tool = nil
        end
        changed
      end

      def runner = @shell ||= ShellLine::Runner.new(cwd: @cwd)

      def shell_running? = !!@shell&.running?

      # What +execution+ printed and how it ended, under its command line.
      def show_shell(execution, tool = @transcript.tool("bash", { "command" => execution.command }), ended: nil)
        result = execution.result
        tool.finish(result, result.is_error, ended: ended)
        @flashed = ended + Effects::FLASH_SECONDS if ended
      end

      # What `!!` gave is never told the model, so its record can be written at
      # any time. What `!` gave is a message of the user's, told with the next
      # one: during a run it waits. Written at once it would be part of what the
      # run carries on, or, when the session is opened again, stand before a
      # reply that never saw it, or between a tool call and its result, where
      # the format has no place for it. As in Pi.
      def record_shell(execution)
        unless execution.excluded
          @pending_shell.add(execution)
          return if @running

          flush_shell
          start([[]]) if !execution.cancelled && @agent && sendable?
          return
        end

        # One that cannot be written is held by the session.
        @session&.append(execution.entry)
      rescue Session::Error => error
        unsaved(error)
      end

      # Takes a shell line into the session and into what the model is told. One
      # the session cannot write is forgotten there and stays held here.
      def remember_shell(execution)
        @session&.append(execution.entry, keep: false)
        @agent&.remember(execution.messages)
      end

      # Writes down what commands gave as soon as the model can be told: between
      # two runs and in a wait for a limit, else when the run is over.
      def flush_shell
        attempt(passing: Session::Error) { @pending_shell.flush }
      rescue Session::Error => error
        unsaved(error)
      end

      # Stops the running command and waits for it, so that what it gave goes
      # into the conversation it was typed in.
      def finish_shell(task)
        @shell_cancel&.abort!
        run = @shell_run
        task.with_timeout(2) { run.wait } if run && task
        flush_shell
      rescue Async::TimeoutError
        run&.stop
      end

      # Runs +marked+ when it is a command: one that was typed, not one that
      # only stands behind a marker.
      def command?(marked)
        marked.start_with?("/") && @commands.dispatch(@editor.expanded(marked), running: @running)
      end

      # Sends the marked text. During a run it is queued to steer, as in Pi,
      # while the loop takes it, and else it waits for the run to end.
      def send_off(marked)
        agent = @agent or return
        # Without a key the message stays where it was typed.
        return @editor.replace(marked) unless sendable?(again: true)

        @history.add(marked)
        @transcript.view.bottom
        changed(typed: true)
        content = content_of(marked) or return
        unless @running
          echo_text = words(content)
          unless echo_text.empty?
            @banner&.sent
            @transcript.said(:user, "#{echo_text}\n", processing: true)
            @echoed_user = echo_text
            changed
          end
          return ask_executables do
            message = hooked_content(content, nil)
            if message
              @human_prompts[message.object_id] = "typed"
              op_id, seq = enqueued(message, marked)
              @queue_op_refs[message.object_id] = [op_id, seq] if op_id && seq
              start([message])
            else
              @echoed_user = nil
            end
          end
        end
        content = hooked_content(content, "steer") or return
        @human_prompts[content.object_id] = "queued"
        op_id, seq = enqueued(content, marked)
        # The run may seem to go on with the loop past it, as in a hook of the
        # run's end, or have passed it while a hook had the message.
        unless @taking
          @queue_op_refs[content.object_id] = [op_id, seq] if op_id && seq
          return send_after(content, queue_op_id: op_id, queue_seq: seq)
        end

        # What commands gave goes with the next message: in a wait for a limit,
        # which no turn is open around, that is this one.
        flush_shell if agent.idle_wait?
        @waiting.steer(agent, content, marked, origin: { "kind" => "human" }, prompt_source: "queued",
                       queue_op_id: op_id, queue_seq: seq)
      end

      # Sends +waiting+ after the run, which may have ended while the record of
      # it was written: then nothing else would send it.
      def send_after(waiting, queue_op_id: nil, queue_seq: nil)
        @waiting.follow(waiting, queue_op_id: queue_op_id, queue_seq: queue_seq)
        start([]) unless @running
      end

      # As in Pi, during a run the text waits until the run is over, and
      # otherwise it is sent at once. A shell line runs at once either way.
      def follow_up
        return submit unless @running

        text = History.trim(@editor.text)
        return if text.empty? || !@agent || held_back?(text)

        @editor.replace("")
        @completion.close
        @transcript.view.bottom
        changed(typed: true)
        sort_out(text, waits: true)
      end

      # Sends queued message(s) right away: interrupts the active turn so the
      # Option B loop immediately advances to the queue, or starts a turn when idle.
      def send_queued_now
        return unless @waiting.queued?

        if @running
          stop_one
        else
          start([])
        end
      end

      # Takes back what waits to be sent into the input box for editing.
      def dequeue
        taken, refs = if @waiting.respond_to?(:take_queued_with_refs)
                        @waiting.take_queued_with_refs(@agent)
                      else
                        [@waiting.take_queued(@agent), []]
                      end
        return notice("No queued messages to restore") if taken.empty?

        first_error = nil #: Session::Error?
        taken.each_with_index do |item, index|
          ref = refs[index]
          record_queue_op("dequeue", item, queue_op_id: ref&.first, queue_seq: ref&.last)
        rescue Session::Error => error
          first_error ||= error
        end
        give_back(taken)
        raise first_error if first_error
      end

      # Records that +content+, typed as +marked+, is to be sent. When that cannot
      # be written nothing is sent, and what was typed is in the input box again.
      def enqueued(content, marked)
        record_queue_op("enqueue", content, origin: { "kind" => "human" })
      rescue Session::Error
        @human_prompts.delete(content.object_id)
        @queue_op_refs&.delete(content.object_id)
        @echoed_user = nil
        give_back([marked])
        raise
      end

      def record_queue_op(operation, content, origin: nil, queue_op_id: nil, queue_seq: nil)
        text = content.is_a?(String) ? content : words(content)
        return nil if text.empty?

        session = @session
        op_id = queue_op_id || SecureRandom.uuid_v7
        seq = queue_seq || next_queue_seq(session)
        entry = {
          "type" => "queue-operation", "operation" => operation, "content" => text,
          "queueOpId" => op_id, "queueSeq" => seq
        } #: Hash[String, untyped] # JSON record appended to session store
        entry["origin"] = origin if origin
        write_op = lambda do
          attempt(passing: Session::Error) { session&.append(entry, keep: false, sync: true) }
        end
        if session&.respond_to?(:path) && session.path
          timeout = @input_lock_timeout || Session::InputLock::DEFAULT_TIMEOUT
          Session::InputLock.with_lock(session.path, expected_session_id: session.id,
                                       current_session_id: -> { @session&.id }, timeout: timeout, &write_op)
        else
          write_op.call
        end
        [op_id, seq]
      end

      def next_queue_seq(session)
        max_seen = if session && session.respond_to?(:entries)
                     session.entries.filter_map { |one| one["queueSeq"] if one.is_a?(Hash) && one["queueSeq"].is_a?(Integer) }.max || 0
                   else
                     0
                   end
        current = @queue_seq || 0
        @queue_seq = (current > max_seen ? current : max_seen) + 1
      end

      def start(contents, not_before: nil)
        if @running
          @waiting.line_up(contents) unless contents.empty?
          return
        end
        task = @task or return
        @running = true
        @outcome = nil
        cancel = @cancel = Agent::Cancel.new
        @run = task.async { watched { converse(contents, cancel, not_before) } }
      end

      # Sends each of +contents+ in turn, and what was queued meanwhile.
      # An empty content adds no message: the conversation goes on from where it
      # stopped, at +not_before+ when a limit has not lifted yet.
      #
      # Only this says that a run is over: when nothing waits, or all that did is
      # back in the input box after Esc, a stop or a record that could not be
      # written. Until then it goes round, for what was typed while the run
      # seemed to end.
      def converse(contents, cancel, not_before)
        @halted = false
        @compaction_failed = false
        @waiting.line_up(contents)
        return give_back(@waiting.take_all(@agent)) unless mended?

        agent = @agent or return
        session = @session or return
        loop do
          ran_summary = !!@summary_asked
          cancel = send_in_turn(agent, session, cancel, not_before)
          tell_settled(cancel)
          if @halted || cancel.aborted?
            give_back(@waiting.take_all(agent))
          elsif !@waiting.pending? && !@summary_asked && !ran_summary && !@compaction_failed &&
                @outcome&.first != :failed && (goal_prompt = GoalCommand.next_continuation(self))
            @waiting.line_up([[LLM::Text.new(goal_prompt)]])
          end
          break unless @waiting.pending? || @summary_asked
        end
      rescue Session::Error => error
        unsaved(error)
      rescue StandardError
        # The screen closes for it (#watched), and #settle would drop these.
        keep_unsent
        raise
      ensure
        @live&.tasks&.block_wakes if @halted || cancel.aborted? || @mend
        @running = @taking = false
        @limit_until = nil
        # A summary that raised ends without saying so, and so does a wait.
        @summarizing = @retrying = false
        drop_summary
        @transcript.settle(@shell_tool)
        # A run that was cut off leaves nothing behind either.
        if cancel.aborted?
          outcome = [:failed, :Interrupted] #: [Symbol, Symbol]
          @outcome ||= outcome
          give_back(@waiting.take_all(@agent))
        end
        @waiting.settle
        flush_shell unless @mend
        changed
      end

      def send_in_turn(agent, session, cancel, not_before)
        while (content = upcoming(cancel))
          @taking = true
          # What a shell line gave meanwhile is told with this message.
          attempt(passing: Session::Error) { @pending_shell.flush }
          resumed = content.empty?
          was_going = resumed ? nil : @waiting.typed(content)
          attempt { @live&.apply_prompt(user_message: !resumed) }
          human_source = resumed ? nil : @human_prompts.delete(content.object_id)
          op_ref = resumed ? nil : (@queue_op_refs.delete(content.object_id) || @waiting.take_lined_ref(content))
          Modes::Print.ask(agent, session, (content unless resumed),
                           signal: cancel,
                           not_before: (not_before if resumed),
                           origin: (human_source ? { "kind" => "human" } : { "kind" => "program" }),
                           prompt_source: human_source,
                           queue_op_id: op_ref&.first,
                           queue_seq: op_ref&.last) do |event|
            receive(event)
            breathe
          end
          # A verdict that could not be written stops the run too.
          session.flush
          @taking = false
          verdict = agent.verdict
          if cancel.aborted? && !verdict&.stops? && !@leaving && @waiting.queued?
            # Interrupt the active turn and immediately advance to the queued
            # message(s) instead of dumping them back into the input box.
            @waiting.requeue(agent)
            @waiting.go(nil)
            @transcript.settle(@shell_tool)
            notice("Interrupted — sending queued message")
            cancel = @cancel = Agent::Cancel.new
            next
          end
          if cancel.aborted? || verdict&.stops?
            @halted = true
            restored = @waiting.take_all(agent)
            if cancel.aborted? && !@leaving && was_going && !restored.any? { |item| item == was_going }
              restored.unshift(was_going)
            end
            give_back(restored)
            stopped(cancel, verdict)
          else
            @waiting.requeue(agent)
          end
        end
        cancel
      end

      # The next follow-up to send; one that is not to be sent is passed over.
      def next_follow_up
        while (waiting = @waiting.next_follow_up)
          ref = @waiting.take_last_follow_up_ref
          unless waiting.is_a?(String)
            @queue_op_refs[waiting.object_id] = ref if ref
            return waiting
          end

          typed = content_of(waiting)
          content = typed && hooked_content(typed, "followUp")
          @waiting.go(content)
          if content
            @queue_op_refs[content.object_id] = ref if ref
            return content
          end
        end
      end

      def stopped(cancel, verdict)
        if cancel.aborted?
          @outcome = %i[failed Interrupted]
          attempt(passing: Session::Error) { @session&.record_interrupted(reason: "Operation aborted") }
          notice("✕ Interrupted · Operation aborted", :warning)
        elsif verdict && (verdict.kind == :limit || @agent&.paused&.limit?) then notice(verdict.reason, :error)
        elsif (halt = @agent&.halt) then notice(halt, :error)
        end
      end

      # What was not sent goes back to the input box, before what is there, with
      # its markers.
      def give_back(contents)
        return if contents.empty?

        restored = Escape.restore(contents.map { |content| @waiting.as_typed(content) }, @editor.text)
        @editor.replace(restored.text)
        @completion.close
      end

      def words(content) = Waiting.words(content)

      # Cancels what is running and waits for it, so that the conversation is
      # kept as it ended. Unlike after Esc, nothing that waits is sent any more
      # and what was sent is not asked again: another conversation comes.
      def stop_run(task)
        run = @run or return
        return unless task

        @leaving = true
        @cancel&.abort!
        task.with_timeout(2) { run.wait }
      rescue Async::TimeoutError
        run&.stop
      ensure
        @leaving = false
      end

      def started(message)
        @parts = {}
        @writing = false
        return unless message.is_a?(LLM::UserMessage)
        # What a hook added for the model alone is not shown.
        return if aside?(message)
        @user = message
        content = message.content
        return todo_noted(content.to_s) if Note.note?(content)

        # The first message ends the banner's light.
        @banner&.sent
        text = words(message.content)
        if @echoed_user == text
          @echoed_user = nil
          return
        end
        @echoed_user = nil
        # Nobody is answering a question of a saved conversation.
        @transcript.said(:user, "#{text}\n", processing: !@reopening)
      end

      def aside?(message) = message.is_a?(PiHooks::Values::CustomMessage) && !message.display

      # A message of the user's has its record, so it waits no longer.
      def recorded(message)
        return if message.is_a?(PiHooks::Values::CustomMessage) || Note.note?(message.content)

        # A steering message reaches the next request inside the running loop,
        # without passing through send_in_turn again.
        attempt { @live&.apply_prompt } if @waiting.sent(message.content)
      end

      def ended(message)
        case message
        when LLM::UserMessage
          started(message) unless message.equal?(@user)
        when LLM::AssistantMessage
          take_back_changed(message)
          said(message)
          finalize_said(message)
          # What can be copied is the answer as the model wrote it.
          @transcript.finish_reply do
            message.content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join.strip
          end
          @parts = {}
          @writing = false
          @status.add(message.usage)
          @status.response_model = message.response_model if message.response_model && !message.response_model.empty?
          outcome(message)
          @clear_next_frame = true
        end
      end

      # Delegates automatic session naming to Session::Store#auto_name! and
      # notifies plugins / window title whenever the persisted name changes.
      def auto_name_session
        store = @session
        return unless store

        if @auto_session_id != store.id
          @auto_session_id = store.id
          @auto_session_name = nil
        end

        store.auto_name!
        current = store.name
        return unless current && current != @auto_session_name

        @auto_session_name = current
        session_named(current) if store.auto_named?
      rescue StandardError
        nil
      end

      # +live+ says that the message is arriving now.
      def said(message, live: false)
        return unless message.is_a?(LLM::AssistantMessage)

        message.content.each_with_index do |block, place|
          growing = live && place == message.content.size - 1
          case block
          when LLM::Text then take_in(part(place, :assistant), block.text, live: live, growing: growing)
          when LLM::Thinking then take_in(part(place, :thinking), block.thinking, live: live, growing: growing)
          end
        end
      end

      def finalize_said(message)
        message.content.each_with_index do |block, place|
          entry = @parts[place]
          next unless entry

          case block
          when LLM::Text then entry.finalize(block.text)
          when LLM::Thinking then entry.finalize(block.thinking, ended: now)
          end
        end
      end

      def arrived(entry, text, at)
        count = text.scrub.each_grapheme_cluster.count { |cluster| !cluster.match?(/\A\s/) }
        return if count.zero?

        @glow.clear unless entry.equal?(@glowing)
        @glow.reject! { |came, _| at - came >= Effects::GLOW_SECONDS }
        @glowing = entry
        @glow << [at, count]
      end

      def part(place, kind) = @parts[place] ||= @transcript.said(kind, began: (kind == :thinking ? now : nil))

      def outcome(message)
        @outcome = OUTCOMES[message.stop_reason]
        case message.stop_reason
        when "aborted"
          err_msg = message.error_message
          if err_msg && err_msg.include?("doom-loop")
            notice(err_msg, :error)
            notify_terminal(err_msg)
          end
        when "error" then notice("Error: #{message.error_message || "the request failed"}", :error)
        when "length" then notice(Agent::Controller::TRUNCATED, :error)
        end
      end

      # +began+ and +ended+ are nil for a call read from a saved conversation.
      def calling(id, name, arguments, began: nil, parent_id: nil)
        @writing = false
        @busy[id] = name
        detail = tool_detail(name, arguments)
        @busy_details[id] = detail if detail
        if name == "subagent"
          @subagents.record_start(id, arguments, at: began || now)
          session = @session
          if began && session
            # Tool call arguments may hold arbitrary JSON values.
            args = arguments.is_a?(Hash) ? arguments : {} #: Hash[String, untyped]
            attempt(passing: Session::Error) do
              session.record_subagent(action: :start, id: id, assignment: args["assignment"].to_s,
                                      model: args["model"], thinking: args["thinking"])
            end
          end
        end
        return if @tools.key?(id)

        depth = parent_id ? (@tool_depth[parent_id].to_i + 1) : 0
        @tool_depth[id] = depth
        @tools[id] = @transcript.tool(name, arguments || {}, began: began, depth: depth)
      end

      def busy_phrase
        if @busy.size == 1
          id, name = @busy.first
          detail = @busy_details[id]
          return detail && !detail.empty? ? "Running #{name} · #{detail}" : "Running #{name}"
        end

        names = @busy.values.uniq
        if names.size == 1
          details = @busy.keys.filter_map { |k| @busy_details[k] }.first(2)
          summary = details.empty? ? nil : details.join(", ")
          return summary ? "Running #{@busy.size} #{names.first} · #{Cells.fit(summary, 42)}" : "Running #{@busy.size} #{names.first}"
        end

        "Running #{@busy.size} tools · #{names.join(", ")}"
      end

      def tool_detail(name, arguments)
        return unless arguments.is_a?(Hash)

        raw = case name
              when "bash" then KeyMask::SHARED.conceal(arguments["command"].to_s)
              when "read", "write", "edit", "ls" then arguments["path"].to_s
              when "grep", "find" then [arguments["pattern"], arguments["path"]].compact.map(&:to_s).reject(&:empty?).join(" ")
              else arguments.values.find { |v| v.is_a?(String) && !v.strip.empty? }.to_s
              end
        line = TUI.clean(raw).lines(chomp: true).map(&:strip).reject(&:empty?).first.to_s.gsub(/\s+/, " ")
        Cells.fit(line, 48) unless line.empty?
      end

      def partly(id, result)
        @subagents.record_partial(id, result) if @busy[id] == "subagent" && result
        @tools[id]&.show(result) if result
      end

      def called(id, result, failed, ended: nil)
        was_subagent = @busy[id] == "subagent"
        @busy.delete(id)
        @busy_details.delete(id)
        @tool_depth.delete(id)
        if was_subagent
          @subagents.record_end(id, result, failed, at: ended || now)
          entry = @subagents.find(id, at: ended || now)
          if ended
            label = Cells.fit(entry&.assignment || "subagent", 48)
            if failed
              notice("✕ Subagent failed · #{label}", :error)
            else
              notice("◆ Subagent done · #{label}", :note)
            end
          end
          session = @session
          if ended && session
            out_text = result && result.respond_to?(:content) && result.content.is_a?(Array) ?
                         result.content.filter_map { |b| b.text if b.is_a?(LLM::Text) }.join("\n") : result.to_s
            attempt(passing: Session::Error) do
              session.record_subagent(action: :end, id: id, assignment: entry&.assignment,
                                      state: failed ? :failed : :completed, model: entry&.model,
                                      thinking: entry&.thinking, text: out_text)
            end
          end
        end
        tool = @tools.delete(id)
        return unless tool && result

        tool.finish(result, failed, ended: ended)
        @flashed = ended + Effects::FLASH_SECONDS if ended
      end

      # Puts a conversation gone on with on the screen, from the records of its
      # branch, so that shell lines show as they ran. What a summary replaced
      # for the model is shown too.
      def replay(branch)
        @reopening = true
        edits = branch.select { |entry| entry["type"] == "context_edit" }
        last_aborted = false
        branch.each do |entry|
          if entry["type"] == "compaction"
            @transcript.settle
            @tools.clear
            @tool_depth.clear
            @busy.clear
            @busy_details.clear
            summarized_note(entry)
            last_aborted = false
            next
          end

          if entry["type"] == "custom"
            case entry["customType"]
            when Session::Store::SUBAGENT_EVENT
              @subagents.replay_event(entry["data"])
            when Session::Store::INTERRUPTED_EVENT
              reason = entry.dig("data", "reason") || "Operation aborted"
              notice("✕ Interrupted · #{reason}", :warning) unless last_aborted
              last_aborted = true
            end
            next
          end

          execution = ShellLine::Execution.read(entry["message"]) if entry["type"] == "message"
          if execution
            show_shell(execution)
            last_aborted = false
            next
          end

          # The context leaves out the details of a result, which the screen draws.
          Session::Entry.context([entry, *edits]).first.each do |said|
            replayed(said, entry.dig("message", "details"))
            last_aborted = said.is_a?(LLM::AssistantMessage) && said.stop_reason == "aborted"
          end
        end
        @busy.clear
        @busy_details.clear
        @tool_depth.clear
        orphaned = @subagents.settle_replayed_orphans!
        unless orphaned.empty?
          word = orphaned.size == 1 ? "subagent" : "subagents"
          summary = orphaned.first(3).join(", ")
          notice("◆ #{orphaned.size} background #{word} did not finish before restart (#{summary})", :warning)
        end
        # The name is taken from the whole branch, so once is enough for it.
        auto_name_session unless branch.empty?
        # How a run of the saved conversation ended is no news.
        @outcome = nil
      ensure
        @reopening = false
      end

      def replayed(message, details = nil)
        if message.is_a?(LLM::UserMessage) && Note.note?(message.content)
          # What else the program told the model is not shown.
          todo_replayed(message.content.to_s) if Todo::Notice.notice?(message.content)
        elsif message.is_a?(LLM::ToolResultMessage)
          result = Tools::Result.new(message.content, is_error: message.is_error, details: details || {})
          called(message.tool_call_id, result, message.is_error)
        else
          ended(message)
          recall(message) if message.is_a?(LLM::AssistantMessage)
        end
      end

      def recall(message)
        message.content.each { |block| calling(block.id, block.name, block.arguments) if block.is_a?(LLM::ToolCall) }
        notice("✕ Interrupted · Operation aborted", :warning) if message.stop_reason == "aborted"
      end

      # The list of sessions while one of its views takes the whole screen.
      def session_view
        browser = @window&.picker
        browser if !@question && browser && browser.is_a?(SessionBrowser) && browser.full?
      end

      def full_view(frame, browser)
        width = frame.area.width
        browser.resize(width, frame.area.height)
        browser.rows.each_with_index { |runs, y| frame.render_widget(Cells.line(runs), row_rect(y, width)) }
      end

      def render(frame, at)
        area = frame.area
        width = area.width
        height = area.height
        # A terminal may report no size at all, as one does while it closes.
        return if width.zero? || height.zero?

        if @motion.depth != :basic &&
           (Theme.current.palette? || (@motion.background && @motion.background != @motion.terminal))
          ground = Theme.fetch(:screen_ground)
          frame.render_widget(Ratatui::Widgets::Block.new.style(ground), area) if ground&.bg
        end

        follow_theme
        view = session_view
        return full_view(frame, view) if view

        @size = [width, height]
        @status.session = @session&.name || @session&.id&.slice(0, 8)
        sync_subagent_status(at)
        foot_rows = foot(width, at).last(height)
        if @screen&.inline&.viewer?
          hint = Cells.line([[" History · Esc to return", :dim]])
          foot_rows = [hint, *foot_rows].first(height)
        end
        foot_top = height - foot_rows.size
        foot_rows.each_with_index { |row, y| frame.render_widget(row, row_rect(foot_top + y, width)) }
        subagent_rows = if @window
                          [] #: Array[Ratatui::Line]
                        else
                          @subagents.rows(width, at: at, effects_enabled: @effects.moves?)
                        end
        under = Cells.at_least(foot_top - subagent_rows.size, 0)
        @subagent_top = subagent_rows.empty? ? nil : under
        @subagent_bottom = subagent_rows.empty? ? nil : foot_top
        subagent_rows.each_with_index { |row, y| frame.render_widget(row, row_rect(under + y, width)) }
        @box_top = nil
        @box_bottom = under
        bottom = box(frame, width, under)
        @box_top ||= bottom
        unless @popups.empty?
          popup_tall = @popups.map { |window| window.height_for(width, bottom) }.max.to_i
          bottom = Cells.at_least(bottom - popup_tall, 0)
        end
        banner = @banner
        banner.height = height if banner
        bottom -= draw_places(frame, width, bottom)
        bottom -= draw_todo(frame, width, bottom, at)
        width = draw_side(frame, width, bottom)
        waiting_rows = @waiting.rows
        queued = waiting_rows.each_with_index.map do |(label, text), idx|
          steering = label == Waiting::STEERING
          body_role = steering ? :muted : :dim
          body = @editor.shown(text).tr("\n", " ")
          runs = [[" #{body}", body_role]] #: Array[Cells::run]
          runs << [" · esc to edit · ctrl+enter to send now", :dim] if idx == waiting_rows.size - 1
          Cells.line(Cells.fit_runs(runs, width))
        end
        room = Cells.at_least(bottom - queued.size, 0)
        subagent_view = @subagents.viewing? ? @subagents.session_rows(width, room, at: at, effects_enabled: @effects.moves?) : nil
        replaced = subagent_view || replaced_conversation(width, room, at)
        # While a question waits the calls above it stand still and dim so the
        # active question stands out clearly.
        conv_cacheable = @busy.empty? && (banner.nil? || banner.sent?) && !@question && !@rewind_line && !replaced
        if !replaced && conv_cacheable
          said = @conversation.rows(width, room, at: at, cacheable: true)
        else
          said = replaced || @conversation.rows(width, room, at: (at unless @question), cacheable: false)
        end
        if @question
          said = said.map { |runs| runs.map { |text, _| [text, :dim] } }
        elsif (rw_line = @rewind_line) && !replaced
          meta = @transcript.view.shown
          offset = meta.size - said.size
          marker_line = rw_line + 1
          said = said.map.with_index do |runs, idx|
            entry = meta[offset + idx]
            next runs unless entry && entry.line >= rw_line

            if entry.line == marker_line && entry.row.zero?
              rest = [] #: Array[Cells::run]
              runs.each { |text, _| rest << [text.to_s, :dim] }
              first_pair = rest.first
              if first_pair && !first_pair[0].empty?
                rest[0] = [first_pair[0].sub(/\A\s/, ""), :dim]
                [["→", :ruby_strong], *rest]
              else
                [["→", :ruby_strong], *rest]
              end
            else
              runs.map { |text, _| [text, :dim] }
            end
          end
        end
        cached_lines = @last_shown_lines
        if conv_cacheable && queued.empty? && @last_said_ref.equal?(said) && @last_shown_bottom == bottom && cached_lines
          shown = cached_lines
        else
          before = @built_lines
          @built_lines = no_lines
          rows = said.map { |runs| replaced ? Cells.line(runs) : built_line(runs, before) } + queued
          shown = rows.last(bottom)
          if conv_cacheable && queued.empty?
            @last_said_ref = said
            @last_shown_bottom = bottom
            @last_shown_lines = shown
          else
            @last_said_ref = nil
            @last_shown_lines = nil
          end
        end
        @screen&.inline&.gap(shown.size, bottom) unless popup || replaced || width != area.width
        unless shown.empty?
          cached_para = @last_paragraph
          cached_rect = @last_paragraph_rect
          if cached_para && cached_rect && @last_paragraph_lines.equal?(shown) && @last_paragraph_width == width
            frame.render_widget(cached_para, cached_rect)
          else
            para = Ratatui::Widgets::Paragraph.new(Ratatui::Text.new(shown))
            rect = Ratatui::Rect.new(0, 0, width, shown.size)
            @last_paragraph_lines = shown
            @last_paragraph_width = width
            @last_paragraph = para
            @last_paragraph_rect = rect
            frame.render_widget(para, rect)
          end
        end
        freshen(frame, width, shown, shown.size - queued.size, at) unless replaced
      end

      # The line of a row of the conversation. A row that stands as it was is
      # the same object as in the frame +before+, and so is its line then.
      def built_line(runs, before)
        @built_lines[runs] ||= before[runs] || Cells.line(runs)
      end

      def no_lines
        lines = {} #: Hash[Array[Cells::run], Ratatui::Line]
        lines.compare_by_identity
      end

      def row_rect(y, width)
        if @row_rects_width != width
          @row_rects_width = width
          @row_rects = []
        end
        @row_rects[y] ||= Ratatui::Rect.new(0, y, width, 1)
      end

      # Rows kept from the last frame have the colours of the theme they were
      # made in.
      def follow_theme
        theme = Theme.current
        return if theme.equal?(@drawn_theme)

        @drawn_theme = theme
        @built_lines = no_lines
        @dim_rule_line = @last_said_ref = @last_shown_lines = @last_paragraph_lines = @last_paragraph = nil
        [@status, @conversation, @subagents].each(&:restyle)
      end

      def dim_rule(width)
        cached = @dim_rule_line
        return cached if cached && @dim_rule_width == width

        @dim_rule_width = width
        @dim_rule_line = Cells.line([["─" * width, :dim]])
      end

      # The rows under the input box: the status, and what a second press does
      # where there is that to tell. The latter takes the place of the folder,
      # the model and the tokens, never of what the run says of itself.
      def foot(width, at)
        above, lead = lead(width, at)
        rows = status_rows(width, at, with_status_items(width, lead))
        above + with_key(lead, rows) + rows_below(width, @size.fetch(1))
      end

      # The status row led by +lead+, with what a second press does.
      def status_rows(width, at, lead)
        @status.schedule = active_schedule_label
        forms = @escape.hint(@keys, at) or return [status_line(width, lead)]

        room = Cells.at_least(width - 2, 0)
        text = forms.find { |form| Cells.sum(form.grapheme_clusters) <= room } || Cells.fit(forms.last.to_s, room)
        hint = Ratatui::Span.styled(" #{text} ", STYLES.fetch(:hint))
        return [Ratatui::Line.new([hint])] if lead.empty?

        beside = [Ratatui::Span.raw(" "), *lead, Ratatui::Span.raw("  "), hint]
        return [Ratatui::Line.new(beside)] if beside.sum(&:width) <= width

        [status_line(width, lead), Ratatui::Line.new([hint])]
      end

      def active_timers
        rows = @live&.tasks&.timers&.rows
        return [] unless rows

        rows.select { |row| row.state == :waiting || row.state == :paused }
      end

      def active_schedule_label
        items = [] #: Array[String]
        loop_badge = LoopCommand.active_label(self)
        items << loop_badge if loop_badge
        timers = active_timers
        unless timers.empty?
          soonest = timers.min_by(&:deadline)
          if soonest
            left = (soonest.deadline - Time.now).ceil
            left = 0 if left.negative?
            formatted = if left < 60
                          "#{left}s"
                        elsif left < 3600
                          format("%dm%02ds", left / 60, left % 60)
                        else
                          format("%dh%02dm", left / 3600, (left % 3600) / 60)
                        end
            items << (timers.size > 1 ? "⏱ #{timers.size} (#{formatted})" : "⏱ #{formatted}")
          end
        end
        items.empty? ? nil : items.join(" · ")
      end

      # The rows above the status row, and the spans of that row that say the
      # shell state of the input box and what is running or how it ended.
      def lead(width, at)
        state = shell_state
        label = Ratatui::Span.styled(ShellLine.label(state).to_s, shell_colour(state).add_modifier(:bold)) if state
        bypass = !state && @live&.policy&.bypass?
        label ||= Ratatui::Span.styled("◆bypass", STYLES.fetch(:warning).add_modifier(:bold)) if bypass
        above, spans = running(width, at, label ? label.width + 2 : 0)
        return [above, spans] unless label

        [above, spans.empty? ? [label] : [label, Ratatui::Span.raw("  "), *spans]]
      end

      # :shell or :private_shell while the input box holds a shell line.
      def shell_state
        ShellLine.state(@editor.head) unless @question || @window
      end

      # The style of the input box and its rules while it holds a shell line.
      def shell_style
        state = shell_state
        state && shell_colour(state)
      end

      def shell_colour(state) = STYLES.fetch(state)

      def shell_box_style
        state = shell_state
        state && STYLES.fetch(:"#{state}_box")
      end

      # Keeps the newest characters of the answer that is arriving bright for a
      # moment. Its rows end at row +ending+.
      def freshen(frame, width, lines, ending, at)
        entry = @glowing
        return unless entry && ending.positive? && entry.equal?(@transcript.newest)

        glow = glow_styles(at)
        return if glow.empty?

        first = ending - entry.showing(ending)
        @effects.light(frame, glow, rows: first..(ending - 1), width: width, lines: lines)
      end

      # Draws the input box with its suggestions, the list window, or the
      # question that waits, above row +under+ and returns its first row.
      def box(frame, width, under)
        return draw_replaced_box(frame, width, under) if box_replaced?

        ruled = under >= 3
        room = Cells.at_least(under - (ruled ? 2 : 0), 0)
        lines, cursor = content(width, under, room)
        lines = lines.last(room)
        below = suggestion_rows(width, room - lines.size)
        top = under - below.size - lines.size - (ruled ? 2 : 0)
        @box_top = top
        @box_bottom = under
        first = top + (ruled ? 1 : 0)
        @content_top = first
        @content_rows = lines.size
        @below_top = under - below.size
        @below_rows = below.size
        if ruled
          style = shell_style
          rule = style ? Ratatui::Line.new([Ratatui::Span.styled("─" * width, style)]) : dim_rule(width)
          top_rule = prompt_top_rule(width, style) || rule
          frame.render_widget(top_rule, row_rect(top, width))
          frame.render_widget(rule, row_rect(first + lines.size, width))
        end
        lines.each_with_index { |line, row| frame.render_widget(line, row_rect(first + row, width)) }
        if (metrics = @editor.scroll_metrics) && lines.size == metrics[1] && width >= 2
          @editor_scrollbar_col = width - 1
          bar_area = Ratatui::Rect.new(width - 1, first, 1, lines.size)
          unless Scrollbar.render(bar_area, frame, total: metrics[0], visible: metrics[1], offset: metrics[2])
            bar = Scrollbar.glyphs(total: metrics[0], visible: metrics[1], offset: metrics[2])
            bar&.each_with_index do |glyph, row|
              frame.render_widget(Cells.line([glyph]), Ratatui::Rect.new(width - 1, first + row, 1, 1))
            end
          end
        else
          @editor_scrollbar_col = nil
        end
        below.each_with_index do |line, row|
          frame.render_widget(line, row_rect(under - below.size + row, width))
        end
        Inline.cursor(frame, cursor[0], first + cursor[1]) if cursor && !lines.empty? && !popup && !@subagents.focused?
        previews(frame, width, Cells.at_least(top, 0))
      end

      def prompt_top_rule(width, style)
        return if @window

        state = shell_state
        badge = case state
                when :shell then " ◈ ! Shell "
                when :private_shell then " ◇ !! Private shell "
                end
        hist = @editor.history_position
        pos = @editor.scroll_indicator
        tag, tag_role = if @subagents.focused?
                          [" ◆ Subagents · esc back ", :ruby_strong]
                        elsif hist
                          [" history #{hist[0]}/#{hist[1]} · ↓/esc back ", :accent]
                        elsif pos
                          [" ↑↓ #{pos[0]}–#{pos[1]}/#{pos[2]} ", :muted]
                        end
        return unless badge || tag

        badge_w = badge ? Cells.of(badge) : 0
        tag_w = tag ? Cells.of(tag) : 0
        return if width < badge_w + tag_w + 4

        rule_style = style || STYLES.fetch(:dim)
        spans = [] #: Array[Ratatui::Span]
        if badge
          spans << Ratatui::Span.styled("──", rule_style)
          spans << Ratatui::Span.styled(badge, STYLES.fetch(:"#{state}_box").add_modifier(:bold))
          fill = width - 2 - badge_w - (tag ? tag_w + 2 : 0)
        else
          fill = width - tag_w - 2
        end
        spans << Ratatui::Span.styled("─" * Cells.at_least(fill, 0), rule_style)
        if tag && tag_role
          spans << Ratatui::Span.styled(tag, STYLES.fetch(tag_role))
          spans << Ratatui::Span.styled("──", rule_style)
        end
        Ratatui::Line.new(spans)
      end

      # Reserve a preview strip above the editor for attached files and images,
      # with inline graphics thumbnails when the terminal supports them.
      def previews(frame, width, top)
        pictures = @editor.pictures
        files = @editor.files
        return top if top < 1 || width < 14 || @window || popup || (pictures.empty? && files.empty?)

        runs = [[" ", :text], ["Attachments: ", :dim]] #: Array[Cells::run]
        files.each do |ref|
          runs << ["[file: #{ref.basename}] ", :accent]
        end
        pictures.each_with_index do |_picture, i|
          runs << ["[image ##{i + 1}] ", :inline]
        end
        frame.render_widget(Cells.line(Cells.fit_runs(runs, width)), Ratatui::Rect.new(0, top - 1, width, 1))

        graphics = @screen&.graphics
        return top - 1 if pictures.empty? || top < 6 || @screen&.primary? || !graphics&.supported?

        pictures.first((width / 14).clamp(1, 6)).each_with_index do |picture, i|
          graphics.show(:editor, i, picture.image, 1 + i * 14, top - 5, 12, 4)
        end
        top - 5
      end

      # What stands between the rules, and where the cursor is in it.
      def content(width, under, room)
        window = @window
        return input_rows(width, under) unless window

        window.picker.resize(width, room)
        [window.picker.rows.map { |row| Cells.line(row) }, window.picker.cursor]
      end

      # The suggestions under the input box, in at most +room+ rows.
      def suggestion_rows(width, room)
        return Array.new unless @completion.picker && room.positive? && !@question && !@window

        @completion.rows(width, room).map { |row| Cells.line(row) }
      end

      # The rows of the input box around the cursor, and where it is in them.
      def input_rows(width, under)
        most = (under / 3).clamp(1, 8)
        @editor.resize(width, under + 1)
        rows, cursor = @editor.window(most)
        state = shell_state
        box_style = shell_box_style
        sigil_style = state ? STYLES.fetch(:"#{state}_sigil") : nil
        pos = @editor.scroll_indicator
        at_top = pos.nil? || pos[0] == 1
        lines = rows.each_with_index.map do |text, idx|
          if box_style
            safe_text = Cells.terminal_text(text)
            pad = Cells.at_least(width - Cells.of(safe_text), 0)
            if idx.zero? && at_top && (match = ShellLine::LEAD.match(safe_text))
              lead = match[0].to_s
              indent = lead[/\A\s*/].to_s
              bangs = lead.delete_prefix(indent)
              rest = safe_text.byteslice(lead.bytesize..).to_s
              spans = [] #: Array[Ratatui::Span]
              spans << Ratatui::Span.styled(indent, box_style) unless indent.empty?
              spans << Ratatui::Span.styled(bangs, sigil_style || box_style)
              spans << Ratatui::Span.styled("#{rest}#{" " * pad}", box_style)
              Ratatui::Line.new(spans)
            else
              Ratatui::Line.new([Ratatui::Span.styled("#{safe_text}#{" " * pad}", box_style)])
            end
          else
            sel = @editor.selected_cells(idx)
            if sel
              Cells.line(highlight_cells(text, sel[0], sel[1]))
            else
              first = idx.zero? && at_top
              runs = highlight_prompt_runs(text, first_line: first)
              if first && rows.size == 1 && (ghost = command_ghost_hint(text))
                avail = Cells.at_least(width - Cells.of(text), 0)
                runs << [Cells.fit(ghost, avail), :dim] if avail.positive?
              end
              Cells.line(runs)
            end
          end
        end
        [lines, cursor]
      end

      PROMPT_TOKEN = %r{(?<=\A|[\s(])(/[A-Za-z0-9_.:-]+|@[A-Za-z0-9_./:-]+|\$[A-Za-z_][A-Za-z0-9_]*|#[A-Za-z0-9_-]+)}

      # Returns a dimmed inline argument hint right after a slash command
      # before any argument has been typed (e.g. "/goal " -> "<objective> | ...").
      def command_ghost_hint(text)
        match = text.match(%r{\A(\s*/([A-Za-z0-9_.:-]+))(\s*)\z}) or return nil
        hint = @commands.hint(match[2].to_s) or return nil

        match[3].to_s.empty? ? " #{hint}" : hint
      end

      # Highlights a leading /skill or /command at prompt start, plus @file
      # mentions, $ENV vars, and #tags anywhere in the input box.
      def highlight_prompt_runs(text, first_line: true)
        return [[text, :text]] if text.empty?

        runs = [] #: Array[Cells::run]
        pos = 0
        text.scan(PROMPT_TOKEN) do
          found = Regexp.last_match or next
          from = found.begin(0) or next
          finish = found.end(0) or next
          token = found[0].to_s
          role = if token.start_with?("/")
                   first_line && text[0, from].to_s.strip.empty? ? :ruby_strong : :text
                 elsif token.start_with?("@") then :accent_strong
                 else :inline
                 end
          next if role == :text

          runs << [text[pos, from - pos].to_s, :text] if from > pos
          runs << [token, role]
          pos = finish
        end
        runs << [text[pos..].to_s, :text] if pos < text.length
        runs.empty? ? [[text, :text]] : runs
      end

      def highlight_cells(text, from_cell, upto_cell)
        before = +""
        mid = +""
        after = +""
        used = 0
        text.each_grapheme_cluster do |cluster|
          w = Cells.width(cluster)
          if used + w <= from_cell
            before << cluster
          elsif used < upto_cell
            mid << cluster
          else
            after << cluster
          end
          used += w
        end
        runs = [] #: Array[Cells::run]
        runs << [before, :text] unless before.empty?
        runs << [mid, :marked] unless mid.empty?
        runs << [after, :text] unless after.empty?
        runs.empty? ? [[text, :text]] : runs
      end
    end
  end
end
