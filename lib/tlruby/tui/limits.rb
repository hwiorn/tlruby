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

      # A view of another session fills the screen: nothing of the row shows.
      def countdown_due = (@shown + COUNTDOWN_SECONDS if (@limit_until || @retrying) && !session_view)

      # Takes the time left to the status row. The words change in place: a
      # count that faded over at every second would flicker.
      def count_down
        activity = @activity or return
        return unless @limit_until || @retrying

        _, phrase = doing
        return if @question || !phrase || activity.phrase == phrase

        @activity = Effects::Activity.new(phase: activity.phase, phrase: phrase, key: activity.key,
                                          since: activity.since, changed: activity.changed, before: activity.before)
      end

      # Asks whether the session goes on, when it stopped for its provider or an
      # error; +prompts+, the messages of the command line, are sent after the
      # answer. No is the first choice, so a key typed ahead sends nothing.
      def offer_to_go_on(prompts = [])
        pause = found_pause or return send_first(prompts)
        choices = [Picker::Item.new(value: false, title: "No", key: "n"),
                   Picker::Item.new(value: true, title: "Yes", key: "y")]
        choose(Picker.question(pause.question, choices), left: -> { send_first(prompts) }) do |yes|
          next go_on_from(pause, prompts) if yes

          give_up
          send_first(prompts)
        end
      end

      # The pause the session is to be asked about, nil when it is not.
      def found_pause
        session = @session
        return if !session || @running || @window || @reading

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
