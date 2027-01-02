# frozen_string_literal: true

require_relative "../llm/limit"
require_relative "../session/paused"
require_relative "effects"
require_relative "picker"

module TLRuby
  module TUI
    # The part of App that shows a wait for a provider and asks whether a
    # session that stopped for one goes on.
    class App
      # How often the time left is drawn again.
      COUNTDOWN_SECONDS = 1.0

      # What /usage says of a usage limit that is waited out, or nil.
      def limit_notice
        at = @limit_until or return
        LLM::Pause.new(why: "usage_limit", message: "", resets_at: at).notice
      end

      private

      def waiting_for(event)
        case event.type
        when "auto_retry_start"
          @retrying = true
          @retried = event
          @retry_due = now + (event.delay_ms.to_i / 1000.0)
        when "auto_retry_end" then @retrying = false
        when "limit_wait_start"
          @retrying = false
          @limit_until = event.resets_at
        when "limit_wait_end" then @limit_until = nil
        end
      end

      # What the status row says of a wait, or nil when nothing is waited for.
      def waiting_row
        notice = limit_notice
        return [:working, notice, "esc to stop waiting"] if notice

        event = @retried
        return unless @retrying && event

        left = ((@retry_due - now) * 1000).ceil
        left = 0 if left.negative?
        words = LLM::Limit.retry_notice(event.attempt.to_i, event.max_attempts.to_i, left, event.error_message.to_s)
        [:working, words, "esc to cancel"]
      end

      # The spans of what is running, +used+ cells of the status row being taken,
      # and the rows that stand above that row.
      def running(width, at, used)
        activity = @activity or return [[], []]
        return keyed_spans(activity, at, width, used) if activity.key

        [[], activity_spans(activity, at, width >= ICON_COLUMNS)]
      end

      # A row whose key that stops it does not fit beside all its words gives
      # way: in a wait first the time taken, then the words before the time of
      # the reset; of a tool first what it works on. The key never does. Where no words fit beside it, it takes the
      # status row and the words stand above.
      def keyed_spans(activity, at, width, used)
        icon = width >= ICON_COLUMNS
        room = @status.room(width) - used
        # Fast path for the common case where there is only one phrase variant
        # and no transition animation is in progress: compute spans once.
        if activity.before.nil? && !activity.phrase.start_with?("Running ", "Usage limit reached. ")
          spans = activity_spans(activity, at, icon, timed: true)
          return [[], spans] if spans.sum(&:width) <= room
        end
        forms = wait_words(activity.phrase)
        said = forms.size == 1 && forms.first == activity.phrase ? [activity] : forms.map { |words| activity.with(phrase: words) }
        timed = said.find { |form| fits_spans?(form, at, icon, room, true) } if activity.phrase.start_with?("Running ")
        beside = timed || said.find { |form| fits_spans?(form, at, icon, room, false) }
        return [[], shown_spans(beside, at, icon, room)] if beside

        # The key stands in the status row then: words of another key on their
        # way out are not shown above it.
        alone = said.map { |form| form.with(key: nil, before: (form.before unless form.late)) }
        words = alone.find { |form| fits_spans?(form, at, icon, width - 1, false) } || alone.fetch(-1)
        above = Ratatui::Line.new([Ratatui::Span.raw(" "), *shown_spans(words, at, icon, width - 1)])
        [[above], [Ratatui::Span.styled(activity.key.to_s, STYLES.fetch(:dim))]]
      end

      def fits_spans?(form, at, icon, cells, timed)
        measured = form.before.nil? ? form : form.with(before: nil)
        activity_spans(measured, at, icon, timed: timed).sum(&:width) <= cells
      end

      def shown_spans(form, at, icon, cells)
        timed = fits_spans?(form, at, icon, cells, true)
        spans = activity_spans(form, at, icon, timed: timed)
        return spans if spans.sum(&:width) <= cells || form.before.nil?

        # The words on their way out are longer than these, and give way too.
        activity_spans(form.with(before: nil), at, icon, timed: timed)
      end

      # What the row of a wait may say, the fullest first.
      def wait_words(phrase)
        if phrase.start_with?("Running ") && phrase.include?(" · ")
          return [phrase, phrase.split(" · ", 2).first.to_s]
        end

        reset = phrase.delete_prefix("Usage limit reached. ")
        return [phrase] if reset == phrase

        [phrase, "Limit reached. #{reset}", reset, reset.sub(/ \(in [^)]*\)\z/, "")]
      end

      # A view of another session fills the screen: nothing of the row shows.
      def countdown_due
        return if session_view
        return @shown + COUNTDOWN_SECONDS if @limit_until || @retrying || !active_timers.empty?
      end

      # Takes the time left to the status row. The words change in place: a
      # count that faded over at every second would flicker.
      def count_down
        activity = @activity or return
        return unless @limit_until || @retrying

        _, phrase = doing
        return if @question || !phrase || activity.phrase == phrase

        @activity = activity.with(phrase: phrase)
      end

      # Asks whether the session goes on, when it stopped for its provider or an
      # error; +prompts+, the messages of the command line, are sent after the
      # answer. No is the first choice, so a key typed ahead sends nothing.
      def offer_to_go_on(prompts = [])
        owner = @live&.tasks
        timers = owner&.timers
        return offer_pause(prompts) unless owner && timers

        warning = timers.warning
        notice(warning, :error) if warning
        notice("20 unattended wakes reached. Send a message to continue.", :error) if timers.capped?
        pending = timers.pending
        return offer_pause(prompts) if pending.empty?

        lines = pending.map do |row|
          status = row.deadline <= Time.now ? "overdue" : "due"
          "##{row.number} #{status} #{row.deadline.iso8601} · #{Picker.line(row.task)}"
        end
        choices = [Picker::Item.new(value: false, title: "No"), Picker::Item.new(value: true, title: "Yes")]
        ask_popup("Resume saved timers?", lines.join("\n"), choices, safe: false) do |yes|
          next unless owner.timers.equal?(timers)

          timers.resume if yes
          offer_pause(prompts)
          owner.changed if yes
        end
      end

      def offer_pause(prompts)
        pause = found_pause or return send_first(prompts)
        choices = [Picker::Item.new(value: false, title: "No", key: "n"),
                   Picker::Item.new(value: true, title: "Yes", key: "y")]
        choose(Picker.question(pause.question, choices), left: -> { send_first(prompts) }) do |yes|
          next go_on_from(pause, prompts) if yes

          # What the command line said is sent, or comes back to the box, even
          # when giving up cannot be written.
          attempt { give_up }
          send_first(prompts)
        end
      end

      # The pause the session is to be asked about, nil when it is not. Without
      # a key it could not go on, so it is left to be asked about later.
      def found_pause
        session = @session
        live = @live
        return if !session || @running || @window || @reading || (live && !live.keyed?)

        Session::Paused.find(session, warnings: @warnings)
      end

      def send_first(prompts)
        send_prompts(prompts) unless prompts.empty?
      end

      def give_up
        session = @session or return
        Session::Paused.decline(session)
        notice("Not going on", :dim)
      end

      # Goes on from the stopped request: no message is added, and a call whose
      # outcome nobody knows is not run again. +prompts+ follow that run.
      def go_on_from(pause, prompts)
        live = @live or return
        session = @session or return
        Session::Paused.go_on(session)
        @agent = live.start.last
        send_prompts(prompts, first: [[]], not_before: pause.resets_at)
      end
    end
  end
end
