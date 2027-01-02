# frozen_string_literal: true

require "rbconfig"
require_relative "../git_state"
require_relative "../note"
require_relative "../session/git_branch"
require_relative "../session/store"

module TLRuby
  module Agent
    # The one place that decides what tlruby itself says to the model: the notes
    # that go with the next request, and the advice under a failed call. Each
    # has the event that calls for it, its text, and a rule against saying it
    # twice. The to-do list's own notices are the guard's.
    class Notes
      # Event: a run begins with a message of the user's. Again only when the
      # date or the branch is another.
      FACTS = "Session facts."
      # Event: messages of the user's are taken along while work is open. Again
      # only when what it says has changed, or the run before was interrupted.
      WORK = "Work is open"
      SORT = [
        "Sort each new message, then act:",
        "- new wish: add it with todo and finish old and new",
        "- question: answer it, then go on",
        "- change of direction: update or cancel items and drop the old way",
        "- stop or wait: stop at once, send the list with \"paused\", say in one line where things stand",
        "If unsure whether to stop, stop and ask."
      ].freeze
      SORT_UNLISTED = [
        "Sort each new message, then act:",
        "- new wish: write a list with the work in hand and the wish, and finish both",
        "- question: answer it, then go on",
        "- change of direction: follow it and drop the old way",
        "- stop or wait: stop at once and say in one line where things stand",
        "If unsure whether to stop, stop and ask."
      ].freeze
      TAKE_UP = "Go on only if a new message asks for it: first send the list with todo without \"paused\". " \
                "Otherwise answer and stay paused, keeping \"paused\" in every todo call."
      # Event: the run before was interrupted. Said once, within the note of
      # open work where there is one.
      INTERRUPTED_TOO = "The last run was interrupted: a command or edit may have run only partly, and an " \
                        "unfinished reply is not shown. Check before relying on either."
      INTERRUPTED = "The user interrupted the last run. A command or edit may have run only partly, and an " \
                    "unfinished reply is not shown. Check the current state first. Do what the new message asks; " \
                    "take up the old task only if it says so."
      ORPHAN_MARKER = "did not finish before restart"
      STALE_MARKER = "Reconcile it now with the todo tool:"
      STALE = ->(count, minutes = nil) do
        span = minutes && minutes >= 1 ? " (#{minutes}m unchanged)" : ""
        "This to-do list has not been updated for #{count} user prompts#{span} " \
          "(it may be stale from an earlier run or session). " \
          "#{STALE_MARKER} mark finished items completed, " \
          "drop obsolete items as cancelled, or update the active item before continuing."
      end
      # Event: a second edit of a file failed with no read of it in between.
      # Once until it is read or an edit of it goes through.
      REREAD = "This edit has failed twice. Read the part to change again and copy oldText from what read shows."
      # Event: a command ran into its timeout.
      SLOW = "Do not run it again unchanged: give it a longer timeout, or start it in the background with its " \
             "output in a file and read that file."
      TIMED_OUT = /Command timed out after [\d.]+ seconds(?:\. The shell exited [^\n]*)?\z/
      SYSTEMS = { "linux" => "Linux", "darwin" => "macOS" }.freeze

      # +todo+ is the guard of the to-do list. Without +session+ nothing is said
      # of the session, neither its facts nor how its last run ended.
      def initialize(pipeline:, todo: nil, session: nil, clock: -> { Time.now }, children: nil)
        @pipeline = pipeline
        @todo = todo
        @session = session
        @clock = clock
        @children = children
        @last_stale_remind_at = nil #: Time?
        start_run
      end

      SOURCE = %r{(?:\.(?:rb|rbs|ru|rake|py|go|rs|js|jsx|mjs|cjs|ts|tsx|java|kt|swift|c|cc|cpp|h|hpp|cs|
                       php|pl|sh|bash|zsh|lua|ex|exs|scala|vue|svelte|html|css|scss|sql)|
                  (?:^|/)(?:Rakefile|Gemfile|Makefile|Dockerfile))\z}ix

      def start_run
        @unchecked = @refused = @reminded = false
        @warned = [] #: Array[String]
      end

      def refused
        @refused = true
      end

      # A command in the same batch as an edit may have seen the previous file.
      def observe(results)
        changed = results.any? { |r| r.work.to_s.match?(SOURCE) }
        @unchecked = false if results.any? { |r| r.work == :checked }
        @unchecked = true if changed
      end

      def verification(reply)
        return unless @unchecked && !@reminded && !@refused
        return if @todo&.board&.list&.paused || reply.stop_reason != "stop" || TodoGuard.asked?(reply)

        @reminded = true
        Note.about("Verify the latest code changes with a suitable check, or report explicitly what you have not verified.")
      end

      # Only attach to a request that was already going to be made.
      def budget(limits, spent, elapsed)
        tokens = limits.tokens
        seconds = limits.seconds
        near = [] #: Array[String]
        near << "token" if tokens && spent.total * 5 >= tokens * 4
        near << "time" if seconds && elapsed * 1.25 >= seconds
        fresh = near - @warned
        return if fresh.empty?

        @warned.concat(fresh)
        Note.about(*fresh.map { |kind| "You have used at least 80% of the #{kind} budget." },
                   "Finish the current step and report remaining work. Do not start more work.")
      end

      # What goes before the messages +prompts+ that a run begins with, after
      # what +messages+ already hold. The repository is read on a thread of its
      # own: the run goes on drawing, and no scheduler has Ruby warn of
      # IO::Buffer on the user's screen.
      def before(prompts, messages)
        session = @session
        return [] unless session && prompts.any? { |message| users?(message) }

        said = last_under(messages, "#{FACTS}\n")
        [Thread.new { facts(session, said) }.value].compact
      end

      # What goes with the next request after a summary: the facts, when it
      # took them from +messages+. Read on a thread of its own, as in #before.
      def again(messages)
        session = @session
        return unless session && !last_under(messages, "#{FACTS}\n")

        Thread.new { facts(session, nil) }.value
      end

      # What goes behind +said+, the messages a request takes along, after what
      # +messages+ already hold. +midway+ is that they were typed into the run.
      def behind(said, messages, midway:)
        return unless said.any? { |message| users?(message) }

        interrupted = interrupted?
        list = offered_list
        return (Note.about(INTERRUPTED) if interrupted) unless list && (midway || !list.open.empty?)

        lines = work(list)
        branch = @session&.branch
        stale_prompts = (branch ? TLRuby::Todo.prompts_since_update(branch) : nil) || 0
        now_time = @clock.call
        updated_at = branch ? TLRuby::Todo.last_update_time(branch) : nil
        age_seconds = updated_at ? [now_time - updated_at, 0.0].max.to_f : 0.0
        stale = !midway && !interrupted && !waiting_on_children? && !list.open.empty? && !list.paused &&
                stale_prompts >= TLRuby::Todo::STALE_AFTER_PROMPTS
        previous = last_under(messages, WORK)
        already_warned_stale = previous&.include?(STALE_MARKER)
        last_reminded = @last_stale_remind_at || (branch ? last_stale_note_time(branch) : nil)
        due_periodic = already_warned_stale &&
                       age_seconds >= TLRuby::Todo::STALE_REMIND_INTERVAL &&
                       (!last_reminded || (now_time - last_reminded) >= TLRuby::Todo::STALE_REMIND_INTERVAL)
        should_warn_stale = stale && (!already_warned_stale || due_periodic)
        minutes = (age_seconds / 60).floor if age_seconds >= 60
        lines += [STALE.call(stale_prompts, minutes)] if should_warn_stale
        empty_orphans = [] #: Array[String]
        orphans = (!midway && branch) ? orphaned_subagents(branch) : empty_orphans
        orphan_note = if !orphans.empty? && !last_under(messages, ORPHAN_MARKER)
                        word = orphans.size == 1 ? "subagent" : "subagents"
                        "#{orphans.size} background #{word} #{ORPHAN_MARKER} " \
                          "(#{orphans.first(3).join(", ")}). " \
                          "Verify whether their work is still needed and re-run or clean up as appropriate."
                      end
        lines << orphan_note if orphan_note
        lines += [INTERRUPTED_TOO] if interrupted
        note = Note.about(*lines)
        return nil if !interrupted && !orphan_note && !due_periodic && previous == note.content
        return nil if !interrupted && !orphan_note && stale && already_warned_stale && !due_periodic

        @last_stale_remind_at = now_time if should_warn_stale
        note
      end

      # Returns assignments of subagents started in +branch+ with no matching end
      # event (orphaned by a previous session exit/restart).
      def orphaned_subagents(branch)
        started = {} #: Hash[String, String]
        ended = {} #: Hash[String, bool]
        branch.each do |entry|
          next unless entry["type"] == "custom" && entry["customType"] == Session::Store::SUBAGENT_EVENT

          data = entry["data"]
          next unless data.is_a?(Hash)

          id = data["id"].to_s
          next if id.empty?

          case data["action"].to_s
          when "start" then started[id] = data["assignment"].to_s.strip
          when "end" then ended[id] = true
          end
        end
        started.reject { |id, _| ended[id] }.values.map { |a| a.empty? ? "subagent" : a }
      end

      def waiting_on_children?
        source = @children
        return false unless source

        # Empty placeholder rows returned when subagent tray exposes no rows.
        empty_rows = [] #: Array[untyped]
        rows = source.respond_to?(:rows) ? source.rows : empty_rows
        rows.any? { |row| row.state == :running || row.state == :queued }
      rescue StandardError
        false
      end

      def last_stale_note_time(branch)
        entry = branch.reverse_each.find do |one|
          next false unless one["type"] == "message"

          content = one.dig("message", "content")
          content.is_a?(String) && content.include?(STALE_MARKER)
        end
        raw = entry && entry["timestamp"]
        return nil unless raw.is_a?(String) && !raw.empty?

        Time.parse(raw)
      rescue ArgumentError
        nil
      end

      # What goes under the result of +call+, nil for most.
      def advice(call, result, messages)
        return unless result.is_error

        said = case call.name
               when "bash" then SLOW if printed(result).match?(TIMED_OUT)
               when "edit" then REREAD if failed_edits(path_of(call.arguments), messages) == 1
               end
        Note.wrap(said) if said
      end

      private

      # A message the user typed: a hook's and the program's own are none.
      def users?(message) = message.instance_of?(LLM::UserMessage)

      def offered_list
        todo = @todo
        todo.board.list if todo && @pipeline.tools.any? { |tool| tool.name == "todo" }
      end

      def printed(result) = result.content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join

      def work(list)
        open = TLRuby::Todo.lines(list.open, most: TLRuby::Todo::NAMED).map { |line| "- #{line}" }
        return ["#{WORK}, but the list is paused (#{list.paused}):", *open, TAKE_UP] if list.paused
        return ["#{WORK}, and the to-do list is empty.", *SORT_UNLISTED] if open.empty?

        ["#{WORK}. The to-do list:", *open, *SORT]
      end

      def interrupted?
        verdict = @session&.branch&.reverse_each&.find do |entry|
          entry["type"] == "custom" && entry["customType"] == Session::Store::VERDICT
        end
        verdict&.dig("data", "verdict") == "cancelled"
      end

      def last_under(messages, heading)
        opening = "<#{Note::TAG}>\n#{heading}"
        messages.reverse_each do |message|
          content = message.content if message.is_a?(LLM::UserMessage)
          return content if content.is_a?(String) && content.start_with?(opening)
        end
        nil
      end

      # +said+ is the last note of the facts that the model still has.
      def facts(session, said)
        date = @clock.call.strftime("%Y-%m-%d (%A)")
        cwd = session.cwd || Dir.pwd
        head = Session::GitBranch.of(cwd)
        return if said && said_already?(said, date, head)

        answered = session.branch.any? do |entry|
          entry["type"] == "message" && entry.dig("message", "role") == "assistant"
        end
        lines = [FACTS, "Date: #{date}. System: #{system_name}."]
        lines.concat(git_lines(cwd, head, !answered)) if head
        Note.about(*lines)
      end

      def said_already?(content, date, head)
        content.include?("\nDate: #{date}. ") && content[/^Git branch: (.*)$/, 1] == head
      end

      # Changed files are the user's for certain only before the first reply.
      def git_lines(cwd, head, untouched)
        count = GitState.new(cwd).changed_files if untouched
        lines = ["Git branch: #{head}"]
        return lines unless count&.positive?

        lines << "Files already changed: #{count}. They are the user's work: do not revert or commit them unasked."
      end

      def system_name
        host = RbConfig::CONFIG.fetch("host_os")
        SYSTEMS.find { |prefix, _| host.start_with?(prefix) }&.last || host
      end

      # The edits of +path+ that failed since it was last read or changed.
      def failed_edits(path, messages)
        calls = {} #: Hash[String, [String, String?]]
        messages.reduce(0) do |failed, message|
          case message
          when LLM::AssistantMessage
            message.content.each do |block|
              calls[block.id] = [block.name, path_of(block.arguments)] if block.is_a?(LLM::ToolCall)
            end
            failed
          when LLM::ToolResultMessage
            name, of = calls[message.tool_call_id]
            next failed unless path && of == path
            next 0 if !message.is_error && %w[read edit write].include?(name)

            message.is_error && name == "edit" ? failed + 1 : failed
          else failed
          end
        end
      end

      def path_of(arguments)
        path = arguments["path"] || arguments["file_path"]
        File.expand_path(path, @session&.cwd || Dir.pwd) if path.is_a?(String) && !path.empty?
      end
    end
  end
end
