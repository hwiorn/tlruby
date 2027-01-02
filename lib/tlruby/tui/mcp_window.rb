# frozen_string_literal: true

require_relative "../mcp/redaction"
require_relative "picker"
require_relative "popup"
require_relative "spinner"

module TLRuby
  module TUI
    # /mcp keeps the conversation in view. Health updates replace picker items
    # by server identity; the list's query and selection survive the detail view.
    class McpWindow
      # Popup owns the border, terminal sizing and key names; the picker owns
      # navigation and filtering, including in a nested tool list.
      class Panel < Popup
        TURN_SECONDS = 0.1

        def initialize(window, keys:, effects:, mouse:)
          @window = window
          @moves = effects.moves?
          @turned = nil #: Float?
          super("MCP servers", Popup.text("Changes apply on the next turn."),
                keys: keys, effects: effects, mouse: mouse)
        end

        def key(name, modifiers, typed)
          found = @keys.actions(name, modifiers, :list)
          return @window.back ? :handled : :close if found.intersect?(CLOSING)
          return :handled unless @drawn

          if (action = found.find { |one| App::WINDOW_KEYS.include?(one) })
            @window.perform(action)
          elsif typed && @window.takes_text?
            @window.type(typed)
          end
          :handled
        end

        def paste(text)
          @window.type(text) if @window.takes_text?
        end

        def closed = @window.close
        def refresh = @window.refresh

        # The mark of a server that connects turns until it has.
        def tick(now)
          changed = super
          return changed unless turns? && now >= (turn_at || now)

          @turned = now
          @window.turn
          true
        end

        def due(now)
          [super, (turn_at || now if turns?)].compact.min
        end

        private

        def turns? = @moves && @window.connecting?

        def turn_at = @turned&.+(TURN_SECONDS)

        def wanted = MAX_WIDTH

        def below_rule(inner, room)
          @window.resize(Cells.at_least(inner - 1, 1), Cells.at_least(room - 1, 0))
          @window.rows.map do |runs|
            [[" ", :text], *runs] #: Array[Cells::run]
          end
        end

        def hints
          move = hint("choose", key_names("tui.select.up", "tui.select.down"))
          confirm = hint("open", key_names("tui.select.confirm"))
          back = hint("back", key_names("tui.select.cancel"))
          forms([move, confirm, back], [confirm, back], [back])
        end
      end

      def initialize(manager, cwd: Dir.pwd, &confirm)
        @spinner = Spinner.new
        @manager = manager
        @cwd = cwd
        @confirm = confirm
        @statuses = [] #: Array[MCP::Status]
        @list = Picker.new(empty: "No MCP servers. Use tlruby mcp add.")
        @width = 80
        @height = 24
        @name = @message = nil #: String?
        @detail = @tools = nil #: Picker?
        @worker = nil #: Thread?
        refresh
      end

      def self.summary(server)
        count = server.tools.size
        source = case server.source
                 when "project" then "project .tlruby/mcp.json"
                 when "profile" then "profile mcp.json"
                 when "plugin" then "plugin relay"
                 else "editor"
                 end
        "#{server.state.to_s.tr("_", " ")} · #{count} #{count == 1 ? "tool" : "tools"} · #{source}"
      end

      def selected = picker.selected
      def takes_text? = picker.takes_text?
      def type(text) = picker.type(text)
      def rows = picker.rows

      def resize(width, height)
        @width = width
        @height = height
        @list.resize(width, height)
        @detail&.resize(width, height)
        @tools&.resize(width, height)
      end

      def perform(action)
        return back ? :handled : :cancelled if action == "tui.select.cancel"
        return picker.perform(action) unless action == "tui.select.confirm"

        # Never confirm a different item if the list changed under the press.
        chosen = selected&.value
        refresh
        return :handled unless chosen && chosen == selected&.value && !@tools

        if (server = current)
          act(server, chosen)
          refresh
        else
          @name = chosen
        end
        shown = current
        show(shown) if shown
        :handled
      end

      # True when the frame must be redrawn. Nothing here waits on a transport.
      def refresh
        finished = finish
        latest = @manager.statuses
        return false if !finished && latest == @statuses

        @statuses = latest
        list
        if (server = current)
          show(server)
        elsif @name
          close
        end
        true
      end

      def connecting? = @statuses.any? { |server| server.state == :connecting }

      def turn
        @spinner.tick!
        list
      end

      def list
        ordered = @statuses.sort_by { |row| [priority(row), row.name.downcase, row.name] }
        @list.replace(ordered.map do |server|
          badge = state_badge(server.state)
          count = server.tools.size
          marks = count.positive? ? ["#{count} #{count == 1 ? "tool" : "tools"}"] : [] #: Array[String]
          marks.unshift(badge)
          Picker::Item.new(value: server.name, title: MCP::Redaction.text(server.name),
                           marks: marks, description: source_label(server))
        end)
      end

      def back
        return false unless @name

        if @tools then @tools = nil
        else close
        end
        true
      end

      def close
        worker = @worker
        @worker = nil
        @name = @message = nil
        @detail = @tools = nil
        # The browser flow owns its listener and closes it in ensure. A closed
        # window cannot use the result to restart a server.
        worker&.kill&.join(0.2)
      end

      private

      def picker = @tools || @detail || @list

      def priority(server)
        case server.state
        when :failed, :untrusted then 0
        when :connecting then 1
        when :connected then 2
        when :disabled then 3
        else 0
        end
      end

      def state_badge(state)
        case state
        when :connected then "● connected"
        when :connecting then "#{@spinner.symbol} connecting"
        when :disabled then "○ disabled"
        when :untrusted then "✗ untrusted"
        when :needs_login then "○ needs login"
        else "✗ failed"
        end
      end

      def source_label(server)
        case server.source
        when "project" then "project .tlruby/mcp.json"
        when "profile" then "profile mcp.json"
        when "plugin" then "plugin relay"
        else "editor"
        end
      end

      def current = @statuses.find { |one| one.name == @name }

      def show(server)
        heading = ["#{MCP::Redaction.text(server.name)} · #{McpWindow.summary(server)}"]
        error = server.error
        heading << "Last error: #{Picker.line(MCP::Redaction.text(error))}" if error
        unless server.tools.empty?
          preview = server.tools.take(3).map { |tool| MCP::Redaction.text(tool) }.join(", ")
          heading << "Tools: #{preview}#{"…" if server.tools.size > 3}"
        end
        heading << @message.to_s if @message
        previous = @detail&.selected&.value
        detail = @detail = Picker.new(actions(server), heading: heading.join("\n"), search: false)
        detail.select(previous) if previous
        detail.resize(@width, @height)
        @tools&.replace(tool_items(server))
      end

      def tool_items(server)
        server.tools.map { |tool| Picker::Item.new(value: tool, title: MCP::Redaction.text(tool)) }
      end

      def actions(server)
        return [Picker::Item.new(value: :cancel, title: "Cancel")] if @worker
        if server.source == "plugin"
          return server.tools.empty? ? [] : [Picker::Item.new(value: :tools, title: "View tools")]
        end
        return [Picker::Item.new(value: :enable, title: "Enable for this session")] if server.state == :disabled

        actions = [Picker::Item.new(value: :reconnect, title: "Reconnect"),
                   Picker::Item.new(value: :disable, title: "Disable for this session")]
        if server.http && server.state != :untrusted
          actions << Picker::Item.new(value: :login, title: "Log in")
          actions << Picker::Item.new(value: :logout, title: "Log out") if server.state == :connected
        end
        actions << Picker::Item.new(value: :tools, title: "View tools") unless server.tools.empty?
        actions
      end

      def act(server, action)
        @message = nil
        name = server.name
        case action
        when :tools
          tools = @tools = Picker.new(tool_items(server), heading: "Tools · #{MCP::Redaction.text(name)}")
          tools.resize(@width, @height)
        when :cancel then close
        when :login, :logout then authorize(server, action)
        else
          accepted = case action
                     when :enable then @manager.enable(name)
                     when :disable then @manager.disable(name)
                     when :logged_out then @manager.logged_out(name)
                     else @manager.reconnect(name)
                     end
          @message = "Cannot update this server. Check mcp.json." unless accepted
          @confirm.call if @manager.question
        end
      end

      def authorize(server, action)
        folder = @manager.folder
        definition = @manager.definition(server.name)
        unless folder && definition
          @message = "No authorized configuration. Reconnect this server first."
          return
        end

        require_relative "../mcp/oauth"
        @message = action == :login ? "Waiting for browser login…" : "Logging out…"
        @worker = Thread.new do
          project = File.realpath(@cwd) if server.source == "project"
          auth = MCP::OAuth.new(name: server.name, folder: folder, definition: definition, project: project)
          if action == :login
            auth.login
            :reconnect
          elsif auth.logged_in?
            auth.logout
            :logged_out
          else
            "No saved login for this server."
          end
        rescue MCP::Failure, MCP::LoginRequired => error
          MCP::Redaction.text(error.message)
        rescue StandardError
          "Cannot complete MCP authentication."
        end
      end

      def finish
        worker = @worker
        return false unless worker && !worker.alive?

        @worker = nil
        result = worker.value #: String | Symbol
        server = current
        if result.is_a?(String)
          @message = result
        elsif server
          act(server, result)
        end
        true
      end
    end
  end
end
