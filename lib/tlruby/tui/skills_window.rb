# frozen_string_literal: true

# The states, their keys and their names in the list follow Claude Code's
# /skills menu (https://code.claude.com/docs/en/skills).

require_relative "../skill_manager"
require_relative "picker"

module TLRuby
  module TUI
    # The /skills window: the list by source. It answers to what the app asks of
    # a list's picker, so the app holds it as one; the text of one skill and the
    # question before a delete it gives to the app, which shows them in windows
    # over it. All work on files is the manager's.
    class SkillsWindow
      HINT = "Space: on, name-only, user-only, off · Enter: read · d: delete · /: search · Esc: close"
      LABELS = { tlruby: "tlruby", project: "project", agents: ".agents", claude: "Claude",
                 listed: "listed", builtin: "built-in" }.freeze
      LEAD = 9
      NO_STATE = "left out"
      # The rows the list has at the least beside what is told of a skill.
      LEAST = 7
      # As much of a description as a row is given: more than any row holds.
      START = 300

      # The question before a delete: what is asked, its choices with the safe
      # one, and what is done with the answer.
      Ask = Data.define(:title, :text, :choices, :safe, :answer)

      # The text of one skill, as the window that shows it reads it: again when
      # its file changed.
      class Card
        CHANGED = "Changed on disk: read again"
        GONE = "This skill file no longer exists"

        # @dynamic title
        attr_reader :title

        # +head+ is what is told before the text of the file at +path+, which the
        # block reads.
        def initialize(head, path, &read)
          @title = "Skill"
          @head = head
          @path = path
          @read = read
          @stamp = stamp
          @text = written([*head, *(@stamp ? read.call : [GONE])])
        end

        def busy? = false

        def step = nil

        # Put together when the file is read, not at each frame: it may be long.
        def text
          found = stamp
          reread(found) unless found == @stamp
          @text
        end

        private

        def stamp
          stat = File.stat(@path)
          [stat.ino, stat.size, stat.mtime]
        rescue SystemCallError
          nil
        end

        def reread(found)
          @stamp = found
          @text = written(found ? [CHANGED, *@head, *@read.call] : [*@head, GONE])
        end

        def written(lines) = TUI.clean(lines.join("\n"))
      end

      def initialize(manager)
        @manager = manager
        @query = +""
        # Until something is searched for, "d" deletes and is not text.
        @searching = false
        @message = ""
        @width = 80
        @height = 20
        # The most rows the list and what is told under it took.
        @tallest = 0
        build(0)
      end

      def loading = false

      # Nothing is ever chosen out of the window.
      def selected = nil

      def resize(width, height)
        @header = nil unless width == @width
        @tallest = 0 unless width == @width && height == @height
        @width = width
        @height = height
      end

      # The window has a heading of its own, so that a change of state or of
      # message does not take a new picker.
      def rows = header + list_rows(@height - header.size)

      def cursor
        column, row = @picker.cursor
        [column, row + header.size] if column && row
      end

      def takes_text? = true

      # What is typed while a question is over the window: all of it is searched
      # for, and none of it acts.
      def fill(text)
        search(text)
        :handled
      end

      def type(text)
        if text == " " then cycle
        elsif text == "d" && !@searching then return ask
        elsif text == "/" && !@searching then @searching = true
        else search(text)
        end
        :handled
      end

      def perform(action)
        case action
        when "tui.select.confirm" then return open
        when "tui.editor.deleteCharBackward" then erase
        when "tui.editor.deleteCharForward" then return ask
        else
          hush unless action == "tui.select.cancel"
          return @picker.perform(action)
        end
        :handled
      end

      private

      def fitted(picker, height)
        picker.resize(@width, Cells.at_least(height, 1))
        picker
      end

      def explained(current)
        told = about(current)
        Explanation.rows(told, @width, said: @picker.said?(told.text))
      end

      # The list and, where +room+ has rows to spare beside it, what is told of
      # the chosen skill. There are as many as the most there were, so that the
      # input box stays where it is.
      def list_rows(height)
        room = Cells.at_least(height, 1)
        current = entry
        told = current && room - Explanation::ROWS >= LEAST
        listed = fitted(@picker, told ? room - Explanation::ROWS : room).rows
        shown = told && current ? listed + explained(current) : listed
        @tallest = Cells.at_least(@tallest, told ? listed.size + Explanation::ROWS : listed.size)
        shown + Array.new(Cells.at_least(@tallest.clamp(0, room) - shown.size, 0)) { [] }
      end

      # The whole description of +current+ and its place; for one left out, why.
      def about(current)
        skill = current.skill
        unless skill
          return Explanation::About.new(text: "Left out: #{@manager.short(current.reason.to_s)}",
                                        place: "#{NO_STATE} · #{@manager.short(current.path)}")
        end

        kind = current.origin == :builtin ? "built-in skill" : "skill"
        Explanation::About.new(text: skill.description,
                               place: "#{kind} · #{@manager.short(File.dirname(current.path))}")
      end

      def header
        @header ||= [total, @message.empty? ? HINT : @message].flat_map do |line|
          Cells.wrap([[TUI.clean(line), :note]], @width)
        end
      end

      # The skills that came with tlruby are counted apart from the others.
      def total
        shipped, others = @manager.skills.skills.partition { |skill| skill.origin == :builtin }
        counted = shipped.empty? ? others.size.to_s : "#{others.size}, #{shipped.size} built-in"
        "Skills: #{counted}, #{@manager.skills.prompt_chars} characters in every prompt"
      end

      def say(message)
        @message = message
        @header = nil
      end

      # A move or a search takes the last message's place with the keys again.
      def hush
        say("") unless @message.empty?
      end

      # A picker of what the manager has now, with the same search and the row at
      # the place +at+.
      def build(at)
        @entries = keyed
        items = @entries.map do |key, one|
          Picker::Item.new(value: key, title: one.name, lead: LABELS.fetch(one.origin).ljust(LEAD), marks: marks(one),
                           search: one.name)
        end
        @picker = Picker.new(items, empty: "No skills")
        @picker.type(@query) unless @query.empty?
        at.clamp(0, Cells.at_least(@picker.items.size - 1, 0)).times { @picker.perform("tui.select.down") }
      end

      def keyed = @manager.entries.to_h { |one| [[one.path, one.reason], one] }

      # Everything goes into the row's one label: the picker cuts a column for
      # descriptions, and this way only the end, the description or the reason,
      # is cut.
      def marks(entry)
        skill = entry.skill
        found = skill ? [label(skill.state), "#{@manager.chars(entry)} chars"] : [NO_STATE]
        found << "/skill:#{entry.name}" if @manager.shadowed?(entry)
        # The place of a skill is told under the list, and the room in its row
        # is the description's.
        found << (skill ? skill.description[0, START].to_s : @manager.short(entry.reason || File.dirname(entry.path)))
        found.map { |mark| Picker.line(mark) }
      end

      # Claude Code's word for the state in its menu.
      def label(state) = state == SkillSettings::USER_ONLY ? "user-only" : state

      def entry
        item = @picker.selected
        item && @entries[item.value]
      end

      # Only the chosen row's skill changed, and only its marks are written anew.
      # Files are written with the fiber blocking, as the screen reads them.
      def cycle
        item = @picker.selected or return
        current = @entries.fetch(item.value)
        Fiber.blocking { @manager.cycle(current) }
        @entries = keyed
        item.marks.replace(marks(@entries.fetch(item.value)))
        say(@manager.notice.to_s)
      rescue SkillManager::Refused => error
        say(error.message)
      end

      def ask
        current = entry or return :handled
        removal = Fiber.blocking { @manager.removal(current) }
        text = "Move the skill #{current.name} to the trash?\n#{@manager.short(removal.target)}"
        text += "\nIt is tracked by git." if removal.tracked
        # The safe choice comes first, so an Enter typed ahead deletes nothing.
        choices = [Picker::Item.new(value: false, title: "No", description: "Keep the skill"),
                   Picker::Item.new(value: true, title: "Yes", description: "Move it to the trash")]
        Ask.new(title: "Delete skill", text: text, choices: choices, safe: false,
                answer: ->(yes) { delete(removal) if yes == true })
      rescue SkillManager::Refused => error
        say(error.message)
        :handled
      end

      def delete(removal)
        at = @picker.items.index { |item| item.equal?(@picker.selected) }.to_i
        say(Fiber.blocking { @manager.delete(removal) })
        # Every file was read again, so every row is made again.
        build(at)
      rescue SkillManager::Refused => error
        say(error.message)
      end

      def open
        current = entry or return :handled
        skill = current.skill
        state = skill ? "#{label(skill.state)} · #{@manager.chars(current)} chars" : NO_STATE
        left = current.reason
        reason = left && @manager.short(left)
        head = [current.name, "#{LABELS.fetch(current.origin)} · #{state}", @manager.short(current.path), reason, ""]
        Card.new(head.compact, current.path) { Fiber.blocking { @manager.text(current) } }
      end

      def search(text)
        hush
        @searching = true
        @query << text
        @picker.type(text)
      end

      def erase
        hush
        @query = @query.each_grapheme_cluster.to_a[0...-1].to_a.join
        @searching = false if @query.empty?
        @picker.perform("tui.editor.deleteCharBackward")
      end
    end
  end
end
