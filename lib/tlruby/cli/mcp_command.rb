# frozen_string_literal: true

require "fileutils"
require "securerandom"
require_relative "../file_lock"
require_relative "../mcp/settings"

module TLRuby
  module CLI
    # Profile administration does not open a conversation, inspect the project,
    # evaluate a command or make a connection just to show a definition.
    class McpCommand
      USAGE = <<~TEXT.chomp
        Usage: tlruby mcp [--profile <name>] add <server> -- <program> [arguments...]
               tlruby mcp [--profile <name>] add <server> --url <url>
               tlruby mcp [--profile <name>] list
               tlruby mcp [--profile <name>] remove|login|logout <server>
        Add and remove edit the selected profile's mcp.json. List never connects.
        Use HTTPS or loopback HTTP. Login opens a browser for the selected server.
        Logout forgets its saved login without removing the server.
        In a session, use /mcp to see or switch servers, or /mcp reconnect <server>.
        Tool changes take effect with your next message.
      TEXT

      def self.run(arguments, profile:, env:, out:, timeout:)
        if [%w[--help], %w[-h]].include?(arguments)
          out.puts(USAGE)
          return 0
        end

        selected = Profile.select(home: env["HOME"].to_s, env: env, option: profile)
        raise Refused, selected.missing(screen: false) unless selected.exist?

        folder = selected.folder or raise Refused, "Set HOME to manage MCP servers."
        new(folder, out, timeout).run(arguments)
        0
      rescue Profile::Refused, MCP::Failure => error
        raise Refused, error.message
      rescue FileLock::Busy => error
        raise Refused, "Cannot edit mcp.json: #{error.message}."
      rescue SystemCallError => error
        raise Refused, "Cannot access mcp.json: #{Profile.reason(error)}."
      rescue JSON::GeneratorError, EncodingError
        raise Refused, "Cannot encode mcp.json."
      end

      def initialize(folder, out, timeout)
        @folder = folder
        @file = File.join(folder, "mcp.json")
        @out = out
        @timeout = timeout
      end

      def run(arguments)
        raise Refused, "Cannot use mcp.json through a link." if File.symlink?(@folder) || File.symlink?(@file)
        return list if arguments == ["list"]

        action, name, *rest = arguments
        raise Refused, USAGE unless name && valid_name?(name)
        return add(name, rest) if action == "add"
        raise Refused, USAGE unless rest.empty?

        case action
        when "remove" then remove(name)
        when "login", "logout" then authorize(action, name)
        else raise Refused, USAGE
        end
      end

      private

      def valid_name?(name) = MCP::Settings::NAME.match?(name) && !name.include?("__")

      def add(name, arguments)
        kind, value, *rest = arguments
        raise Refused, USAGE unless value

        entry = {} #: MCP::definition
        if kind == "--"
          entry["command"] = value
          entry["args"] = rest
        elsif kind == "--url" && rest.empty?
          entry["url"] = value
        else
          raise Refused, USAGE
        end
        MCP::Settings.validate(name, entry)

        edit do |servers|
          raise Refused, "MCP server #{name} already exists." if servers.key?(name)

          servers[name] = entry
        end
        @out.puts("Added MCP server #{name} to the profile.")
      end

      def remove(name)
        edit do |servers|
          raise Refused, "Unknown MCP server: #{name}." unless servers.key?(name)

          entry = servers.delete(name)
          # Removing the endpoint must not revive an old login if it is
          # added again. This only forgets its local, profile-scoped grant.
          if entry.is_a?(Hash) && entry["url"].is_a?(String)
            require_relative "../mcp/credentials"
            definition = entry #: MCP::definition
            credentials = MCP::Credentials.new(name: name, folder: @folder, definition: definition)
            credentials.logout
          end
        end
        @out.puts("Removed MCP server #{name} from the profile.")
      end

      def list
        servers = MCP::Settings.read(@file)
        @out.puts("MCP servers (profile mcp.json):")
        @out.puts("No servers configured.") if servers.empty?
        servers.sort.each do |name, entry|
          label = valid_name?(name) ? name : "[invalid name]"
          disabled = entry.is_a?(Hash) && entry["disabled"] == true
          @out.puts("#{label}  #{transport(entry)}#{"  disabled" if disabled}")
        end
      end

      def transport(entry)
        return "invalid" unless entry.is_a?(Hash)
        return "HTTP" if entry["url"].is_a?(String)
        return "stdio" if entry["command"].is_a?(String)

        "invalid"
      end

      def authorize(action, name)
        server = MCP::Settings.read(@file).fetch(name) { raise Refused, "Unknown MCP server: #{name}." }
        raise Refused, "MCP #{action} #{name} requires an HTTP server." unless server.is_a?(Hash) && server["url"]

        definition = server #: MCP::definition
        MCP::Settings.validate(name, definition)
        require_relative "../mcp/oauth"
        oauth = MCP::OAuth.new(name: name, folder: @folder, definition: definition)
        if action == "login"
          oauth.login(timeout: @timeout)
          @out.puts("Logged in to #{name}.")
        else
          oauth.logout
          @out.puts("Logged out of #{name}.")
        end
      rescue MCP::Failure => error
        raise Refused, "MCP #{action} #{name}: #{error.message}"
      end

      # Read and replace under the same lock, retaining the whole document. Never
      # follow a link to a different profile, even for the adjacent lock.
      def edit
        FileUtils.mkdir_p(@folder, mode: 0o700)
        raise Refused, "Cannot use a linked mcp.json lock." if File.symlink?("#{@file}.lock")

        FileLock.hold(@file) do
          root = MCP::Settings.document(@file)
          servers = root.fetch("mcpServers") #: Hash[String, LLM::json]
          raise Refused, "mcp.json is read-only." if File.exist?(@file) && !File.writable?(@file)
          yield servers
          bytes = "#{JSON.generate(root)}\n"
          raise Refused, "mcp.json would exceed 1 MiB." if bytes.bytesize > MCP::Settings::LIMIT

          replace(bytes)
        end
      end

      def replace(bytes)
        stage = "#{@file}.#{SecureRandom.hex(8)}.tmp"
        created = false
        begin
          File.open(stage, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            created = true
            file.chmod(0o600)
            file.write(bytes)
            file.fsync
          end
          File.rename(stage, @file)
        ensure
          File.unlink(stage) if created && File.exist?(stage)
        end
      end
    end
  end
end
