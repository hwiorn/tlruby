# frozen_string_literal: true

require_relative "../agent/doom_loop"
require_relative "child_ruby"
require_relative "transcript"

module TLRuby
  module TUI
    # Claude Code-style bottom subagent strip & inline session switcher (no
    # overlay). Selecting a subagent switches the main conversation viewport
    # inline to that subagent's live session log while keeping the prompt input
    # box live for steering messages and updating the footer's model & context.
    class SubagentTray
      MAX_VISIBLE = 5
      REFRESH = 0.25
      STALE_AFTER_SECONDS = 180
      HEALTH_CHECK_INTERVAL = 15.0
      AUTO_DISMISS_AFTER_SECONDS = 300

      Entry = Data.define(:id, :assignment, :state, :model, :thinking, :elapsed, :tokens, :status, :ticket_id, :lines)

      # @dynamic viewing_id
      attr_reader :viewing_id

      def initialize(children: nil)
        @children_source = children
        # Heterogeneous tool status record fields.
        @tool_records = {} #: Hash[String, Hash[Symbol, untyped]]
        @tool_order = [] #: Array[String]
        @sent_messages = Hash.new { |h, k| h[k] = [] } #: Hash[String, Array[String]]
        @dismissed = {} #: Hash[String, bool]
        @last_activity_check_at = nil #: Float?
        @focused = false
        @viewing_id = nil #: String?
        @view_scroll = 0 # lines scrolled up from bottom of inline subagent view
        @selected = 0
        @scroll = 0
        @rows_epoch = 0 #: Integer
        @last_rows_key = nil #: [Integer, bool, bool, String?, Integer, Integer, Integer, Integer, Integer]?
        @last_rows = nil #: Array[Ratatui::Line]?
      end

      def focused? = @focused

      def viewing? = !@viewing_id.nil?

      # Forgets the rows made in the colours of another theme.
      def restyle
        @last_rows_key = nil
      end

      def clear
        @rows_epoch += 1
        @last_rows_key = nil
        @last_rows = nil
        @tool_records.clear
        @tool_order.clear
        @sent_messages.clear
        @dismissed.clear
        @last_activity_check_at = nil #: Float?
        @focused = false
        @viewing_id = nil
        @view_scroll = 0
        @selected = 0
        @scroll = 0
      end

      def record_start(id, arguments, at: nil)
        @rows_epoch += 1
        # Tool call arguments may hold arbitrary JSON values.
        args = arguments.is_a?(Hash) ? arguments : {} #: Hash[String, untyped]
        assignment = ChildRuby.sanitize(args["assignment"].to_s)
        assignment = "subagent" if assignment.empty?
        @tool_order << id unless @tool_records.key?(id)
        now_at = at || Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @tool_records[id] = {
          id: id,
          assignment: assignment,
          model: args["model"].is_a?(String) ? args["model"] : nil,
          thinking: args["thinking"].is_a?(String) ? args["thinking"] : nil,
          state: :running,
          started_at: now_at,
          last_activity_at: now_at,
          ended_at: nil,
          status: "Running",
          lines: ["Assignment: #{assignment}"]
        }
      end

      def record_partial(id, result, at: nil)
        rec = @tool_records[id] or return
        @rows_epoch += 1
        rec[:last_activity_at] = at || Process.clock_gettime(Process::CLOCK_MONOTONIC)
        text = extract_result_text(result)
        return if text.empty?

        rec[:lines] = ["Assignment: #{rec[:assignment]}", "", *text.lines(chomp: true)]
      end

      def record_end(id, result, failed, at: nil)
        rec = @tool_records[id] or return
        @rows_epoch += 1
        rec[:state] = failed ? :failed : :completed
        rec[:ended_at] = at || Process.clock_gettime(Process::CLOCK_MONOTONIC)
        rec[:status] = failed ? "Failed" : "Done"
        text = extract_result_text(result)
        return if text.empty?

        rec[:lines] = ["Assignment: #{rec[:assignment]}", "", *text.lines(chomp: true)]
      end

      # Replays a persisted `tlruby.subagent` custom session entry so the bottom
      # subagent tray and inline session logs survive session resume.
      def replay_event(data)
        return unless data.is_a?(Hash)

        id = data["id"].to_s
        return if id.empty?

        case data["action"].to_s
        when "start"
          record_start(id, { "assignment" => data["assignment"], "model" => data["model"],
                             "thinking" => data["thinking"] })
        when "end"
          record_start(id, { "assignment" => data["assignment"], "model" => data["model"],
                             "thinking" => data["thinking"] }) unless @tool_records.key?(id)
          rec = @tool_records[id] or return
          failed = data["state"].to_s == "failed"
          rec[:state] = failed ? :failed : :completed
          rec[:ended_at] = rec[:started_at]
          rec[:status] = failed ? "Failed" : "Done"
          text = data["text"].to_s
          rec[:lines] = ["Assignment: #{rec[:assignment]}", "", *text.lines(chomp: true)] unless text.empty?
        when "steer"
          text = data["text"].to_s.strip
          (@sent_messages[id] ||= []) << text unless text.empty?
        end
      end

      # Marks any replayed subagent entries still in :running/:queued as failed
      # (interrupted by restart) so they never linger as zombie spinners and can
      # be cleared with `c`. Returns the list of orphaned assignments.
      def settle_replayed_orphans!
        orphaned = [] #: Array[String]
        @tool_order.each do |id|
          rec = @tool_records[id]
          next unless rec && (rec[:state] == :running || rec[:state] == :queued)

          rec[:state] = :failed
          rec[:ended_at] = rec[:started_at]
          rec[:status] = "Did not finish (restarted)"
          orphaned << rec[:assignment].to_s
        end
        orphaned
      end

      def entries(at: nil)
        now = at || Process.clock_gettime(Process::CLOCK_MONOTONIC)
        list = [] #: Array[Entry]
        seen_assignments = {} #: Hash[String, bool]

        children = @children_source&.call
        if children && children.respond_to?(:rows)
          children.rows.each do |row|
            next if @dismissed[row.ticket_id]

            assignment = ChildRuby.sanitize(row.assignment.to_s)
            assignment = row.ticket_id if assignment.empty?
            seen_assignments[assignment] = true
            journal = children.respond_to?(:journal_entries) ? children.journal_entries(row.ticket_id) : [] #: Array[Session::record]
            latest = journal.last
            status = latest && !latest["inFlightCommand"].to_s.empty? ? "Running: #{latest["inFlightCommand"]}" : nil
            status ||= row.reason.to_s unless row.reason.to_s.empty?
            status ||= state_label(row.state)
            list << Entry.new(
              id: row.ticket_id,
              assignment: assignment,
              state: row.state,
              model: row.effective_model,
              thinking: row.respond_to?(:thinking) ? row.thinking : nil,
              elapsed: row.elapsed.to_f,
              tokens: row.tokens.to_i,
              status: ChildRuby.sanitize(status),
              ticket_id: row.ticket_id,
              lines: format_journal_lines(row, journal) + sent_log_lines(row.ticket_id)
            )
          end
        end

        @tool_order.each do |id|
          next if @dismissed[id]

          rec = @tool_records[id]
          next unless rec

          next if seen_assignments[rec[:assignment]]

          ended = rec[:ended_at] || now
          elapsed = [ended - rec[:started_at], 0.0].max
          status = rec[:status].to_s
          if rec[:state] == :running || rec[:state] == :queued
            idle = [now - (rec[:last_activity_at] || rec[:started_at]), 0.0].max.to_f
            joined = rec[:lines].join("\n")
            if Agent::DoomLoop.repeated?(joined)
              status = "Doom-loop"
            elsif idle >= STALE_AFTER_SECONDS
              status = "Stale (#{(idle / 60).floor}m idle)"
            end
          end
          list << Entry.new(
            id: id,
            assignment: rec[:assignment],
            state: rec[:state],
            model: rec[:model],
            thinking: rec[:thinking],
            elapsed: elapsed,
            tokens: 0,
            status: status,
            ticket_id: nil,
            lines: rec[:lines] + sent_log_lines(id)
          )
        end

        clamp_selection(list.size)
        list
      end

      def active_entries(at: nil)
        entries(at: at).select { |e| e.state == :running || e.state == :queued }
      end

      def any? = !entries.empty?

      def find(id, at: nil)
        entries(at: at).find { |e| e.id == id }
      end

      def viewing_entry(at: nil)
        id = @viewing_id or return

        find(id, at: at)
      end

      # Enters inline session view for +id+ and returns focus to the prompt box
      # so the user can type messages directly to this subagent.
      MAIN_ID = "__main__"
      MAIN_ENTRY = Entry.new(
        id: MAIN_ID,
        assignment: "Main",
        state: :completed,
        model: nil,
        thinking: nil,
        elapsed: 0.0,
        tokens: 0,
        status: "return to main session",
        ticket_id: nil,
        lines: []
      )

      def open_session(id)
        @rows_epoch += 1
        if id == MAIN_ID
          leave_session!
          return true
        end

        entry = find(id) or return false
        @viewing_id = entry.id
        @view_scroll = 0
        @focused = false
        true
      end

      def leave_session!
        @rows_epoch += 1
        was = !@viewing_id.nil?
        @viewing_id = nil
        @view_scroll = 0
        @selected = 0 if was
        @focused = false if was
        was
      end

      def scroll_session(delta)
        return false unless @viewing_id

        @view_scroll = [@view_scroll + delta, 0].max || 0
        true
      end

      def scroll_session_bottom
        @view_scroll = 0
      end

      # Routes a prompt message typed while viewing a subagent inline.
      def send_message(text)
        id = @viewing_id or return false
        entry = find(id) or return false
        clean = text.to_s.strip
        return false if clean.empty?

        (@sent_messages[id] ||= []) << clean
        @view_scroll = 0
        children = @children_source&.call
        if entry.ticket_id && children && children.respond_to?(:steer)
          begin
            children.steer(entry.ticket_id, clean)
          rescue StandardError
            # Completed or unsteerable ticket: still recorded in the inline log.
          end
        end
        true
      end

      # Context summary string for the bottom status line while viewing a subagent.
      def status_context(entry, context_window: nil)
        return unless entry

        parts = [] #: Array[String]
        if entry.tokens.positive?
          tok = format_tokens(entry.tokens)
          if context_window && context_window.positive?
            pct = ((entry.tokens.to_f / context_window) * 100).round
            parts << "#{tok} (#{pct}% ctx)"
          else
            parts << tok
          end
        end
        parts << format_elapsed(entry.elapsed)
        parts.join(" · ")
      end

      # Periodically checks running/queued subagents for answer doom-loops and
      # staleness, auto-stopping any doom-looping subagent, and auto-dismisses
      # completed entries idle past AUTO_DISMISS_AFTER_SECONDS (unless viewed).
      # Returns { doom_loops: [...], stale: [...], dismissed: [...] }.
      def check_health!(at: nil)
        now = at || Process.clock_gettime(Process::CLOCK_MONOTONIC)
        doom_loops = [] #: Array[String]
        stale = [] #: Array[String]
        dismissed = [] #: Array[String]

        @tool_order.dup.each do |id|
          next if @dismissed[id]

          rec = @tool_records[id]
          next unless rec

          case rec[:state]
          when :running, :queued
            answer_text = rec[:lines].drop(1).join("\n")
            if Agent::DoomLoop.repeated?(answer_text)
              stop(id)
              rec[:state] = :failed
              rec[:ended_at] = now
              rec[:status] = "Doom-loop (auto-stopped)"
              doom_loops << rec[:assignment].to_s
            elsif (now - (rec[:last_activity_at] || rec[:started_at])) >= STALE_AFTER_SECONDS
              idle_m = ((now - (rec[:last_activity_at] || rec[:started_at])) / 60).floor
              rec[:status] = "Stale (#{idle_m}m idle)"
              stale << rec[:assignment].to_s
            end
          when :completed, :failed
            next if id == @viewing_id
            next unless rec[:ended_at] && (now - rec[:ended_at]) >= AUTO_DISMISS_AFTER_SECONDS

            if dismiss(id)
              dismissed << rec[:assignment].to_s
            end
          end
        end

        @last_activity_check_at = now
        { doom_loops: doom_loops, stale: stale, dismissed: dismissed }
      end

      def due(now)
        entry = viewing_entry(at: now)
        return now + REFRESH if entry && (entry.state == :running || entry.state == :queued)

        has_active = @tool_records.any? { |id, rec| !@dismissed[id] && (rec[:state] == :running || rec[:state] == :queued) }
        return unless has_active

        last = @last_activity_check_at
        check_health!(at: now) if last.nil? || (now - last) >= HEALTH_CHECK_INTERVAL
        (@last_activity_check_at || now) + HEALTH_CHECK_INTERVAL
      end

      def focus!
        list = entries
        return false if list.empty?

        @rows_epoch += 1
        @focused = true
        clamp_selection(list.size)
        true
      end

      def blur!
        @rows_epoch += 1
        was = @focused
        @focused = false
        was
      end

      # Moves selection by +delta+. Returns :blur if moving up past row 0.
      def move(delta)
        items = selectable_items(entries)
        return :blur if items.empty?

        if delta.negative? && @selected <= 0
          @focused = false
          return :blur
        end

        @selected = (@selected + delta).clamp(0, items.size - 1)
        clamp_selection(items.size)
        :moved
      end

      def selected_entry
        items = selectable_items(entries)
        return if items.empty?

        items[@selected.clamp(0, items.size - 1)]
      end

      def select_visible_row(offset)
        items = selectable_items(entries)
        return if items.empty?

        idx = @scroll + offset
        return unless idx >= 0 && idx < items.size

        @selected = idx
        items[idx]
      end

      def stop(id)
        return false if id == MAIN_ID

        children = @children_source&.call
        return false unless children && children.respond_to?(:stop)

        children.stop(id)
      rescue StandardError
        false
      end

      # Dismisses (closes) a subagent entry from the tray. If it is still
      # running, attempts to stop it first.
      def dismiss(id)
        return false if id.nil? || id == MAIN_ID

        entry = find(id)
        return false unless entry

        @rows_epoch += 1

        stop(id) if entry.state == :running || entry.state == :queued
        @dismissed[id] = true
        @tool_records.delete(id)
        @tool_order.delete(id)
        @sent_messages.delete(id)
        leave_session! if @viewing_id == id
        clamp_selection(selectable_items(entries).size)
        true
      end

      # Dismisses every completed or failed (stale) subagent entry at once.
      def dismiss_completed
        done_ids = entries.reject { |e| e.state == :running || e.state == :queued }.map(&:id)
        done_ids.each { |id| dismiss(id) }
        done_ids.size
      end

      # Inline conversation rows for the currently viewed subagent (replaces
      # the main conversation viewport cleanly without any overlay).
      def session_rows(width, height, at: nil, effects_enabled: true)
        entry = viewing_entry(at: at)
        return [] unless entry && height.positive?

        ruby = ChildRuby.new(effects_enabled: effects_enabled)
        glyph = ruby.frame(state: entry.state, elapsed: entry.elapsed).glyph
        meta = [state_label(entry.state)]
        meta << entry.model if entry.model && !entry.model.empty?
        meta << format_elapsed(entry.elapsed)
        meta << format_tokens(entry.tokens) if entry.tokens.positive?

        header = Cells.fit_runs([
          [" #{glyph} ", state_role(entry.state)],
          [Cells.fit(entry.assignment, Cells.at_least(width - 42, 16)), :ruby_strong],
          [" · #{meta.join(" · ")} · esc main", :dim]
        ], width)
        rule = [["─" * width, :dim]]

        body_height = Cells.at_least(height - 2, 0)
        if body_height.zero?
          top = [header, rule] #: Array[Array[Cells::run]]
          return top.first(height)
        end

        wrapped = [] #: Array[Array[Cells::run]]
        inner = Cells.at_least(width - 2, 1)
        entry.lines.each do |raw|
          role = line_role(raw)
          Cells.wrap([[raw, role]], inner).each do |wrow|
            wrapped << [[" ", :text], *wrow]
          end
        end
        wrapped << [[" ", :text], ["(waiting for output…)", :dim]] if wrapped.empty?

        max_scroll = Cells.at_least(wrapped.size - body_height, 0)
        @view_scroll = @view_scroll.clamp(0, max_scroll)
        end_idx = wrapped.size - @view_scroll
        start_idx = Cells.at_least(end_idx - body_height, 0)
        visible = wrapped[start_idx...end_idx] || []
        [header, rule, *visible] #: Array[Array[Cells::run]]
      end

      # Renders the expanded list while focused or viewing a subagent inline,
      # and collapses to the compact 1-line strip when back in the main session.
      def rows(width, at: nil, effects_enabled: true)
        if @children_source.nil?
          return [] if @tool_order.empty?

          step = effects_enabled && at ? (at / 0.35).floor : 0
          sec = at ? at.to_i : 0
          key = [width, effects_enabled, @focused, @viewing_id, @selected, @scroll, sec, step, @rows_epoch] #: [Integer, bool, bool, String?, Integer, Integer, Integer, Integer, Integer]
          cached = @last_rows
          return cached if cached && @last_rows_key == key

          list = entries(at: at)
          built = if list.empty?
                    [] #: Array[Ratatui::Line]
                  elsif @focused || viewing?
                    expanded_rows(list, width, effects_enabled)
                  else
                    compact_rows(list, width, effects_enabled)
                  end
          @last_rows_key = key
          return @last_rows = built.freeze
        end

        list = entries(at: at)
        return [] if list.empty?

        (@focused || viewing?) ? expanded_rows(list, width, effects_enabled) : compact_rows(list, width, effects_enabled)
      end

      private

      def line_role(raw)
        return :accent_strong if raw.start_with?("› ")
        return :muted if raw.start_with?("Assignment:", "  files:")
        return :warning if raw.include?("reason:") || raw.start_with?("[") && raw.include?("failed")
        return :ruby_strong if raw.start_with?("[")

        :body
      end

      def sent_log_lines(id)
        msgs = @sent_messages[id] || []
        return [] if msgs.empty?

        ["", *msgs.map { |m| "› #{m}" }]
      end

      def clamp_selection(size)
        if size.zero?
          @selected = @scroll = 0
          @focused = false
          return
        end
        @selected = @selected.clamp(0, size - 1)
        @scroll = @selected if @selected < @scroll
        @scroll = @selected - MAX_VISIBLE + 1 if @selected >= @scroll + MAX_VISIBLE
        @scroll = @scroll.clamp(0, [size - MAX_VISIBLE, 0].max || 0)
      end

      def compact_rows(list, width, effects_enabled)
        ruby = ChildRuby.new(effects_enabled: effects_enabled)
        running = list.count { |e| e.state == :running || e.state == :queued }
        lead_glyph = running.positive? ? "◈" : "◆"
        lead_role = running.positive? ? :ruby_strong : :added
        count_word = list.size == 1 ? "1 subagent" : "#{list.size} subagents"

        runs = [[" ", :text], ["#{lead_glyph} #{count_word}", lead_role]] #: Array[Cells::run]
        list.first(3).each do |entry|
          frame = ruby.frame(state: entry.state, elapsed: entry.elapsed)
          active_view = entry.id == @viewing_id
          runs << [" · ", :dim]
          runs << ["#{frame.glyph} ", state_role(entry.state)]
          runs << [Cells.fit(entry.assignment, 24), active_view ? :selected : (entry.state == :running ? :body : :muted)]
        end
        runs << [" · +#{list.size - 3}", :dim] if list.size > 3
        hint = viewing? ? " · esc main · ↓ switch" : " · ↓ inspect"
        runs << [hint, :dim]
        [Cells.line(Cells.fit_runs(runs, width))]
      end

      def selectable_items(list)
        viewing? && !list.empty? ? [MAIN_ENTRY, *list] : list
      end

      def expanded_rows(list, width, effects_enabled)
        ruby = ChildRuby.new(effects_enabled: effects_enabled)
        selectable = selectable_items(list)
        title = " ◆ Subagents · #{list.size} #{list.size == 1 ? "gem" : "gems"} "
        hint = if viewing?
                 " ↑/↓ switch · d close · c clear done · esc main "
               else
                 " ↑/↓ select · enter view · d close · c clear done · esc back "
               end
        fill = Cells.at_least(width - Cells.of(title) - Cells.of(hint), 1)
        header = Cells.line(Cells.fit_runs([[title, :ruby_strong], ["─" * fill, :dim], [hint, :dim]], width))

        visible = selectable[@scroll, MAX_VISIBLE] || []
        items = visible.each_with_index.map do |entry, offset|
          chosen = @focused && (@scroll + offset) == @selected
          is_main = entry.id == MAIN_ID
          viewing = entry.id == @viewing_id
          prefix = chosen ? " → " : (viewing ? " ◆ " : "   ")
          name_role = chosen ? :selected : (viewing || is_main ? :ruby_strong : :body)
          if is_main
            runs = [
              [prefix, chosen ? :selected : :dim],
              ["◆", :ruby_strong],
              [" Main", name_role],
              [" · #{entry.status}", :dim]
            ] #: Array[Cells::run]
          else
            frame = ruby.frame(state: entry.state, elapsed: entry.elapsed)
            meta = [] #: Array[String]
            meta << entry.model if entry.model && !entry.model.empty?
            meta << format_elapsed(entry.elapsed)
            meta << format_tokens(entry.tokens) if entry.tokens.positive?
            meta << entry.status unless entry.status.empty?
            runs = [
              [prefix, chosen ? :selected : :dim],
              ["#{frame.glyph} ", state_role(entry.state)],
              [Cells.fit(entry.assignment, 32), name_role],
              [" · #{meta.join(" · ")}", :dim]
            ] #: Array[Cells::run]
          end
          Cells.line(Cells.fit_runs(runs, width))
        end
        [header, *items]
      end

      def format_journal_lines(row, journal)
        return ["Assignment: #{ChildRuby.sanitize(row.assignment.to_s)}", "", "(waiting for log entries…)"] if journal.empty?

        out = ["Assignment: #{ChildRuby.sanitize(row.assignment.to_s)}", ""]
        journal.each_with_index do |rec, idx|
          st = rec["state"].to_s
          parts = ["[#{idx + 1}] #{st}"]
          parts << "cmd: #{rec["inFlightCommand"]}" unless rec["inFlightCommand"].to_s.empty?
          parts << "reason: #{rec["reason"]}" unless rec["reason"].to_s.empty?
          out << parts.join(" · ")
          if rec["changedPaths"].is_a?(Array) && !rec["changedPaths"].empty?
            out << "  files: #{rec["changedPaths"].join(", ")}"
          end
          text = rec["text"].to_s.strip
          unless text.empty?
            text.lines(chomp: true).each { |line| out << "  #{line}" }
          end
        end
        out
      end

      def extract_result_text(result)
        return "" unless result

        if result.respond_to?(:content) && result.content.is_a?(Array)
          result.content.filter_map { |b| b.text if b.respond_to?(:text) }.join("\n")
        else
          result.to_s
        end
      end

      def state_label(state)
        case state
        when :queued, :pending then "Queued"
        when :running, :working then "Running"
        when :completed, :done, :verified then "Done"
        when :failed then "Failed"
        when :cancelled, :interrupted then "Stopped"
        else state.to_s.capitalize
        end
      end

      def state_role(state)
        case state
        when :running, :working then :ruby_strong
        when :completed, :done, :verified then :added
        when :failed, :cancelled, :interrupted then :warning
        else :muted
        end
      end

      def format_elapsed(seconds)
        secs = seconds.to_f
        secs < 60 ? "#{secs.round(1)}s" : "#{(secs / 60).floor}m#{(secs % 60).round}s"
      end

      def format_tokens(tokens)
        tokens >= 1000 ? "#{(tokens / 1000.0).round(1)}k tok" : "#{tokens} tok"
      end
    end
  end
end
