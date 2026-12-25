# frozen_string_literal: true

module TLRuby
  module TUI
    # The summaries of the conversation on the screen: /compact, and what is
    # shown while one is made and after it.
    class App
      SUMMARY_LATER = "The conversation will be summarized after this run"
      NOTHING_TO_SUMMARIZE = "Nothing to summarize: the conversation is too short, or it was just summarized"

      # /compact: at once, or after the run that is going on.
      def compact(instructions)
        return unless @agent

        @summary_asked = [instructions]
        return notice(SUMMARY_LATER) if @running

        start([])
      end

      private

      # What converse sends next, after a summary that was asked for.
      def upcoming(contents, cancel)
        summarize_asked(contents, cancel) while @summary_asked
        contents.shift || next_follow_up
      end

      # What was typed meanwhile is sent after the summary, or goes back to the
      # input box when it was cancelled.
      def summarize_asked(contents, cancel)
        instructions = @summary_asked&.first
        @summary_asked = nil
        agent = @agent or return
        attempt { @pending_shell.flush }
        attempt do
          made = agent.compact(instructions, signal: cancel) { |event| receive(event) }
          notice(NOTHING_TO_SUMMARIZE) unless made
          notice(made.error.to_s) if made && made.status == :skipped
        end
        waiting = agent.unqueue.map do |message|
          message.content #: Array[LLM::Text | LLM::Image]
        end
        # A usage limit that was not waited out would stop what comes next too.
        stop = agent.summary_stop
        return contents.concat(waiting) unless stop || cancel.aborted?

        notice(stop.reason, :error) if stop && !cancel.aborted?
        give_back(waiting + contents + @follow_ups.shift(@follow_ups.size))
        contents.clear
      end

      def summarizing(event)
        event = event #: Agent::CompactionEvent
        @summarizing = event.type == "compaction_start"
        summary = event.summary or return
        @status.add(summary.usage)
        line = event.line
        notice(line, event.failed? ? :error : :note) if line
      end

      # Where a summary replaced what is above, when a session is shown again.
      def summarized_note(entry)
        notice("Summarized the conversation here, about #{entry["tokensBefore"]} tokens before")
      end
    end
  end
end
