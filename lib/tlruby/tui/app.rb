# frozen_string_literal: true

# The full screen. What it does with keys, a run, a queued message and the
# signals of the terminal follows Pi's interactive mode
# (packages/coding-agent/src/modes/interactive at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require "io/console"
require "json"
require "ratatui"
require_relative "../agent/events"
require_relative "../cli"
require_relative "../cli/first_run"
require_relative "../llm/message"
require_relative "../modes/print"
require_relative "../tools/pipeline"
require_relative "input"
require_relative "screen"
require_relative "status_line"
require_relative "transcript"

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
      Question = Struct.new(:text, :call, :answer)

      # The least time between two frames.
      FRAME_SECONDS = 0.016
      # How long an answer that keeps coming may hold the event loop.
      YIELD_SECONDS = 0.004
      QUIT_TWICE_SECONDS = 0.5
      REFUSED = "Not run: the user did not approve it."
      HINTS = "enter send · shift+enter or ctrl+j new line · esc interrupt · ctrl+c twice quit"

      def initialize(cwd:, model:, thinking:, home: nil)
        @transcript = Transcript.new
        @status = StatusLine.new(cwd: cwd, model: model, thinking: thinking, home: home)
        @input = Input.new
        # The entries of the answer being received, by the place of the block.
        @parts = {} #: Hash[Integer, Transcript::Said]
        @tools = {} #: Hash[String, Transcript::Tool]
        @busy = {} #: Hash[String, String]
        @steering = [] #: Array[String]
        @user = nil #: LLM::UserMessage?
        @question = nil #: Question?
        @running = @retrying = @dirty = false
        @cleared = @drawn = @yielded = 0.0
        @wake = Thread::Queue.new
        @quit = Thread::Queue.new
        @screen = nil #: Screen?
        @agent = nil #: Agent::Loop?
        @session = nil #: Session::Store?
        @cancel = nil #: Agent::Cancel?
        @run = nil #: Async::Task?
        @failure = nil #: StandardError?
        @transcript.said(:dim, "tlruby #{VERSION} · #{HINTS}")
      end

      # Runs the screen until the user leaves it or a signal ends it, and
      # returns the exit status. +history+ is the conversation gone on with,
      # +prompts+ what to send at once.
      def run(screen, input, agent:, session:, history:, prompts:, notices:, first_run:)
        @screen = screen
        @agent = agent
        @session = session
        replay(history)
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
        when "message_update" then said(event.message)
        when "message_end" then ended(event.message)
        when "tool_execution_start" then calling(event.tool_call_id.to_s, event.tool_name.to_s, event.args)
        when "tool_execution_update" then partly(event.tool_call_id.to_s, event.partial_result)
        when "tool_execution_end" then called(event.tool_call_id.to_s, event.result, event.is_error == true)
        when "auto_retry_start"
          @retrying = true
          notice(Modes::Print.retry_line(event))
        when "auto_retry_end" then @retrying = false
        end
        changed
      end

      # Takes one event of the terminal.
      def handle(event)
        case event[:type]
        when :key then key(event[:key], event[:modifiers]) unless event[:kind] == :release
        when :paste then @input.insert(TUI.clean(event[:text].gsub(/\r\n?/, "\n"))) unless @question
        end
        changed
      end

      def notice(text, kind = :note)
        @transcript.said(kind, "#{TUI.clean(text)}\n")
        changed
      end

      # Puts a question of a plugin on the screen and waits for the answer,
      # which no answer refuses.
      def ask(question, call)
        answer = Thread::Queue.new
        @question = Question.new(question, call, answer)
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

      def draw(terminal)
        terminal.draw(synchronized: true) { |frame| render(frame) }
      end

      private

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def changed
        return if @dirty

        @dirty = true
        @wake << true
      end

      def quit(status) = @quit << status

      def drive(screen, input, signals, prompts, notices, first_run)
        Sync do |task|
          tasks = [] #: Array[Async::Task]
          begin
            screen.open
            notices.show_in(self)
            introduce(screen, first_run)
            @task = task
            tasks = [task.async { watched { read(input) } }, task.async { watched { paint(screen) } },
                     task.async { watched { hear(signals) } }]
            start(prompts) unless prompts.empty?
            changed
            @quit.pop
          ensure
            stop_run(task)
            tasks.each(&:stop)
            screen.close
          end
        end
      end

      # An error anywhere ends the screen, and is raised once the terminal is
      # restored.
      def watched
        yield
      rescue StandardError => error
        @failure ||= error
        quit(1)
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
          # A resize makes nothing readable, so the wait has a limit.
          ready = input.wait_readable(0.1)
          taken = 0
          while screen.open? && Ratatui::Events.poll(0)
            handle(Ratatui::Events.read)
            taken += 1
          end
          # A terminal that is gone stays readable.
          sleep(0.01) if ready && taken.zero?
        end
      end

      def paint(screen)
        loop do
          @wake.pop
          pause = @drawn + FRAME_SECONDS - now
          sleep(pause) if pause.positive?
          @dirty = false
          draw(screen)
          @drawn = now
        end
      end

      def hear(signals)
        screen = @screen or return
        # Read without the reactor's own reads, which warn about IO::Buffer.
        while signals.wait_readable
          signals.read_nonblock(256).each_line(chomp: true) do |name|
            case name
            when "TSTP" then screen.suspend
            when "CONT" then screen.reopen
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

      def key(name, modifiers)
        return reply(name, modifiers) if @question

        action = Input::KEYS[[name, modifiers]]
        if action then perform(action)
        elsif name.is_a?(String) && (modifiers - [:shift]).empty? then @input.insert(TUI.clean(name))
        end
      end

      # Only y approves; Enter and everything typed do not.
      def reply(name, modifiers)
        question = @question or return
        case [name, modifiers]
        when ["y", Input::NONE] then question.answer << true
        when ["n", Input::NONE], ["c", Input::CTRL] then question.answer << false
        when [:esc, Input::NONE] then @cancel&.abort!
        end
      end

      def perform(action)
        case action
        when :submit then submit
        when :interrupt then @cancel&.abort! if @running
        when :clear then clear
        when :exit then @input.empty? ? quit(0) : @input.delete_right
        when :external_editor then edit
        when :suspend then @screen&.suspend
        else @input.public_send(action)
        end
      end

      # As in Pi, Ctrl+C clears the line, and twice in a row quits.
      def clear
        at = now
        return quit(0) if at - @cleared < QUIT_TWICE_SECONDS

        @cleared = at
        @input.clear
      end

      def edit
        screen = @screen or return
        text, failed = screen.edit(@input.text)
        text ? @input.replace(TUI.clean(text)) : notice(failed.to_s, :error)
      end

      # Sends the line, or during a run queues it to steer, as in Pi.
      def submit
        text = @input.text
        agent = @agent
        return if text.strip.empty? || !agent

        @input.clear
        return start([[LLM::Text.new(text)]]) unless @running

        @steering << text
        agent.steer(LLM::UserMessage.new(content: [LLM::Text.new(text)]))
      end

      def start(contents)
        task = @task or return
        @running = true
        cancel = @cancel = Agent::Cancel.new
        @run = task.async { watched { converse(contents, cancel) } }
      end

      # Sends each of +contents+ in turn, and what was queued meanwhile.
      def converse(contents, cancel)
        agent = @agent or return
        session = @session or return
        while (content = contents.shift)
          size = agent.messages.size
          Modes::Print.ask(agent, session, content, signal: cancel) do |event|
            receive(event)
            breathe
          end
          unsent = agent.unqueue.map do |message|
            message.content #: Array[LLM::Text | LLM::Image]
          end
          verdict = agent.verdict
          if cancel.aborted? || verdict&.stops?
            unsent.unshift(content) if agent.messages.size == size
            give_back(unsent + contents)
            contents.clear
            stopped(cancel, verdict)
          else
            contents.unshift(*unsent)
          end
        end
      ensure
        @running = false
        @steering.clear
        changed
      end

      def stopped(cancel, verdict)
        if cancel.aborted? then notice("Operation aborted", :error)
        elsif verdict && verdict.kind == :limit then notice(verdict.reason, :error)
        end
      end

      # What was not sent goes back to the input box, before what is there.
      def give_back(contents)
        texts = contents.map { |content| words(content) } #: Array[String]
        texts << @input.text
        @input.replace(texts.reject(&:empty?).join("\n\n"))
        left_behind(contents)
      end

      # The input box cannot hold an image until task 14, so those of what was
      # not sent are said to be left behind.
      def left_behind(contents)
        count = contents.sum { |content| content.is_a?(String) ? 0 : content.count { |block| block.is_a?(LLM::Image) } }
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
        @cancel&.abort!
        task.with_timeout(2) { run.wait }
      rescue Async::TimeoutError
        run&.stop
      end

      def started(message)
        @parts = {}
        return unless message.is_a?(LLM::UserMessage)

        @user = message
        text = words(message.content)
        @transcript.said(:user, "#{text}\n")
        at = @steering.index(text)
        @steering.delete_at(at) if at
      end

      def ended(message)
        case message
        when LLM::UserMessage then started(message) unless message.equal?(@user)
        when LLM::AssistantMessage
          said(message)
          @parts = {}
          @status.add(message.usage)
          outcome(message)
        end
      end

      def said(message)
        return unless message.is_a?(LLM::AssistantMessage)

        message.content.each_with_index do |block, place|
          case block
          when LLM::Text then part(place, :assistant).update(block.text)
          when LLM::Thinking then part(place, :thinking).update(block.thinking)
          end
        end
      end

      def part(place, kind) = @parts[place] ||= @transcript.said(kind)

      def outcome(message)
        case message.stop_reason
        when "error" then notice("Error: #{message.error_message || "the request failed"}", :error)
        when "length" then notice(Agent::Controller::TRUNCATED, :error)
        end
      end

      def calling(id, name, arguments)
        @busy[id] = name
        @tools[id] = @transcript.tool(name, arguments || {})
      end

      def partly(id, result)
        @tools[id]&.show(result) if result
      end

      def called(id, result, failed)
        @busy.delete(id)
        tool = @tools.delete(id)
        tool.finish(result, failed) if tool && result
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
      end

      def recall(message)
        message.content.each { |block| calling(block.id, block.name, block.arguments) if block.is_a?(LLM::ToolCall) }
        notice("Operation aborted", :error) if message.stop_reason == "aborted"
      end

      def render(frame)
        area = frame.area
        width = area.width
        height = area.height
        # A terminal may report no size at all, as one does while it closes.
        return if width.zero? || height.zero?

        @status.activity = activity
        frame.render_widget(@status.line(width), Ratatui::Rect.new(0, height - 1, width, 1))
        bottom = box(frame, width, height - 1)
        queued = @steering.map { |text| Cells.line([[Cells.fit(" Steering: #{text.tr("\n", " ")}", width), :dim]]) }
        rows = @transcript.visible(width, Cells.at_least(bottom - queued.size, 0)) + queued
        rows.last(bottom).each_with_index { |row, y| frame.render_widget(row, Ratatui::Rect.new(0, y, width, 1)) }
      end

      # Draws the input box, or the question that waits, above row +under+ and
      # returns its first row.
      def box(frame, width, under)
        ruled = under >= 3
        room = under - (ruled ? 2 : 0)
        lines, cursor = @question ? [question_rows(width, room), nil] : input_rows(width, under)
        lines = lines.last(Cells.at_least(room, 0))
        top = under - lines.size - (ruled ? 2 : 0)
        first = top + (ruled ? 1 : 0)
        if ruled
          rule = Cells.line([["─" * width, :dim]])
          [top, under - 1].each { |y| frame.render_widget(rule, Ratatui::Rect.new(0, y, width, 1)) }
        end
        lines.each_with_index { |line, row| frame.render_widget(line, Ratatui::Rect.new(0, first + row, width, 1)) }
        frame.set_cursor_position(cursor[0], first + cursor[1]) if cursor && !lines.empty?
        Cells.at_least(top, 0)
      end

      # The rows of the input box around the cursor, and where it is in them.
      def input_rows(width, under)
        rows, (column, row) = @input.rows(width)
        most = (under / 3).clamp(1, 8)
        first = Cells.at_least(row.to_i - most + 1, 0)
        shown = rows[first, most].to_a.map { |text| Cells.line([[text, :text]]) }
        [shown, [column.to_i, row.to_i - first]]
      end

      def question_rows(width, room)
        question = @question or return []
        hint = Cells.line([[Cells.fit("y = yes, n = no, esc = cancel the run", width), :note]])
        each = Cells.at_least((room - 1) / 2, 1)
        arguments = "#{question.call.name} #{JSON.generate(question.call.arguments)}"
        shortened("? #{question.text}", width, each.clamp(1, 4), :tool) +
          shortened("  #{arguments}", width, (room - 1 - each).clamp(1, 4), :output) + [hint]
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

      def activity
        return "waiting for your answer" if @question
        return "retrying (esc to cancel)" if @retrying
        return "#{@busy.values.uniq.join(", ")} (esc to interrupt)" unless @busy.empty?

        "Working (esc to interrupt)" if @running
      end
    end
  end
end
