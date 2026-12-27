# frozen_string_literal: true

require_relative "child_ruby"
require_relative "popup"

module TLRuby
  module TUI
    # Keep the identity of the last drawn selection across a change of order.
    class TasksWindow < Popup::Live
      def initialize(owner, keys:, effects:, mouse: true, filter: nil, &open_detail)
        @owner = owner
        @effects = effects
        @mouse = mouse
        @filter = filter
        @open_detail = open_detail
        @entries = [] #: Array[Tasks::Row]
        @selection = nil
        @problem = nil
        @columns = MAX_WIDTH - 2
        @room = 10
        @refresh = 0.0
        title = filter == :children ? "Subagents" : "Tasks"
        super(title, -> { listing }, keys: keys, effects: effects, mouse: mouse, &nil)
      end

      def draw(frame, height)
        @columns = (frame.area.width - 6).clamp(1, MAX_WIDTH - 2)
        @room = Cells.at_least(height * 4 / 5 - CHROME - 1, 1)
        super
      end

      def key(name, modifiers, typed)
        actions = @keys.actions(name, modifiers, :list)
        return :close if actions.intersect?(CLOSING)

        key = @selection
        return :handled unless key && @drawn

        at = @entries.index { |entry| entry.key == key } || 0
        @problem = nil
        if actions.include?("tui.select.confirm")
          @open_detail.call(Detail.new(@owner, key, keys: @keys, effects: @effects, mouse: @mouse))
        elsif typed == "x"
          @problem = "No longer available" if @owner.cancel(key) == :stale
        elsif actions.include?("tui.select.down") || actions.include?("tui.select.up")
          step = actions.include?("tui.select.down") ? 1 : -1
          @selection = @entries.fetch((at + step) % @entries.size).key
        end
        :handled
      rescue Session::Error => error
        @problem = Picker.line("Could not save cancellation: #{error.message}")
        :handled
      end

      def due(now)
        return super unless @entries.any? { |row| group(row) != "Completed" }

        [super, @refresh].compact.min
      end

      def tick(now)
        @refresh = now + 1.0 if @refresh <= now
        super
      end

      def self.status(row)
        if (deadline = row.deadline) && [:waiting, :paused].include?(row.state)
          return "#{row.state} #{[(deadline - Time.now).ceil, 0].max}s left"
        end

        code = row.code
        [row.state, "#{row.elapsed.to_i}s", ("exit code #{code}" if code), row.reason].compact.join(" ")
      end

      private

      def group(row)
        case row.state
        when :waiting, :paused then "Waiting"
        when :running, :stopping then "Running"
        else "Completed"
        end
      end

      def listing
        rows = @owner.snapshot
        rows = rows.select { |row| row.key.kind == :child } if @filter == :children
        grouped = rows.group_by { |row| group(row) }
        @entries = %w[Running Waiting Completed].flat_map { |name| grouped.fetch(name, []) }
        @selection = @entries.first&.key unless @entries.any? { |row| row.key == @selection }
        return "No tasks" if @entries.empty?

        lines = [] #: Array[String]
        heading = ""
        selected = 0
        @entries.each do |row|
          if heading != group(row)
            heading = group(row)
            lines << heading
          end
          chosen = row.key == @selection
          selected = lines.size if chosen
          mark = row.key.kind == :child ? "#{ChildRuby.new(effects_enabled: true).frame(state: row.state, elapsed: row.elapsed).glyph} " : ""
          prefix = "#{chosen ? "→" : " "} #{mark}##{row.key.number} #{row.key.kind} #{TasksWindow.status(row)}"
          lines << Cells.fit(Picker.line("#{prefix} · #{row.label}"), @columns)
        end
        start = (selected - @room / 2).clamp(0, Cells.at_least(lines.size - @room, 0))
        [@problem, *lines.drop(start).first(@room)].compact.join("\n")
      end

      def wanted = MAX_WIDTH
      def hints = ["↑↓ choose · Enter details · x stop · Esc close", "Enter open · x stop · Esc close", "Esc close"]

      # Keep only a bounded page. Search older pages cooperatively with an
      # overlap larger than the query, so the reactor can still accept Esc.
      class Detail < Popup::Live
        PAGE = 32_768
        STEP = PAGE - 4096

        def initialize(owner, key, keys:, effects:, mouse:)
          @owner = owner
          @key = key
          @row = nil
          @offset = @scan = nil
          @query = @found = nil
          @total = 0
          @refresh = 0.0
          @command = false
          @tail = true
          @body_text = ""
          read
          super("Task ##{key.number}", -> { @body_text }, keys: keys, effects: effects, mouse: mouse)
        end

        def key(name, modifiers, typed)
          actions = @keys.actions(name, modifiers, :list)
          query = @query
          if query
            if actions.intersect?(CLOSING)
              @query = @found = nil
              @scan = nil
              read
            elsif actions.include?("tui.editor.deleteCharBackward")
              search(query.grapheme_clusters[0...-1].to_a.join)
            elsif typed
              search(query + typed)
            end
          elsif @key.kind == :command && (typed == "/" || actions.include?("tui.altScreen.search"))
            @command = false
            search("")
          elsif @key.kind == :command && typed == "c"
            @command = !@command
            @tail = !@command
            read
            @view.top if @command
          elsif !@command && actions.include?("tui.altScreen.pageUp")
            move(-1)
          elsif !@command && actions.include?("tui.altScreen.pageDown")
            move(1)
          else
            result = super
            track_position
            return result
          end
          :handled
        end

        def paste(text)
          query = @query
          search(query + Picker.line(text)) if query
        end

        def tick(now)
          changed = super
          track_position if changed && !@query
          if @refresh <= now
            read(refresh: true)
            @refresh = now + (@scan ? 0.01 : 0.25)
          end
          changed
        end

        def due(now)
          return super unless @scan || [:running, :waiting, :paused, :stopping].include?(@row&.state)

          [super, @refresh].compact.min
        end

        private

        def track_position
          return if @command

          @tail = @view.following? && (@offset || @total) + PAGE >= @total
          @offset = Cells.at_least(@total - PAGE, 0) unless @tail || @offset
        end

        def fit(width, height)
          super
          @view.bottom if @tail && !@query && @key.kind == :command
        end

        def wanted = MAX_WIDTH
        def hints = ["PgUp/PgDn scroll · / find · c command · Esc back", "/ find · Esc back", "Esc back"]

        def below_rule(inner, room)
          row = @row
          return [] unless row

          lines = [TasksWindow.status(row), *details(row).lines(chomp: true).first(3)]
          lines.unshift("Find: #{@query}") if @query
          lines.first(Cells.at_least(room - 1, 0)).map do |text|
            [[Cells.fit(Picker.line(text), inner), :dim]] #: Array[Cells::run]
          end
        end

        def details(row)
          deadline = row.deadline
          return "Due: #{deadline.utc.iso8601}\n#{row.label}" if deadline

          "Started: #{row.started_at.getlocal.strftime("%T")}\nCwd: #{row.cwd}\n#{row.label}"
        end

        def move(by)
          if by.negative?
            @tail = false
            start = @offset || Cells.at_least(@total - PAGE, 0)
            @offset = start
            if @view.top_line.zero? && start.positive?
              @offset = [start - STEP, 0].max
              read
              @view.bottom
            else
              @view.page_up
            end
          elsif @view.following?
            start = (@offset || @total) + STEP
            @tail = start + PAGE >= @total
            @offset = @tail ? nil : start
            read
            @view.top unless @tail
          else
            @view.page_down
            @tail = @view.following? && (@offset || @total) + PAGE >= @total
          end
        end

        def search(query)
          @query = query.each_char.take(512).join
          @scan = @found = nil
          @refresh = 0.0
          read
          @view.top
        end

        def read(refresh: false)
          row = @row = @owner.snapshot.find { |entry| entry.key == @key }
          return @body_text = "Task unavailable" unless row
          return @body_text = details(row) if @command || row.deadline

          # Logs are append-only. Revalidate identity and length before
          # spending a full page on a live refresh or starting another scan.
          if refresh && !@scan
            seen = @owner.page(@key, 0, 1)
            return if seen && seen.last == @total
          end

          query = @query
          offset = query ? (@scan || -PAGE) : (@tail ? -PAGE : (@offset || -PAGE))
          page = @owner.page(@key, offset, PAGE)
          unless page
            @total = -1
            @scan = @found = nil
            return @body_text = "Output unavailable"
          end
          text, total = page
          @total = total
          unless query && !query.empty?
            @body_text = text
            return
          end

          if (at = text.rindex(query))
            left = Cells.at_least(at - 64, 0)
            found = text[left, query.length + 256].to_s.lines.last(6).join
            @found = found.include?(query) ? found : text[at, query.length + 256].to_s
            @scan = nil
          elsif !@found
            start = offset.negative? ? total - PAGE : offset
            @scan = [start - STEP, 0].max if start.positive?
            @scan = nil unless start.positive?
          end
          @body_text = @found || (@scan ? "Searching…" : "No match")
        end
      end
    end
  end
end
