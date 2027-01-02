# frozen_string_literal: true

require_relative "effect_slots"
require_relative "parts"
require_relative "runs"
require_relative "slots"
require_relative "tool_shown"
require_relative "windows"

module TLRuby
  module TUI
    # Where the screen takes in what plugins put into the registry: places,
    # replaced parts and effects. With nothing registered every method here
    # gives back what the screen shows of itself.
    class App
      # The rows a place under a tool result or the banner may take.
      ROWS_MOST = 5
      # The narrowest screen with room for a side panel beside the conversation,
      # and the cells the panel may take.
      SIDE_FROM = 60
      SIDE = (20..40)

      # /hooks: what is hooked, to be looked at.
      def open_hooks
        return notice(HooksWindow::NONE) unless @registry

        log = @reporter&.log
        window = HooksWindow.new(hooks: registry.hooks, log: log ? log.shown_path : "no error log",
                                 show: ->(title, text) { open_popup(title, text) })
        choose(window) { |_hook| nil }
      end

      # Tells the hooks of /name.
      def session_named(name) = events&.fire("session_info_changed") { { name: name } }

      # The mark of a tool call, +built+ as [stone, space, word].
      def plugin_marker(built, state, at:, began:, ended:, tool:)
        effects = registry.effects
        return built unless effects.any?(:tool_icon) || effects.any?(:tool_result)

        scene = EffectSlots::Scene.new(at: at, state: state, began: began, ended: ended, tool: tool,
                                       width: built.fetch(2).width)
        stone = effects.any?(:tool_icon) ? drawn(:tool_icon, scene.with(width: 1)) : built.take(1)
        word = effects.any?(:tool_result) ? drawn(:tool_result, scene) : built.drop(2)
        [*stone, built.fetch(1), *word]
      end

      # The rows plugins put under the result of +tool+.
      def plugin_rows_under(tool)
        placed(:tool_result, width: @size.fetch(0), room: ROWS_MOST, tool: tool)
      end

      # The banner as an effect draws it, or nil for the built-in one.
      def plugin_banner(**seen)
        effects = registry.effects
        return unless effects.any?(:banner)

        effects.draw(:banner, @motion, EffectSlots::Scene.new(**seen)).map { |row| Runs.line(row) }
      end

      # The rows plugins put under the banner.
      def plugin_banner_rows(width) = placed(:banner, width: width, room: ROWS_MOST).map { |row| Runs.line(row) }

      private

      def events = @registry && registry.pi

      # Whether a hook said to leave the session as it is, which is then told.
      def switch_cancelled?(reason, target = nil)
        cancelled_by_hook?("session_before_switch") { { reason: reason, target_session_file: target }.compact }
      end

      def fork_cancelled?(id)
        cancelled_by_hook?("session_before_fork") { { entry_id: id, position: "before" } }
      end

      def tree_cancelled?(id, current)
        cancelled_by_hook?("session_before_tree") do
          { preparation: { target_id: id, old_leaf_id: current, user_wants_summary: false } }
        end
      end

      def cancelled_by_hook?(name, &fields)
        cancelled = events&.cancelled?(name, &fields) || false
        notice("A plugin hook kept the session as it is") if cancelled
        cancelled
      end

      def tell_moved(leaf, current)
        events&.fire("session_tree") { { new_leaf_id: leaf, old_leaf_id: current } }
      end

      def tell_leaving(reason, target)
        events&.fire("session_shutdown") { { reason: reason, target_session_file: target }.compact }
      end

      def tell_arrived(reason, previous, session: nil)
        events&.fire("session_start") do
          {
            reason: reason,
            previous_session_file: previous,
            session_id: session&.id,
            session_path: session&.path
          }.compact
        end
      end

      # A run is over with nothing left to send.
      def tell_settled(cancel)
        events&.fire("agent_settled") { { aborted: cancel.aborted? } }
      end

      # What a hook of user_bash answered +line+ with, or nil to run it.
      def hooked_execution(line, cancel)
        heard = events
        return unless heard

        result = Hooks.interrupted_by(cancel) { heard.user_bash(line.command, line.excluded, @cwd) }
        return unless result

        ShellLine::Execution.new(command: line.command, output: Hooks.masked(result.fetch(:output)),
                                 exit_code: result[:exit_code], cancelled: false, truncated: false,
                                 full_output_path: nil, full_output_error: nil, timestamp: LLM.now_ms,
                                 excluded: line.excluded)
      rescue Hooks::Refused => error
        raise ShellLine::Error, error.message
      end

      # What the hooks make of a message about to be sent, or nil when one took
      # it. +behavior+ is how it joins a run that goes on, nil for none.
      def hooked_content(content, behavior)
        heard = events
        return content unless heard && heard.heard?("input")

        text = words(content)
        images = content.grep(LLM::Image) #: Array[LLM::Image]
        said, kept = heard.input(text, images, streaming_behavior: behavior)
        marked = @waiting.unmark(content)
        return unless said

        made = said == text && kept == images ? content : [LLM::Text.new(said), *kept.to_a]
        @waiting.mark(made, marked) if marked
        made
      end

      # Draws a frame; what is to be noted meanwhile is noted after it, as a
      # part that fails while it is drawn is.
      def holding_notices
        @held_notices = [] #: Array[[String, Symbol]]?
        yield
      ensure
        held = @held_notices.to_a
        @held_notices = nil
        held.each { |text, kind| notice(text, kind) }
      end

      # The registry, for the methods that are asked for only where there is one.
      def registry = @registry #: Registry

      def plug_in
        @turns = 0
        @size = [80, 24] #: [Integer, Integer]
        @held_notices = nil
        return unless @registry

        @effects.plugins = self
        registry.slots.on_change { changed }
      end

      # When an entry of a place wants to be drawn again.
      def plugged_due = @registry && registry.slots.due(@shown)

      # What entries may read of the run.
      def plugin_state
        used = @status.used
        since = @activity&.since if @running
        Slots::State.new(model: @status.named, cwd: @cwd.dup.freeze, thinking: @status.level.to_s, running: @running,
                         tools: @busy.values.uniq.freeze, turns: @turns, seconds: since ? (now - since).floor.to_f : 0.0,
                         tokens_in: used.input, tokens_out: used.output)
      end

      def placed(place, width:, room:, tool: nil)
        return Runs::EMPTY unless @registry && registry.slots.any?(place) && width.positive? && room.positive?

        registry.slots.draw(place, plugin_state, width: width, room: room, now: now, tool: tool)
      end

      # +lead+, the spans of what is running, with the status items after them.
      def with_status_items(width, lead)
        return lead unless @registry && registry.slots.any?(:status_items)

        taken = lead.empty? ? 0 : lead.sum(&:width) + 2
        row = placed(:status_items, width: @status.room(width) - taken - 3, room: 1).first
        return lead unless row

        [*lead, *(lead.empty? ? [] : [Ratatui::Span.raw("  ")]), *spans(row)]
      end

      # The status row, as a plugin's part draws it where one stands in.
      def status_line(width, lead)
        return @status.line(width, lead) unless @registry && registry.parts.replaced?(:status_line)

        led = lead.map do |span|
          run = [span.content, span.style || :text] #: Runs::run
          run.freeze
        end
        given = Parts::StatusGiven.new(width: width, height: 1, screen_height: @size.fetch(1), lead: led.freeze,
                                       **@status.shown)
        Runs.line(registry.parts.draw(:status_line, given).rows.first || Runs::EMPTY)
      end

      # The rows under the status row.
      def rows_below(width, height)
        return EMPTY_LINES if height < 5

        rows = placed(:below_input, width: width, room: (height / 6).clamp(1, ROWS_MOST))
        rows.empty? ? EMPTY_LINES : rows.map { |row| Runs.line(row) }
      end

      EMPTY_LINES = (
        [] #: Array[Ratatui::Line]
      ).freeze

      # Draws the rows above the input box, which end at row +bottom+: those
      # for notices over those of above_input. Returns how many they took.
      def draw_places(frame, width, bottom)
        room = bottom > 1 ? (bottom / 3).clamp(1, bottom) : 0
        above = placed(:above_input, width: width, room: room)
        rows = [*placed(:notices, width: width, room: room - above.size), *above]
        rows.each_with_index do |row, y|
          frame.render_widget(Runs.line(row), Ratatui::Rect.new(0, bottom - rows.size + y, width, 1))
        end
        rows.size
      end

      # Draws the side panel beside the first +height+ rows. Returns the cells
      # left for the conversation.
      def draw_side(frame, width, height)
        return width if width < SIDE_FROM

        panel = (width / 3).clamp(SIDE.min.to_i, SIDE.max.to_i)
        rows = placed(:side_panel, width: panel, room: height)
        return width if rows.empty?

        rows.each_with_index do |row, y|
          frame.render_widget(Runs.line(row), Ratatui::Rect.new(width - panel, y, panel, 1))
        end
        width - panel - 1
      end

      # The rows of the conversation as a plugin's part draws them, or nil for
      # the built-in part, which also keeps the screen while words are looked
      # for.
      def replaced_conversation(width, height, at)
        return unless @registry && registry.parts.replaced?(:conversation) && !@conversation.searching?

        given = Parts::ConversationGiven.new(**@conversation.given(width, height, at: at))
        registry.parts.draw(:conversation, given).rows
      end

      # Whether a plugin's input box stands in: never for a question or a list.
      def box_replaced? = !!@registry && !@question && !@window && registry.parts.replaced?(:input_box)

      def box_given(width, height)
        @editor.resize(width, height + 1)
        rows, cursor = @editor.window((height / 3).clamp(1, 8))
        written = rows.map do |text|
          run = [text.dup.freeze, :text] #: Runs::run
          [run.freeze].freeze
        end
        Parts::InputGiven.new(width: width, height: height, rows: written.freeze, cursor: (cursor || [0, 0]).dup.freeze,
                              text: @editor.text.dup.freeze)
      end

      # Draws a plugin's input box above row +under+, with the suggestions
      # under it, and returns its first row.
      def draw_replaced_box(frame, width, under)
        below = suggestion_rows(width, Cells.at_least(under - 3, 0))
        drawn = registry.parts.draw(:input_box, box_given(width, under - below.size))
        top = under - below.size - drawn.rows.size
        [*drawn.rows.map { |row| Runs.line(row) }, *below].each_with_index do |line, row|
          frame.render_widget(line, Ratatui::Rect.new(0, top + row, width, 1))
        end
        cursor = drawn.cursor
        Inline.cursor(frame, cursor[0], top + cursor[1]) if cursor && !drawn.rows.empty? && !popup
        Cells.at_least(top, 0)
      end

      # Whether a plugin's input box took the key. Esc and Ctrl+C are never
      # given to it.
      def key_taken?(name, modifiers)
        return false unless box_replaced?

        width, height = @size
        answer = registry.parts.press(name, modifiers, box_given(width, height),
                                      actions: @keys.actions(name, modifiers), question: false)
        return false if answer == :pass
        return true if answer == :handled

        kind, text = answer
        @editor.replace(text.to_s)
        submit if kind == :submit
        true
      end

      # The icon, the words and what goes with them, of work that goes on.
      def activity_spans(activity, at, icon, timed: true)
        effects = @registry && registry.effects
        unless effects && activity.phase == :working &&
               (effects.any?(:status_words) || effects.any?(:status_icon))
          return @effects.frame(activity, at: at, icon: icon, timed: timed)
        end

        seen = EffectSlots::Scene.new(at: at, state: activity.phase, began: activity.since, text: activity.phrase)
        head = icon ? [*status_icon(activity, at, seen), Ratatui::Span.raw(" ")] : [] #: Array[Ratatui::Span]
        # Plugin words appear immediately, so the key never waits for a fade.
        if effects.any?(:status_words)
          activity = activity.with(late: false) if activity.late
          words = drawn(:status_words, seen)
        else
          words = @effects.phrase(activity, at)
        end
        [*head, *words, *@effects.note(activity, at, timed)]
      end

      # A replaced status row may leave out what is running, and with it the key
      # that stops it: +lead+ then stands on a row of its own above +rows+.
      def with_key(lead, rows)
        key = @activity&.key
        return rows unless key && @registry && registry.parts.replaced?(:status_line)
        return rows if rows.any? { |row| row.spans.map(&:content).join.include?(key) }

        [Ratatui::Line.new([Ratatui::Span.raw(" "), *lead]), *rows]
      end

      def status_icon(activity, at, seen)
        return drawn(:status_icon, seen) if registry.effects.any?(:status_icon)

        @effects.icon(activity, at)
      end

      # The styles of the newest characters of the answer.
      def glow_styles(at)
        effects = @registry && registry.effects
        return @effects.glow(@glow, at: at) unless effects && effects.any?(:streaming_text)

        effects.draw(:streaming_text, @motion, EffectSlots::Scene.new(at: at, arrivals: @glow))
      end

      def drawn(point, scene) = spans(registry.effects.draw(point, @motion, scene))

      def spans(row) = Runs.line(row.map { |text, style| [text, style || :text] }).spans
    end
  end
end
