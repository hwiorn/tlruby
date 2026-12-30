# frozen_string_literal: true

require_relative "server"
require_relative "tool"
require_relative "../executable_trust"

module TLRuby
  module MCP
    # Owned by one CLI invocation or ACP conversation. Only the owner changes
    # the published catalog; server workers may update connection health.
    class Manager
      MAX_SERVERS = 32
      # @dynamic folder
      attr_reader :folder

      def initialize(args, choice, kernel, names, cwd:, home:, folder:, editor: {}, screen: false)
        @args = args
        @choice = choice
        @kernel = kernel
        @names = names
        @cwd = cwd
        @folder = folder
        @screen = screen
        @trust = ExecutableTrust.new(home: home, agent_dir: folder)
        @editor = editor
        @warnings = Thread::Queue.new #: Thread::Queue[String]
        @servers = {} #: Hash[String, Server]
        @idle = {} #: Hash[String, Status]
        @logged_out = {} #: Hash[String, Launch]
        @pending = {} #: Hash[String, Launch]
        @approved = [] #: Array[String]
        @staged = [] #: Array[String]
        @offered = {} #: Hash[String, Hash[String, definition]]
        @retired = [] #: Array[Thread]
        @loaded = false
      end

      def start
        return if @args.no_mcp? || @args.no_tools? || @args.offline?

        %w[profile editor project].each do |source|
          next if source == "profile" && !@folder
          next if source == "project" && @args.no_approve?

          begin
            initial(source, source == "editor" ? @editor : Settings.read(path(source)))
          rescue Failure
            @warnings << "Cannot use #{source} mcp.json"
          end
        end
        deadline = now + 1.5
        @servers.each_value { |server| server.wait(deadline - now) }
        @offered = @servers.transform_values(&:catalog)
        publish unless @servers.empty?
      end

      def name = "tlruby-mcp"

      def apply(context)
        @offered.each do |owner, catalog|
          catalog.each do |short, spec|
            tool = Tool.new(self, owner, short, spec)
            next if tool.name.size > 64 || context.tools.any? { |existing| existing.name == tool.name }

            context.tool(tool)
          end
        end
      end

      def statuses
        list = @idle.values + @servers.values.map(&:status)
        seen = list.to_h { |one| [one.name, true] }
        @kernel.tools.each do |tool|
          name = tool.name
          next unless name.end_with?("_mcp") && !seen.key?(name)

          list << Status.new(name, "plugin", :connected, [name], nil, false)
          seen[name] = true
        end
        list
      end

      def drain_warnings
        Array.new(@warnings.size) { @warnings.pop }.compact
      end

      def definition(name)
        launch = @servers[name]&.launch || @logged_out[name]
        launch.definition if launch && valid?(launch)
      end

      def question
        launch = @pending.values.first or return
        "Trust this project’s .tlruby/mcp.json server?\n#{launch.shown}\n" \
          "This allows execution or a connection from this folder for these exact inputs."
      end

      def answer(yes)
        pair = @pending.shift or return
        server, launch = pair
        return unless yes

        if current?(launch) && approved?(launch, true)
          connect(launch)
          @approved << server
          stage(server)
        else
          @warnings << "MCP server #{server} changed or trust could not be saved; not started"
        end
      end

      def reconnect(name)
        previous = statuses.find { |row| row.name == name } or return false
        source = previous.source
        retire(name)
        stage(name)
        entry = source == "editor" ? @editor[name] : Settings.read(path(source))[name]
        prepare(name, source, entry, true)
        true
      rescue Failure
        @idle[name] = Status.new(name, source.to_s, :failed, [], "Cannot read mcp.json", false)
        false
      end

      def enable(name) = reconnect(name)
      def disable(name) = deactivate(name, :disabled)
      def logged_out(name) = deactivate(name, :needs_login)

      # Do not incorporate a late initial discovery, even as a side effect
      # of explicitly refreshing another server.
      def apply_pending
        # A first message immediately after consent can race the handshake.
        # Yield to the screen while sharing a single bounded grace period.
        deadline = now + 0.4
        while now < deadline && @approved.any? { |name| @servers[name]&.status&.state == :connecting }
          sleep 0.01
        end
        @staged.delete_if { |name| @approved.include?(name) && @servers[name]&.status&.state == :connecting }
        @approved.clear
        next_catalog = @offered.dup
        @staged.delete_if do |name|
          server = @servers[name]
          next false if server && server.status.state == :connecting

          if server && server.status.state == :connected
            next_catalog[name] = server.catalog
          else
            next_catalog.delete(name)
          end
          true
        end
        return false if next_catalog == @offered

        previous = visible_tools
        @offered = next_catalog
        publish
        previous != visible_tools
      end

      def call(owner, short, spec, args, signal)
        server = @servers[owner]
        name = "mcp__#{owner}__#{short}"
        unless server && @names.include?(name) && @offered.dig(owner, short) == spec && !signal&.aborted?
          return Tools::Result.text("MCP tool unavailable", is_error: true)
        end

        server.call(short, spec, args, signal)
      end

      def close
        @servers.each_key.to_a.each { |server| retire(server) }
        @retired.each(&:join)
        @retired.clear
        @logged_out.clear
        @pending.clear
        @kernel.unload(name) if @loaded
        @loaded = false
      end

      private

      def path(source)
        directory = source == "project" ? File.join(@cwd, ".tlruby") : @folder.to_s
        File.join(directory, "mcp.json")
      end

      def initial(source, defs)
        defs.each do |server, entry|
          unless Settings::NAME.match?(server) && !server.include?("__")
            @warnings << "Invalid MCP server name"
            next
          end
          next if @servers.key?(server) || @idle.key?(server) || !@choice.mcp_selected?(server)
          break if @servers.size + @idle.size >= MAX_SERVERS

          prepare(server, source, entry, false)
        end
      end

      def prepare(server, source, entry, explicit)
        http = entry.is_a?(Hash) ? entry.key?("url") : false
        raise Failure, "Invalid MCP entry" unless entry.is_a?(Hash)

        if entry["disabled"] == true && !explicit
          @idle[server] = Status.new(server, source, :disabled, [], nil, http)
          return
        end
        launch = Launch.new(server, source, entry.transform_keys(&:to_s), @cwd)
        return connect(launch) if source != "project" || approved?(launch)

        @idle[server] = Status.new(server, source, :untrusted, [], "Approval required", http)
      rescue Failure
        @idle[server] = Status.new(server, source, :failed, [], "Invalid server configuration", http == true)
        @warnings << "MCP server #{server} is not connected: configuration not used"
      end

      def approved?(launch, grant = false)
        answer = @trust.resolve(@cwd, kind: :mcp, identity: launch.name, digest: launch.digest) { grant }
        if !answer.notices.empty?
          @warnings << "Cannot use executable-trust.json; project MCP server not started"
        elsif @screen && !grant && !answer.trusted?
          @pending[launch.name] = launch
        end
        answer.trusted?
      end

      def current?(launch)
        return true unless launch.source == "project"

        entry = Settings.read(path("project"))[launch.name]
        entry.is_a?(Hash) && Launch.new(launch.name, "project", entry.transform_keys(&:to_s), @cwd).digest == launch.digest
      rescue Failure
        false
      end

      def valid?(launch)
        current?(launch) && (launch.source != "project" ||
          @trust.resolve(@cwd, kind: :mcp, identity: launch.name, digest: launch.digest).trusted?)
      end

      def connect(launch)
        @idle.delete(launch.name)
        server = Server.new(launch, @folder.to_s, @warnings) { valid?(launch) }
        @servers[launch.name] = server
        server.start
      end

      def stage(server)
        @staged << server unless @staged.include?(server)
      end

      def retire(server)
        @approved.delete(server)
        @logged_out.delete(server)
        @pending.delete(server)
        old = @servers.delete(server) or return
        @retired.reject! { |thread| !thread.alive? }
        @retired << Thread.new { old.close }
      end

      def deactivate(server, state)
        previous = statuses.find { |item| item.name == server } or return false
        old = @servers[server]&.launch || @logged_out[server]
        retire(server)
        @logged_out[server] = old if old && old.http? && state == :needs_login
        @idle[server] = Status.new(server, previous.source, state, [], nil, previous.http)
        stage(server)
        true
      end

      # Only a change to what reaches the model invalidates its prompt cache.
      # Registration handles name collisions; the active selection handles flags.
      def visible_tools
        selected = @names.to_h { |item| [item, true] }
        @kernel.tools.grep(Tool).filter_map do |tool|
          next unless selected.key?(tool.name)

          [tool.name, tool.description, tool.parameters] #: [String, String, definition]
        end
      end

      def publish
        @kernel.unload(name) if @loaded
        @kernel.load(self)
        @loaded = true
        extra = @kernel.tools.map(&:name) - Config::TOOLS
        @names.replace(@choice.tools(extra))
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
