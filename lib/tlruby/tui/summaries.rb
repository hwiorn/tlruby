# frozen_string_literal: true

module TLRuby
  module TUI
    # The summaries of the conversation on the screen: /compact, and what is
    # shown while one is made and after it.
    class App
      SUMMARY_LATER = "The conversation will be summarized after this run"
      NOTHING_TO_SUMMARIZE = "Nothing to summarize: the conversation is too short, or it was just summarized"
      PICKAXE_FRAMES = ["⛏  ◇", "⛏↗ ◇", "─⛏◈", "⛏✦ ◆"].freeze
      PICKAXE_INTERVAL = 0.18
      EXTRACTED_FRAMES = ["⛏✦ ◆", " ✦◆✦", "  ◆ ", " ✦◆✦"].freeze
      EXTRACT_SECONDS = 2.0
      PROGRESS_BAR_WIDTH = 10

      def compacting_progress(elapsed)
        clamped = elapsed.negative? ? 0.0 : elapsed.to_f
        ((1.0 - Math.exp(-clamped / 12.0)) * 95.0).round.clamp(0, 95)
      end

      def compacting_bar(percent, width: PROGRESS_BAR_WIDTH)
        filled = (percent * width / 100.0).round.clamp(0, width)
        "#{"█" * filled}#{"░" * (width - filled)}"
      end

      def compacting_phrase(elapsed)
        idx = ((elapsed.negative? ? 0.0 : elapsed) / PICKAXE_INTERVAL).floor % PICKAXE_FRAMES.size
        pct = compacting_progress(elapsed)
        "#{PICKAXE_FRAMES.fetch(idx)} Compacting context [#{compacting_bar(pct)}] #{pct}%"
      end

      def ruby_extracted_phrase(elapsed)
        idx = ((elapsed.negative? ? 0.0 : elapsed) / 0.25).floor % EXTRACTED_FRAMES.size
        label = @ruby_extracted_label
        tail = label && !label.empty? ? " · #{label}" : ""
        "#{EXTRACTED_FRAMES.fetch(idx)} Ruby extracted!#{tail}"
      end

      def compaction_due
        at = now
        if @summarizing
          return @drawn + PICKAXE_INTERVAL
        end
        started = @ruby_extracted_at
        if started && (at - started) < EXTRACT_SECONDS
          return @drawn + 0.25
        end
        nil
      end
      SUMMARY_DROPPED = "The summary that was asked for was not made"

      # /compact: at once, or after the run that is going on.
      def compact(instructions)
        return unless @agent && sendable?

        @summary_asked = [instructions]
        return notice(SUMMARY_LATER) if @running

        start([])
      end

      private

      # A run that ends without having made the summary leaves none asked for.
      def drop_summary
        return unless @summary_asked

        @summary_asked = nil
        notice(SUMMARY_DROPPED, :error)
      end

      # What converse sends next, after a summary that was asked for.
      def upcoming(cancel)
        summarize_asked(cancel) while @summary_asked
        @waiting.next_lined || next_follow_up
      end

      # What was typed meanwhile is sent after the summary, or goes back to the
      # input box when it was cancelled.
      def summarize_asked(cancel)
        instructions = @summary_asked&.first
        @summary_asked = nil
        agent = @agent or return
        attempt(passing: Session::Error) { @pending_shell.flush }
        @taking = true
        attempt(passing: Session::Error) do
          made = agent.compact(instructions, signal: cancel) { |event| receive(event) }
          notice(NOTHING_TO_SUMMARIZE) unless made
          notice(made.error.to_s) if made && made.status == :skipped
        end
        @taking = false
        # A usage limit that was not waited out would stop what comes next too.
        stop = agent.summary_stop
        return @waiting.line_after(agent) unless stop || cancel.aborted?

        @halted = true
        notice(stop.reason, :error) if stop && !cancel.aborted?
        give_back(@waiting.take_all(agent))
      end

      def compact_rule(label)
        width = (@size ? @size.first : 80).clamp(24, 160)
        text = " #{label} "
        fill = Cells.at_least(width - Cells.of(text) - 2, 16)
        left = fill / 2
        right = fill - left
        "#{"─" * left}#{text}#{"─" * right}"
      end

      def summarizing(event)
        event = event #: Agent::CompactionEvent
        started = event.type == "compaction_start"
        @summarizing = started
        if started
          @compacting_since = now
          @ruby_extracted_at = nil
          @ruby_extracted_label = nil
          notice(compact_rule("⛏  ◇ Compacting context…"), :dim)
          changed
          return
        end
        @compacting_since = nil
        summary = event.summary
        unless summary
          changed
          return
        end
        @compaction_failed = event.failed? if event.type == "compaction_end"
        if event.type == "compaction_end" && !event.failed?
          @ruby_extracted_at = now
          @ruby_extracted_label = extract_compaction_summary_label(event)
        end
        @status.add(summary.usage)
        line = event.line
        notice(compact_rule(line), event.failed? ? :error : :note) if line
        changed
      end

      def extract_compaction_summary_label(event)
        details = event.summary&.entry&.fetch("details", nil)
        before = event.summary&.entry&.fetch("tokensBefore", nil)
        after = details.is_a?(Hash) ? details["tokensAfter"] : nil
        return "#{before}→#{after}" if before && after

        nil
      end

      # Where a summary replaced what is above, when a session is shown again.
      def summarized_note(entry)
        before = entry["tokensBefore"]
        after = entry.dig("details", "tokensAfter")
        headline = if before && after
                     "◆ Context distilled · #{before} → #{after} tokens"
                   elsif before
                     "◆ Context distilled · about #{before} tokens before"
                   else
                     "◆ Context distilled"
                   end
        notice(compact_rule(headline))
        text = entry["summary"].to_s.strip
        return if text.empty?

        preview = text.lines(chomp: true).map(&:strip).reject(&:empty?).first(3).join(" / ")
        @transcript.said(:dim, "  #{Cells.fit(preview, 140)}\n") unless preview.empty?
      end
    end
  end
end
