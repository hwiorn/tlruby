# frozen_string_literal: true

require_relative "../llm/effort"
require_relative "../modes/print"
require_relative "../session/branches"
require_relative "../on_demand"
require_relative "../session/store"
require_relative "../tui/builtin_commands"
require_relative "../tui/pickers"
require_relative "choice"
require_relative "live_sessions"
require_relative "live_skills"

module TLRuby
  module CLI
    # What a running screen changes under the conversation: the model, its
    # thinking level and the session. A change reaches the run that is going on.
    # Files are read with the fiber blocking: in the reactor's way of reading,
    # Ruby warns about IO::Buffer on the screen.
    class Live
      # @dynamic model, thinking, mcp
      attr_reader :model, :thinking, :mcp

      def policy
        @kernel.service("policy")
      rescue Kernel::PluginError
        nil
      end

      def children
        @kernel.service("children")
      rescue Kernel::PluginError
        nil
      end
      # What the catalog knows of the model asked, nil when nothing.
      # @dynamic spec
      attr_reader :spec

      # +chosen+ and +setup+ are what the run started with, +folder+ is where
      # the sessions are kept, or nil without one, and +notice+ is told what the
      # user should know. +key_source+ names where the key was read from, and
      # +instructions+ lists the instruction files that were read, for /status.
      # +resources+ are the skills and prompt templates.
      def initialize(args, config:, choice:, kernel:, chosen:, setup:, folder:, custom:, append:, limits:, retries:,
                     home:, warnings:, notice:, key_source:, instructions:, resources:, agent: nil, reporter: nil, mcp: nil)
        @mcp = mcp
        @reporter = reporter
        @args = args
        @config = config
        @choice = choice
        @resources = resources
        @kernel = kernel
        provider, id = chosen
        @model = TUI::Pickers::Model.new(provider, id)
        @spec = setup.spec
        @key_source = key_source
        # What auth.json and models.json held when a key was last looked for.
        @looked = config.keys_stamp
        @instructions = instructions
        @client = kernel.service("llm") #: Modes::Print::_Provided
        @thinking = setup.thinking
        @asked = setup.asked
        # The level a change of model tries to keep.
        @wanted = @asked || (@thinking unless @thinking == "off")
        @prompt = setup.system_prompt
        @folder = folder
        @home = home
        # The profile's folder, where the sessions of other folders are.
        @profile_folder = agent
        # With --resume, what --model and --name say is for the session that is
        # still to be chosen.
        @choosing = args.resume? && !args.resume
        @name = (args.name if @choosing)
        @cwd = Dir.pwd
        @custom = custom
        @append = append
        @limits = limits
        @retries = retries
        @warnings = warnings
        @notice = notice
        @session = kernel.service("session") #: Session::Store
        @agent = nil #: Agent::Loop?
        @gate = LLM::Limit::Gate.new
        files = choice.file_plugins
        require_relative "../hot_reload"
        @hot_reload = HotReload.new(on_notify: ->(msg) { @notice&.call(msg) })
        if files && !args.no_approve?
          require_relative "../project_code"
          @project_code = ProjectCode.new(cwd: @cwd, home: home, folder: agent, files: files, kernel: kernel,
                                          hooks: !config.disable_all_hooks, notice: notice)
        end
      end

      def next_executable_question
        refresh_executables if @choice.file_plugins&.refresh
        code = @project_code
        if code
          before = code.revision
          @project_question = code.question
          refresh_executables if before != code.revision
          return @project_question if @project_question
        end
        mcp_question
      end

      def hot_reload_check!
        refreshed = false
        file_plugins = @choice.file_plugins
        if file_plugins
          refreshed = @hot_reload.guard("live_plugins") { file_plugins.refresh }
          refresh_executables if refreshed
        end
        result = @hot_reload.check!
        refreshed || !result.reloaded.empty?
      end

      def answer_executable(yes)
        if @project_question
          @project_question = nil
          code = @project_code or return
          before = code.revision
          code.answer(yes)
          refresh_executables if code.revision != before
        else
          answer_mcp(yes)
        end
      end

      # The session, what was said in it and the loop that goes on with it.
      def tasks
        @kernel.service("tasks") if @kernel.plugins.include?("timer")
      end

      def start
        setup = Modes::Print::Setup.new(system_prompt: @prompt, thinking: @thinking, asked: @asked, images: [],
                                        spec: @spec, compaction: @config.compaction, todo: @config.todo)
        session, history, agent = Modes::Print.start(@model.id, @kernel, limits: @limits, retries: @retries,
                                                                         setup: setup, notice: @notice,
                                                                         client: @client, mode: :screen)
        @session = session
        @mcp_requested = false
        @agent = agent
        agent.gate = @gate
        @reporter&.log&.session_id = session.id
        [session, history, agent]
      end

      # Project server consent is independent of the answer about skills.
      def mcp_question = @mcp&.question

      def answer_mcp(yes) = @mcp&.answer(yes)

      # Whether the model in use was given a key.
      def keyed? = !@key_source.nil?

      # Whether a message can be sent. Without a key, the files that hold keys
      # are looked into again when one was saved since the last look. +again+,
      # which is the user sending, looks also with nothing saved: a key command
      # that failed, as of a locked password store, is asked once more.
      def ready?(again: false)
        return true if keyed?

        reread
        return false if @looked == @config.keys_stamp && !again

        @looked = @config.keys_stamp
        find_key
      end

      # Reads auth.json and models.json again while there is no key.
      def reread
        @config.reread_keys.each { |text| @notice.call(text) } unless keyed?
      end

      # Whether it is for the user to choose among providers that have a key.
      def several? = !keyed? && @choice.several?(@model.provider)

      def no_key = @choice.no_key(@model.provider)

      # The models of the providers that have a key.
      def models
        listed = @config.catalog.available { |provider| @choice.keyed?(provider) }
        listed.map { |spec| TUI::Pickers::Model.new(spec.provider, spec.id) }
      end

      def use_model(model, source: "set")
        before = [@spec, @thinking] #: [Models::Model?, String?]
        spec, client, connection = reach(model.provider, model.id)
        Fiber.blocking { take(model, spec, client, level_for(spec, connection), connection.key_source) }
        change
        @session.change_model(provider: model.provider, model: model.id, thinking: @thinking)
        if !@config.default_model && @kernel.service?("children")
          @kernel.service("children").default_model = "#{model.provider}/#{model.id}"
        end
        tell_selected(before, source)
      end

      # What the program runs with, as /status and /usage show it.
      def about
        prompt = @prompt
        added = [@resources.skills.listing, (SystemPrompt.size_line(prompt) if prompt)].compact.join("\n")
        TUI::BuiltinCommands::About.new(provider: @model.provider, model: @model.id, thinking: @thinking,
                                        key_source: @key_source, context_window: @spec&.context_window, folder: @cwd,
                                        instructions: @instructions, skills: added)
      end

      # Whether a reply of +usage+ by this model truly cost nothing: a price
      # that is known and comes to nothing.
      def free_reply?(provider, id, usage) = @config.catalog.model(provider, id)&.cost_of(usage)&.fetch(:total) == 0

      # The to-do list of this run, and whether it is shown above the input box.
      def todo_board
        return unless @kernel.plugins.include?("todo")

        @kernel.service("todo") #: Todo::Board
      end

      def todo_panel? = @config.todo.panel

      def thinking_levels
        listed = listed(@spec)
        listed ? listed.thinking_levels : LLM::Effort::LEVELS
      end

      def use_thinking(level)
        before = [@spec, @thinking] #: [Models::Model?, String?]
        @asked = @wanted = level
        listed = listed(@spec)
        @thinking = listed ? listed.clamp_thinking(level) : level
        change
        @session.start(provider: @model.provider, model: @model.id, thinking: @thinking, asked: level)
        tell_selected(before, "set")
      end

      # A session with nothing in it yet.
      def fresh
        folder = written
        return Session::Store.memory(cwd: @cwd) unless folder

        Fiber.blocking { Session::Store.create(folder, cwd: @cwd, warnings: @warnings) }
      end

      def open(path) = Fiber.blocking { Session::Store.open(path, cwd: @cwd, warnings: @warnings) }

      # The new session that goes on before the entry +id+, and what was said
      # there.
      def fork(id)
        Fiber.blocking { Session::Branches.fork(@session, id, cwd: @cwd, warnings: @warnings, folder: written) }
      end

      # The sessions of this folder or, with +everywhere+, of every folder, in
      # +order+ (:used or :created), or nil where none are kept.
      def saved(everywhere: false, order: :used)
        folder = @folder or return
        folder = File.realpath(folder) if File.directory?(folder)
        Session::List.browse(folder, cwd: @cwd, chosen: !@choice.session_folder.nil?, everywhere: everywhere,
                                     order: order, taken: @resources.taken)
      end

      # What was saved for this folder, newest first.
      def sessions = Fiber.blocking { saved&.all || Array.new }

      # The file of the session +argument+ names, looked up as --resume does.
      def find(argument)
        folder = @folder if @choice.session_folder
        Fiber.blocking do
          Session::List.find(argument, home: @home, cwd: @cwd, folder: folder, agent: @profile_folder)
        end
      end

      # Goes on with +store+, with the model it was held with, and releases the
      # session in use. When that fails, +store+ is closed and nothing changes.
      def switch(store)
        Fiber.blocking do
          before = [@spec, @thinking] #: [Models::Model?, String?]
          restored = take_over(store)
          adopt(store, restored)
          name = @name
          store.rename(name) if name
          @name = nil
          @choosing = false
          started = start
          tell_selected(before, "restore")
          started
        end
      end

      # Goes on from the entry +id+ of the session in use.
      def go_back(id)
        moved = id != @session.leaf_id
        @session.move_to(id)
        tasks&.close if moved
        Fiber.blocking { start }
      end

      private

      # Tells the hooks of a model or a thinking level other than the one
      # +before+, as [spec, level].
      def tell_selected(before, source)
        spec, level = before
        now = @spec
        thinking = @thinking
        events = @kernel.registry.pi
        events.thinking_level_select(thinking, level) if thinking && level
        events.model_select(now, spec, source) if now && now != spec
      end

      # Where new sessions are written, or nil when they are kept in memory.
      def written = (@folder unless @args.no_session?)

      # The catalog's word on a model, when it lists it.
      def listed(spec) = (spec if spec && !spec.note)

      def reach(provider, id)
        spec = @config.catalog.model(provider, id)
        connection = @choice.connection(provider, keyed: true, model: spec)
        raise Refused, @choice.missing_key(provider) unless connection.key

        [spec, client_of(provider, spec, connection), connection]
      end

      def client_of(provider, spec, connection)
        clients = @kernel.service("llm_clients") #: LLM::Clients
        clients.build(provider: provider, api: connection.api, key: connection.key.to_s,
                      base_url: connection.base_url, images: !spec || spec.images?) #: Modes::Print::_Provided
      end

      # Takes the key that is there now, for the model in use or, for a user who
      # named none, for the model of the one other provider that has a key.
      def find_key
        from = [@model.provider, @model.id, nil] #: [String, String, String?]
        to = @choice.stand_in(from)
        provider, id = to
        spec = @config.catalog.model(provider, id.to_s)
        connection = @choice.connection(provider, keyed: true, model: spec)
        return false unless connection.key

        client = client_of(provider, spec, connection)
        stands_in = to != from
        @choice.say_stand_in(from, to) if stands_in
        model = TUI::Pickers::Model.new(provider, id.to_s)
        level = stands_in ? level_for(spec, connection) : @thinking
        Fiber.blocking { take(model, spec, client, level, connection.key_source) }
        change
        @session.change_model(provider: provider, model: id.to_s, thinking: @thinking) if stands_in
        true
      end

      def level_for(spec, connection)
        listed = listed(spec)
        wanted = @wanted
        wanted ||= @config.default_thinking || "medium" if connection.official? && listed&.reasoning?
        listed && wanted ? listed.clamp_thinking(wanted) : wanted
      end

      def take(model, spec, client, thinking, key_source)
        @model = model
        @spec = spec
        @client = client
        @thinking = thinking
        @key_source = key_source
        @prompt = prompt_for(model)
      end

      def refresh_executables
        @prompt = prompt_for(@model)
        change
      end

      def prompt_for(model)
        tools = @kernel.service("tools") #: Tools::Pipeline
        @choice.system_prompt([model.provider, model.id, nil], tools.tools.map(&:name), custom: @custom,
                                                                                       append: @append,
                                                                                       tell: false).text
      end

      def change
        @agent&.change(client: @client, model: @model.id, thinking: @thinking, spec: @spec, system_prompt: @prompt)
      end

      # What +store+ was held with, ready to be taken up, or nil for a new one
      # and for a model that cannot be asked.
      def restored(store)
        provider, id = store.model
        return unless provider && id && !(@choosing && @args.model)

        unless @config.catalog.providers.include?(provider) && @choice.keyed?(provider)
          # The model in use is kept without a word.
          return if provider == @model.provider && id == @model.id

          @notice.call("warning: the session used #{provider}/#{id}, which tlruby cannot use, " \
                       "so #{@model.id} is kept")
          return
        end
        spec, client, connection = reach(provider, id)
        level, asked = @choice.thinking(connection, [provider, id, nil], used: store.thinking,
                                                                         asked_before: store.asked_thinking)
        [TUI::Pickers::Model.new(provider, id), spec, client, level, asked, connection.key_source]
      end

      def take_over(store)
        restored = restored(store)
        # Writes what the last run of it was cut off in, while the one in use is
        # still held.
        store.resume
        tasks&.close
        @kernel.unload("session")
        @kernel.load(Session::Plugin.new(store, warnings: @warnings))
        restored
      rescue StandardError
        store.close
        raise
      end

      def adopt(store, restored)
        @session = store
        return unless restored

        model, spec, client, level, asked, key_source = restored
        @asked = asked || store.asked_thinking
        take(model, spec, client, level, key_source)
      end
    end
  end
end
