# frozen_string_literal: true

require_relative "windows"

module TLRuby
  module TUI
    class App
      def open_mcp(argument)
        manager = @live&.mcp
        return notice("MCP is not enabled for this session.", :error) unless manager

        if argument.empty?
          window = McpWindow.new(manager, cwd: @cwd) { ask_executables { changed } }
          panel = @mcp_window = McpWindow::Panel.new(window, **popup_parts)
          return push_popup(panel)
        end

        name = argument[/\Areconnect[ \t]+([a-zA-Z0-9_-]{1,48})\z/, 1]
        return notice("Usage: /mcp or /mcp reconnect <server>", :error) unless name

        shown = Hooks.masked(name)
        unless manager.statuses.any? { |server| server.name == name }
          if name == "omnia"
            return notice("omnia MCP is managed by the oh-my-omnia plugin (no mcp.json reconnect needed).")
          end
          return notice("Unknown MCP server: #{shown}.", :error)
        end
        return notice("Cannot reconnect #{shown}. Check mcp.json.", :error) unless manager.reconnect(name)

        @mcp_reconnects[name] = @session
        ask_executables { changed } if manager.question
        notice("Reconnecting to #{shown}…")
      end

      private

      # Only the screen fiber touches windows, hooks and notices. A transport
      # worker publishes snapshots; it never has to wait for a frame.
      def watch_mcp(manager)
        previous = nil #: Array[MCP::Status]?
        loop do
          window = @mcp_window
          if window
            if @popups.include?(window)
              changed if window.refresh
            else
              close_mcp
            end
          end
          servers = manager.statuses
          warnings = manager.drain_warnings
          warnings.each { |line| notice(line, :error) }
          report_reconnects(manager, servers, warnings)
          if previous != servers
            events&.mcp_servers_change(servers)
            previous = servers
          end
          sleep 0.1
        end
      ensure
        close_mcp
      end

      def report_reconnects(manager, servers, warnings)
        @mcp_reconnects.delete_if do |name, session|
          next true unless @session.equal?(session)

          server = servers.find { |item| item.name == name }
          next false if server&.state == :connecting || (server&.state == :untrusted && manager.question)

          if server && warnings.none? { |text| text.include?("MCP server #{name} ") }
            notice("MCP #{Hooks.masked(name)}: #{McpWindow.summary(server)}",
                   server.state == :connected ? :note : :error)
          end
          true
        end
      end

      def close_mcp
        @mcp_window&.closed
        @mcp_window = nil
      end
    end
  end
end
