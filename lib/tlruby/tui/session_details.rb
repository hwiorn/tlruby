# frozen_string_literal: true

# The details of a saved session in the list of them, and its whole transcript,
# which takes its ideas from Codex's resume picker
# (codex-rs/tui/src/resume_picker.rs, Apache License 2.0). No code is taken.

require_relative "../llm/message"
require_relative "../session/details"
require_relative "../session/export"
require_relative "../session/search"
require_relative "../shell_line"
require_relative "../todo"
require_relative "../tools/pipeline"
require_relative "conversation"
require_relative "picker"

module TLRuby
  module TUI
    # What the window over the list of sessions says of one of them.
    module SessionDetails
      MARKS = { "user" => ">", "assistant" => "<", "bashExecution" => "" }.freeze

      def self.lines(report, now:, home:)
        lines = fields(report, now, home).filter_map do |label, value|
          "#{"#{label}:".ljust(9)} #{Picker.line(value)}" if value
        end
        lines.concat(talk(report.last))
      end

      def self.fields(report, now, home)
        [["Session", report.id], ["Name", report.name], ["Created", stamp(report.created, now)],
         ["Updated", stamp(report.used, now)], ["Folder", place(report, home)],
         ["Branch", report.branch || "not recorded"],
         ["Models", report.models.empty? ? "none" : report.models.join(", ")],
         ["Messages", report.messages.to_s], ["Cost", dollars(report.cost)],
         ["Branches", ("#{report.others.size + 1} · the last used one is shown" unless report.others.empty?)],
         ["Summarized", times(report.summaries)],
         ["Damaged", ("#{report.damaged} line#{"s" unless report.damaged == 1} skipped" if report.damaged.positive?)]]
      end

      def self.talk(said)
        return ["Nothing was said yet"] if said.empty?

        ["Last lines:", *said.map { |role, text| "#{MARKS.fetch(role)} #{Picker.line(text)}".strip }]
      end

      def self.stamp(time, now)
        return "unknown" unless time

        age = Session::List.age(time, now)
        "#{age == "now" ? "just now" : "#{age} ago"} · #{time.getlocal.strftime("%Y-%m-%d %H:%M")}"
      end

      # +path+ with the home folder written as ~.
      def self.folder(path, home)
        return path if home.to_s.empty? || !(path == home || path.start_with?("#{home}/"))

        "~#{path.delete_prefix(home.to_s)}"
      end

      def self.place(report, home)
        return "unknown" if report.cwd.empty?

        "#{folder(report.cwd, home)}#{" (no longer there)" if report.gone}"
      end

      def self.times(count)
        return if count.zero?

        count == 1 ? "once" : "#{count} times"
      end

      # As /usage says it: an unknown price is never counted as nothing.
      def self.dollars(tally)
        known = "$#{format("%.3f", tally.cost)}"
        return known unless tally.unpriced?

        tally.priced? ? "#{known} and an unknown cost" : "cost unknown"
      end

      private_class_method :fields, :talk, :stamp, :place, :times, :dollars

      # The details of one session as the window that shows them reads them: a
      # piece at a time, and again when the file changed.
      class Card
        CHANGED = "Changed on disk: read again"

        # @dynamic title
        attr_reader :title

        # +now+ tells the time and the block reads the session anew.
        def initialize(now:, home:, &read)
          @title = "Session"
          @now = now
          @home = home
          @read = read
          @details = read.call
          @changed = false
        end

        def busy? = !@details.done?

        def step = @details.step

        def text
          reread if @details.done? && @details.changed?
          return "Reading… #{@details.percent}%" if busy?

          report = @details.report or return Picker.line(@details.error.to_s)
          [*(CHANGED if @changed), *SessionDetails.lines(report, now: @now.call, home: @home)].join("\n")
        end

        private

        def reread
          @details = @read.call
          @changed = true
        end
      end
    end

    # The whole talk of one saved session, to be read: a conversation of its own,
    # which scrolls and searches as the one that is running does, filled from the
    # file in steps. Nothing is written and nothing of it reaches the run.
    class SessionView
      # Bytes of records put on the screen at one step.
      STEP = 64 * 1024
      LINES = { "tui.select.up" => :page_up, "tui.select.down" => :page_down }.freeze
      CHANGED = "Changed on disk: Esc, then open it again"

      # @dynamic conversation
      attr_reader :conversation

      def initialize(details, title, effects:, mouse:, keys: nil)
        @details = details
        @title = Picker.line(title)
        @conversation = Conversation.new(effects, mouse: mouse, whole: true, keys: keys)
        @transcript = @conversation.transcript
        # The place in the chain of the next record, and the calls still
        # without a result.
        @next = 0
        @calls = {} #: Hash[String, Transcript::Tool]
        # Takes the known keys out of what the file holds.
        @mask = Session::Export.mask
        @finished = false
        # What happened to the file, to be told.
        @trouble = nil #: String?
      end

      def busy? = !(@finished || @trouble || @details.error)

      # Reads or shows one piece more.
      def step
        return unless busy?
        return @details.step unless @details.done?

        report = @details.report or return
        introduce(report.others) if @next.zero?
        records, after = @details.records(@next, STEP)
        return @trouble = @details.gone? ? Session::Details::GONE : CHANGED unless records && after

        records.each { |record| show(@mask.call(record)) }
        @next = after
        finish if @next >= @details.chain.size
      end

      def key(actions, typed)
        check
        request = @conversation.key(actions, typed)
        return request if request

        line = actions.find { |action| LINES.key?(action) } or return
        @transcript.view.public_send(LINES.fetch(line), 1)
        Conversation::REDRAW
      end

      # The rows of the whole screen: the talk, how it stands and +hints+.
      def rows(width, height, hints)
        foot = height >= 4 ? [status(width), *hints] : Array.new
        room = height - foot.size
        said = @conversation.rows(width, room).map { |row| Cells.cut(row, 0...width) }
        said.fill([], said.size...room) + foot
      end

      private

      def check
        return unless @finished && @details.changed?

        @trouble = @details.gone? ? Session::Details::GONE : CHANGED
      end

      def status(width)
        others = @details.report&.others.to_a.size
        parts = ["Read only", @details.error || @trouble, ("Reading… #{percent}%" if busy?),
                 ("#{others} other branch#{"es" unless others == 1}" if others.positive?), @title]
        [[Cells.fit(" #{parts.compact.join(" · ")}", width), :note]]
      end

      # The first half is reading the file, the second showing the talk.
      def percent
        return @details.percent / 2 unless @details.done?

        total = @details.chain.size
        total.zero? ? 100 : 50 + (@next * 50 / total)
      end

      def introduce(others)
        return if others.empty?

        say(:note, ["Other branches, not shown here:", *others.map { |name| "  · #{name}" }].join("\n"))
      end

      def finish
        @calls.each_value { |tool| result(tool, "No result was saved for this call", true) }
        @calls.clear
        say(:dim, "Nothing was said in this session") if @transcript.mark.zero?
        @finished = true
      end

      def show(record)
        case record["type"]
        when "message" then message(record["message"])
        when "compaction"
          before = record["tokensBefore"]
          after = record.dig("details", "tokensAfter")
          detail = if before && after then " (#{before} → #{after} tokens)"
                   elsif before then " (#{before} tokens before)"
                   else ""
                   end
          summary("── ◆ Context distilled#{detail} ──", record["summary"])
        when "branch_summary" then summary("── Summary of another branch ──", record["summary"])
        when "custom_message" then noted(record)
        when "custom" then custom_entry(record)
        end
      end

      def custom_entry(record)
        data = record["data"]
        return unless data.is_a?(Hash)

        case record["customType"]
        when Session::Store::SUBAGENT_EVENT
          action = data["action"].to_s
          label = data["assignment"].to_s
          case action
          when "start" then say(:dim, "◈ Subagent started: #{label}")
          when "end" then say(:dim, "◆ Subagent #{data["state"]}: #{label}")
          when "steer" then say(:note, "› [subagent] #{data["text"]}")
          end
        when Session::Store::INTERRUPTED_EVENT
          say(:error, "✕ Interrupted · #{data["reason"] || "Operation aborted"}")
        end
      end

      # What the to-do list told the model is said as the running screen says it.
      def noted(record)
        content = record["content"]
        return say(:dim, "To-do: the model was told of the list") if TLRuby::Todo::Notice.notice?(content)
        return if TLRuby::Note.note?(content)

        say(:note, text(content)) unless record["display"] == false
      end

      def message(said)
        return unless said.is_a?(Hash)

        case said["role"]
        when "user" then say(:user, text(without_images(said["content"])))
        when "assistant" then reply(said)
        when "toolResult" then answered(said)
        when "bashExecution" then command(said)
        when "custom" then say(:note, text(said["content"]))
        when "branchSummary", "compactionSummary" then summary("── Summary ──", said["summary"])
        end
      end

      def summary(heading, text)
        say(:note, heading)
        say(:dim, text)
      end

      def say(kind, text)
        return unless text.is_a?(String) && !text.strip.empty?

        @transcript.said(kind, "#{text.scrub.chomp}\n")
      end

      # As in the conversation, a picture of the user's is told by its marker in
      # the text alone.
      def without_images(content)
        return content unless content.is_a?(Array)

        content.reject { |block| block.is_a?(Hash) && block["type"] == "image" }
      end

      # The text of a message's content, which is a string or blocks.
      def text(content)
        return content if content.is_a?(String)
        return "" unless content.is_a?(Array)

        parts = content.filter_map do |block|
          next unless block.is_a?(Hash)
          next "[image]" if block["type"] == "image"

          block["text"] if block["text"].is_a?(String)
        end
        parts.join("\n")
      end

      def reply(said)
        content = said["content"]
        blocks = content.is_a?(Array) ? content.grep(Hash) : [{ "type" => "text", "text" => content }]
        blocks.each do |block|
          case block["type"]
          when "text" then answer(block["text"])
          when "thinking" then say(:thinking, block["thinking"])
          when "toolCall" then call(block)
          end
        end
        case said["stopReason"]
        when "error" then say(:error, "Error: #{said["errorMessage"] || "the request failed"}")
        when "aborted" then say(:error, "Operation aborted")
        end
      end

      # Kept so that the last answer can be copied, as in the conversation.
      def answer(text)
        return unless text.is_a?(String) && !text.strip.empty?

        written = text.scrub.chomp
        @transcript.said(:assistant).update("#{written}\n")
        @transcript.finish_reply { written }
      end

      def call(block)
        name = block["name"]
        arguments = block["arguments"]
        tool = @transcript.tool(name.to_s, arguments.is_a?(Hash) ? arguments : {})
        @calls[block["id"].to_s] = tool
      end

      def answered(said)
        tool = @calls.delete(said["toolCallId"].to_s) || @transcript.tool(said["toolName"].to_s, {})
        result(tool, text(said["content"]), said["isError"] == true, said["details"] || {})
      end

      # A command the user ran with "!" in Pi.
      def command(said)
        execution = ShellLine::Execution.read(said) or return
        finished = execution.result
        @transcript.tool("bash", { "command" => execution.command }).finish(finished, finished.is_error)
      end

      def result(tool, text, failed, details = {})
        tool.finish(Tools::Result.new([LLM::Text.new(text.scrub)], details: details, is_error: failed), failed)
      end
    end

    # The list of saved sessions that /resume and -r open: which folders it
    # lists and in which order, and the transcript that is shown. It is state and
    # rows only. Keys come as the actions bound to them and the text they type;
    # reading is done by #step, one piece at a time. What is shown in a window
    # over the list, and what is asked of a session, it gives back to the app.
    class SessionBrowser
      LOADED_AT_ONCE = 50
      # The actions that move in the list or search it.
      MOVES = %w[tui.select.up tui.select.down tui.select.pageUp tui.select.pageDown tui.select.confirm
                 tui.select.cancel tui.editor.cursorLineStart tui.editor.cursorLineEnd
                 tui.editor.deleteCharBackward].freeze
      SIDEWAYS = %w[tui.editor.cursorLeft tui.editor.cursorRight].freeze
      CLOSING = %w[app.interrupt app.clear tui.select.cancel app.session.transcript].freeze
      SCOPES = ["This folder", "All folders"].freeze
      ORDERS = ["Last used", "Created"].freeze
      KEY_NAMES = { "up" => "↑", "down" => "↓", "left" => "←", "right" => "→", "escape" => "Esc",
                    "pageUp" => "PgUp", "pageDown" => "PgDn" }.freeze

      # A key asks to delete the session at +path+; +about+ says what it holds.
      Delete = Data.define(:path, :title, :about)
      # A key asks to name the session at +path+, whose name is +name+ now.
      Rename = Data.define(:path, :name)

      # @dynamic picker
      attr_reader :picker

      # +source+ gives the Session::List of every folder or of this one, in an
      # order, or nil where no sessions are kept. +current+ is the file of the
      # session in use. +free+ says whether a reply with no recorded cost was
      # free.
      # +woken+ is told of the list when pasted text leaves files to be read, so that
      # #step is called again; +slice+ is how long one step of a search reads.
      # With +leaves+, the key that leaves the program leaves from this list, so
      # its hint of delete names the other key.
      def initialize(source, effects:, keys:, current: nil, home: nil, clock: -> { Time.now }, free: nil, mouse: true,
                     woken: nil, slice: Session::Search::SLICE, leaves: false)
        @leaves = leaves
        @source = source
        @effects = effects
        @keys = keys
        @current = current
        @home = home
        @clock = clock
        @free = free
        @mouse = mouse
        @everywhere = false
        @order = :used
        # Which of the two the arrows change.
        @focus = :scope
        # The sessions read so far, by file, so that none is read twice.
        @known = {} #: Hash[String, Session::List::Info]
        @items = [] #: Array[Picker::Item]
        @woken = woken
        @finder = Session::Search::Finder.new(->(path) { @known.fetch(path) }, slice: slice,
                                              folder: ->(cwd) { SessionDetails.folder(cwd, @home) })
        # What was last said about the list, and whether the user chose a row.
        @said = "" #: String
        @moved = false
        @list = nil #: Session::List?
        # The file to choose again once it is listed.
        @wanted = nil #: String?
        @view = nil #: SessionView?
        @width = 80
        @height = 24
        @picker = Picker.new(side: :right, empty: "No sessions found", finder: @finder)
        relist
      end

      def selected = @picker.selected

      # Whether the transcript is shown, which takes the whole screen.
      def full? = !@view.nil?

      # Whether #step has something to do.
      def busy? = !@list.nil? || (@view&.busy? || false) || @finder.busy?

      # One piece of the reading that waits: what the user looks at comes first.
      def step
        view = @view
        if view&.busy? then view.step
        elsif @list then load
        else search
        end
      end

      # The search and the selection of the transcript, as of the conversation.
      def tick(now) = @view&.conversation&.tick(now) || false

      def due(now) = @view&.conversation&.due(now)

      def mouse(event, now) = @view&.conversation&.mouse(event, now)

      def copied(press, now, reason: nil) = @view&.conversation&.copied(press, now, reason: reason)

      # A key. :chosen and :cancelled as of a Picker, a Conversation::Request to
      # be carried out, the Card to show in a window, a Delete or a Rename that
      # is asked for, :handled, or nil for a key that is the program's.
      def key(actions, typed)
        return if actions.include?("app.suspend")

        outcome = @view ? read_key(actions, typed) : list_key(actions, typed)
        annotate
        outcome
      end

      # The session at +path+ is not there any more: the one after it is chosen,
      # or the one before it.
      def removed(path)
        listed = @picker.items.map(&:value)
        at = listed.index(path)
        beside = at && (listed[at + 1] || (listed[at - 1] if at.positive?))
        @items.reject! { |item| item.value == path }
        @known.delete(path)
        @picker.replace(@items)
        @picker.select(beside) if beside
        @moved = true
        annotate
      end

      # A session was given another name: the list is read again, and it stays
      # chosen.
      def renamed = relist

      # Says +text+ under the list.
      def say(text)
        @said = text
        annotate
      end

      # Whether what is typed is searched for: in the list, and in a transcript
      # while its search is open.
      def takes_text?
        view = @view
        !view || view.conversation.searching?
      end

      # Text that was pasted.
      def type(text)
        view = @view
        if view
          view.conversation.paste(text)
        else
          typed
          @picker.type(text)
        end
        annotate
        @woken&.call(self) if @finder.busy?
      end

      # Closes what is open over the list, and says whether something was.
      def back
        view = @view or return false
        @view = nil unless view.conversation.dismiss
        true
      end

      def resize(width, height)
        @width = width
        @height = height
      end

      def rows
        view = @view
        return view.rows(@width, @height, hints(view_keys, 1)) if view

        head = head_rows
        foot = @height >= 4 ? hints(list_keys, @height >= 8 ? 2 : 1) : Array.new
        @picker.detail = excerpt_rows
        @picker.resize(@width, @height - head.size - foot.size)
        [*head, *@picker.rows, *foot].first(@height)
      end

      # Where the cursor of the search line is, or nil.
      def cursor
        return if @view

        column, row = @picker.cursor
        [column, row + head_rows.size] if column && row
      end

      private

      def list_key(actions, typed)
        return card if actions.include?("app.session.expand")
        return show if actions.include?("app.session.transcript")
        return delete_asked if delete?(actions)
        return rename_asked if actions.include?("app.session.rename")
        return focus if actions.include?("tui.input.tab")
        return change if actions.intersect?(SIDEWAYS)

        action = actions.find { |name| MOVES.include?(name) }
        return :handled unless action || typed

        if typed || action == "tui.editor.deleteCharBackward"
          typed()
        else
          @wanted = nil
          @moved = true
        end
        outcome = action ? @picker.perform(action) : @picker.type(typed.to_s)
        return confirm if outcome == :chosen

        outcome || :handled
      end

      def read_key(actions, typed)
        request = @view&.key(actions, typed)
        return request if request

        if actions.include?("app.session.transcript") then @view = nil
        elsif actions.intersect?(CLOSING) then back
        end
        :handled
      end

      # A file that is gone must not be opened: a new one would take its place.
      def confirm
        path = selected&.value.to_s
        return :chosen if File.file?(path)

        removed(path)
        say("That session file no longer exists")
        :handled
      end

      def card
        item = selected or return :handled
        @moved = true
        path = item.value
        SessionDetails::Card.new(now: @clock, home: @home) { read(path) }
      end

      # The key of Pi that works only while nothing is searched for deletes too,
      # as a search has no use for it then.
      def delete?(actions)
        return true if actions.include?("app.session.delete")

        actions.include?("app.session.deleteNoninvasive") && !@picker.searched?
      end

      def delete_asked
        item = selected or return :handled
        @moved = true
        Delete.new(path: item.value, title: item.title, about: about(@known.fetch(item.value)))
      end

      # What the question before a delete says of a session.
      def about(info)
        age = Session::List.age(info.modified, @clock.call)
        folder = SessionDetails.folder(info.cwd, @home) if @everywhere
        count = "#{info.messages} message#{"s" unless info.messages == 1}"
        [folder, count, "last used #{age == "now" ? "just now" : "#{age} ago"}"].compact.join(" · ")
      end

      def rename_asked
        item = selected or return :handled
        @moved = true
        Rename.new(path: item.value, name: @known[item.value]&.name.to_s)
      end

      def show
        item = selected or return :handled
        @view = SessionView.new(read(item.value), item.title, effects: @effects, mouse: @mouse, keys: @keys)
        :handled
      end

      def read(path)
        Session::Details.new(path) { |provider, model, usage| @free&.call(provider, model, usage) || false }
      end

      def focus
        @focus = @focus == :scope ? :order : :scope
        :handled
      end

      def change
        if @focus == :scope
          @everywhere = !@everywhere
        else
          @order = @order == :used ? :created : :used
        end
        relist
        :handled
      end

      def relist
        @wanted = selected&.value || @wanted
        @items = []
        @finder.reset
        @picker.replace(@items)
        @said = ""
        @list = @source.call(@everywhere, @order)
        annotate
      rescue Session::Error => error
        @list = nil
        @said = error.message
        annotate
      end

      def load
        list = @list or return
        read = list.read(LOADED_AT_ONCE, known: @known)
        made = read.map do |info|
          @known[info.path] = info
          item(info)
        end
        @items.concat(made)
        @picker.add(made)
        broken = list.broken
        @said = "#{broken} broken session file#{"s" unless broken == 1} skipped" if broken.positive?
        @list = nil if list.done?
        hold
        annotate
      end

      # One step of the reading that a search needs, after the list is read.
      def search
        if @finder.step
          @picker.add([])
          hold
        end
        annotate
      end

      # Something new is searched for, so the best match is chosen again.
      def typed
        @wanted = nil
        @moved = false
      end

      # Keeps the chosen row while matches come in: the session chosen before the
      # list was read again, else the one the user moved to, else the best.
      def hold
        wanted = @wanted
        if wanted && @picker.select(wanted)
          @wanted = nil
          @moved = true
        elsif @finder.searching? && !@moved
          best = @picker.items.first
          @picker.select(best.value) if best
        end
      end

      def annotate
        @picker.note = [@finder.error, @said].compact.reject(&:empty?).join(" · ")
        @picker.loading = !@list.nil? || @finder.busy?
      end

      def item(info)
        age = Session::List.age(@order == :created ? info.created : info.modified, @clock.call)
        folder = SessionDetails.folder(info.cwd, @home) if @everywhere
        Picker::Item.new(value: info.path, title: info.title, search: info.title,
                         description: [folder, info.messages, age].compact.join(" "),
                         marks: info.path == @current ? ["(current)"] : [])
      end

      # Under the chosen session, where its messages matched. The row is there
      # for every session once one shows it, so that the list keeps its place.
      def excerpt_rows
        return Array.new unless @finder.excerpts?

        item = selected
        found = item && @finder.excerpt(item.value)
        return [[["", :dim]]] unless found

        before = Picker.line(found.before)
        before = "…#{before.each_grapheme_cluster.to_a.last(@width / 4).join}" if cells(before) > @width / 4
        around = Cells.cut([["    #{before}#{Picker.line(found.after)}", :dim]], 0...@width)
        [[[around.map(&:first).join, :dim]]]
      end

      # The row over the list that says which sessions it holds, on a screen
      # with room for it.
      def head_rows
        return Array.new if @height < 3

        [Cells.cut(with_progress(toolbar), 0...@width)]
      end

      # How far a search has read, after the toolbar.
      def with_progress(runs)
        return runs unless @finder.searching? && (@list || @finder.busy?)

        done, listed = @finder.progress
        count = "#{done}/#{[@list&.total || 0, listed].max}"
        wide = cells(runs.map(&:first).join)
        said = ["  searching #{count}", "  #{count}"].find { |text| wide + cells(text) <= @width }
        said ? [*runs, [said, :dim]] : runs
      end

      # What is listed and in which order, as much of it as fits.
      def toolbar
        scope = choice(:scope, SCOPES, @everywhere ? 1 : 0)
        order = choice(:order, ORDERS, @order == :used ? 0 : 1)
        full = [["Resume session  ", :note], *scope, ["   ", :dim], *order] #: Array[Cells::run]
        [full, full.drop(1)].each { |runs| return runs if cells(runs.map(&:first).join) <= @width }
        short = [chosen(:scope, SCOPES.fetch(@everywhere ? 1 : 0)),
                 chosen(:order, ORDERS.fetch(@order == :used ? 0 : 1))] #: Array[Cells::run]
        Cells.wrap(short, Cells.at_least(@width, 1)).fetch(0, [])
      end

      def choice(control, names, at)
        names.map.with_index do |name, place|
          next chosen(control, name) if place == at

          [" #{name} ", :dim] #: Cells::run
        end
      end

      # The value in use in brackets, marked when the arrows change it.
      def chosen(control, name)
        focused = @focus == control
        ["#{focused ? "▸" : " "}[#{name}]", focused ? :selected : :text]
      end

      def list_keys
        [hint("tui.select.confirm", "open"), hint("tui.select.cancel", "close"),
         hint("app.session.expand", "details"), hint("app.session.transcript", "transcript"),
         hint("app.session.rename", "rename"),
         hint(@leaves ? "app.session.deleteNoninvasive" : "app.session.delete", "delete"),
         hint("tui.input.tab", "#{pair("tui.editor.cursorLeft", "tui.editor.cursorRight", "")} folder, sort"),
         "#{pair("tui.select.up", "tui.select.down", "")} move"].compact
      end

      def view_keys
        [hint("tui.select.cancel", "back to the list"),
         "#{pair("tui.altScreen.pageUp", "tui.altScreen.pageDown", "/")} scroll",
         hint("tui.altScreen.search", "search"),
         "#{pair("tui.altScreen.top", "tui.altScreen.bottom", "/")} ends"]
      end

      def hint(action, text)
        key = @keys.keys(action).first
        "#{label(key)} #{text}" if key
      end

      def pair(one, other, between)
        [one, other].filter_map { |action| @keys.keys(action).first }.map { |key| label(key) }.join(between)
      end

      def label(key) = key.split("+").map { |part| KEY_NAMES.fetch(part) { part.capitalize } }.join("+")

      # +entries+ on at most +most+ rows, the ones that do not fit left out.
      def hints(entries, most)
        lines = [] #: Array[String]
        entries.compact.each do |entry|
          last = lines.last
          if last && cells("#{last} · #{entry}") <= @width
            lines[-1] = "#{last} · #{entry}"
          elsif lines.size < most && cells(" #{entry}") <= @width
            lines << " #{entry}"
          end
        end
        lines.map { |line| [[line, :dim]] }
      end

      def cells(text) = Cells.sum(text.grapheme_clusters)
    end
  end
end
