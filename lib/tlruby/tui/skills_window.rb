# frozen_string_literal: true

# The states, their keys and their names in the list follow Claude Code's
# /skills menu (https://code.claude.com/docs/en/skills).

require_relative "../skill_manager"
require_relative "picker"

module TLRuby
  module TUI
    # The /skills window: the list by source, the text of one skill, and the
    # question before a delete. It answers to what the app asks of a list's
    # picker, so the app holds it as one; all work on files is the manager's.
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

      def initialize(manager)
        @manager = manager
        @query = +""
        # Until something is searched for, "d" deletes and is not text.
        @searching = false
        @message = ""
        @width = 80
        @height = 20
        @offset = 0
        # The most rows the list and what is told under it took.
        @tallest = 0
        build(0)
      end

      def loading = false

      # Nothing is ever chosen out of the window.
      def selected = nil

      def resize(width, height)
        @wrapped = @header = nil unless width == @width
        @tallest = 0 unless width == @width && height == @height
        @width = width
        @height = height
      end

      # The window has a heading of its own, so that a change of state or of
      # message does not take a new picker.
      def rows
        return view_rows if @view

        question = @question
        return fitted(question, @height).rows if question

        header + list_rows(@height - header.size)
      end

      def cursor
        return if @view || @question

        column, row = @picker.cursor
        [column, row + header.size] if column && row
      end

      def type(text)
        question = @question
        return confirm(question.type(text)) if question
        return :handled if @view

        if text == " " then cycle
        elsif text == "d" && !@searching then ask
        elsif text == "/" && !@searching then @searching = true
        else search(text)
        end
        :handled
      end

      def perform(action)
        question = @question
        return confirm(question.perform(action)) if question
        return scroll(action) if @view

        case action
        when "tui.select.confirm" then open
        when "tui.editor.deleteCharBackward" then erase
        when "tui.editor.deleteCharForward" then ask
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
        current = entry or return
        removal = Fiber.blocking { @manager.removal(current) }
        heading = "Move the skill #{current.name} to the trash?\n#{@manager.short(removal.target)}"
        heading += "\nIt is tracked by git." if removal.tracked
        # No comes first, so an Enter typed ahead deletes nothing.
        @question = Picker.question(heading, [Picker::Item.new(value: false, title: "No", key: "n"),
                                              Picker::Item.new(value: true, title: "Yes", key: "y")])
        @removal = removal
      rescue SkillManager::Refused => error
        say(error.message)
      end

      def confirm(outcome)
        case outcome
        when :chosen then answer(@question&.selected&.value == true)
        when :cancelled then answer(false)
        end
        :handled
      end

      def answer(yes)
        removal = @removal
        @question = nil
        @removal = nil
        return unless yes && removal

        at = @picker.items.index { |item| item.equal?(@picker.selected) }.to_i
        say(Fiber.blocking { @manager.delete(removal) })
        # Every file was read again, so every row is made again.
        build(at)
      rescue SkillManager::Refused => error
        say(error.message)
      end

      def open
        current = entry or return
        skill = current.skill
        state = skill ? "#{label(skill.state)} · #{@manager.chars(current)} chars" : NO_STATE
        left = current.reason
        reason = left && @manager.short(left)
        head = [current.name, "#{LABELS.fetch(current.origin)} · #{state}", @manager.short(current.path), reason, ""]
        @view = head.compact + Fiber.blocking { @manager.text(current) }
        @wrapped = nil
        @offset = 0
      end

      def scroll(action)
        case action
        when "tui.select.cancel" then @view = nil
        when "tui.select.up" then @offset -= 1
        when "tui.select.down" then @offset += 1
        when "tui.select.pageUp" then @offset -= room
        when "tui.select.pageDown" then @offset += room
        end
        :handled
      end

      def view_rows
        all = lines
        @offset = @offset.clamp(0, Cells.at_least(all.size - room, 0))
        shown = all[@offset, room].to_a
        footer = [["Esc: back · #{@offset + shown.size}/#{all.size}", :dim]] #: row
        shown + [footer]
      end

      def room = Cells.at_least(@height - 1, 1)

      def lines
        @wrapped ||= @view.to_a.flat_map do |line|
          wrapped = Cells.wrap([[TUI.clean(line), :text]], @width)
          wrapped.empty? ? [[["", :text]]] : wrapped
        end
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
