# frozen_string_literal: true

# The order of the startup steps, the choice of the mode, the model and the
# thinking level, the @file texts and the first message are adapted from Pi
# (packages/coding-agent/src/main.ts, cli/file-processor.ts,
# cli/initial-message.ts, core/model-resolver.ts and core/sdk.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "cli/args"

module TLRuby
  # The `tlruby` command. Returns the process exit code.
  module CLI
    # Pi's default models.
    DEFAULT_MODEL = "claude-opus-5-5"
    DEFAULT_MODELS = { "anthropic" => DEFAULT_MODEL, "openai" => "gpt-6.2-sol" }.freeze
    # The providers a model reference may name, as in Pi's "provider/model".
    PROVIDERS = %w[anthropic openai].freeze
    # Pi finds a bare model name in its catalog. tlruby has none: these starts
    # name the provider, and any other name needs one.
    MODEL_NAMES = { "anthropic" => /\Aclaude/, "openai" => /\A(?:gpt-|chatgpt-|o\d)/ }.freeze
    # The tools the model is offered unless another choice is made, as in Pi.
    DEFAULT_TOOLS = %w[read bash edit write].freeze
    # Something wrong with what was asked for, found before anything is sent.
    class Refused < StandardError
    end

    # The plugin that runs tools, over those the model is offered. Every tool
    # stays registered with the kernel; one not chosen is not sent and not run.
    class ChosenTools
      class Registry
        def initialize(context, names)
          @context = context
          @names = names
        end

        def tools = @context.tools.select { |tool| @names.include?(tool.name) }

        def hooks(event) = @context.hooks(event)
      end

      def initialize(names, asker: nil)
        @names = names
        @asker = asker
      end

      def name = "tools"

      def apply(context)
        context.service("tools", Tools::Pipeline.new(Registry.new(context, @names), asker: @asker))
      end
    end

    # One run of the command on the screen, in print mode or in JSON mode.
    class Start
      # +screen+ says to open the full screen; +plugins+ are loaded after the
      # built-in ones.
      def initialize(args, out:, err:, input:, env:, tools:, limits:, retries:, plugins: [], screen: false)
        @args = args
        @out = out
        @err = err
        @input = input
        @env = env
        @tools = tools
        @limits = limits
        @retries = retries
        @home = env["HOME"].to_s
        @plugins = plugins
        @app = nil #: TUI::App?
        @notices = nil #: TUI::Notices?
        return unless screen

        require_relative "tui/app"
        # From here on a warning goes where the screen can show it.
        @err = @notices = TUI::Notices.new(err)
      end

      # The session is opened first, and the rest runs in its directory, so
      # that the tools work where the conversation did. What the command line
      # names is read before, from where it was typed.
      def call
        require_relative "cli/choice"
        here = Dir.pwd
        attached, images = files
        prompts = prompts(attached)
        custom = Choice.prompt_text(@args.system_prompt)
        append = @args.append_system_prompt.filter_map { |given| Choice.prompt_text(given) }
        config = load_config
        session = open_session(config)
        begin
          in_folder_of(session) do
            config = load_config unless Dir.pwd == here
            run(config, session, prompts, images, custom, append)
          end
        ensure
          session.close
        end
      end

      private

      def load_config
        Config.load(home: @home, cwd: Dir.pwd, env: @env, project: !@args.no_approve?)
      end

      def run(config, session, prompts, images, custom, append)
        choice = Choice.new(@args, config: config, home: @home, cwd: Dir.pwd, tools: @tools, warnings: @err)
        config.notices.each { |notice| choice.say(notice) }
        name = @args.name
        session.rename(name) if name
        chosen = choice.model(session.model)
        provider, = chosen
        # The screen is not opened only to fail at the first message.
        needed = !@notices.nil? || !prompts.empty?
        connection = choice.connection(provider, keyed: needed)
        if needed && !connection.key
          choice.say(choice.missing_key(provider))
          return 1
        end

        asker = ->(question, call) { @app&.ask(question, call) || false } if @notices
        kernel = CLI.boot(choice.environment(provider, connection), warnings: @err, tools: choice.tools,
                                                                     provider: provider, asker: asker)
        begin
          kernel.load(Session::Plugin.new(session, warnings: @err))
          @plugins.each { |plugin| kernel.load(plugin) }
          setup = setup(choice, session, kernel, connection, chosen, custom, append, images)
          limits = @limits || config.limits
          retries = @retries || config.retry
          if @notices
            motion = TUI::Motion.new(@env, strength: config.motion)
            show(prompts, chosen[1], kernel, setup, limits: limits, retries: retries, motion: motion)
          else
            converse(prompts, chosen[1], kernel, setup, limits: limits, retries: retries)
          end
        ensure
          kernel.plugins.reverse_each { |plugin| kernel.unload(plugin) }
        end
      end

      def setup(choice, session, kernel, connection, chosen, custom, append, images)
        pipeline = kernel.service("tools") #: Tools::Pipeline
        prompt = choice.system_prompt(chosen, pipeline.tools.map(&:name), custom: custom, append: append)
        level, asked = choice.thinking(connection, chosen, used: session.thinking,
                                                           asked_before: session.asked_thinking)
        choice.tell(chosen, connection, prompt)
        # The full screen lists them itself, unless --verbose has said them.
        @listing = SystemPrompt::Instructions.listing(prompt.files) unless @args.verbose?
        Modes::Print::Setup.new(system_prompt: prompt.text, thinking: level, asked: asked, images: images)
      end

      def converse(prompts, model, kernel, setup, limits:, retries:)
        mode = if @args.mode == "json"
                 require_relative "modes/json"
                 Modes::Json
               else
                 Modes::Print
               end
        introduce
        mode.run(prompts, model: model, kernel: kernel, out: @out, err: @err, limits: limits, retries: retries,
                          setup: setup)
      end

      # The first run says once that tools run without asking.
      def introduce
        require_relative "cli/first_run"
        first = FirstRun.new(@home)
        return unless first.due?

        @err.puts FirstRun::NOTICE
        failed = first.record
        @err.puts failed if failed
      end

      # The full screen, until the user leaves it.
      def show(prompts, model, kernel, setup, limits:, retries:, motion:)
        app = @app = TUI::App.new(cwd: Dir.pwd, model: model, thinking: setup.thinking, home: @home,
                                keys: TUI::Keybindings.load(@home, @env), motion: motion)
        session, history, agent = Modes::Print.start(model, kernel, limits: limits, retries: retries, setup: setup,
                                                                    notice: ->(text) { app.notice(text) })
        contents = prompts.map { |prompt| [LLM::Text.new(prompt)] } #: Array[Array[LLM::Text | LLM::Image]]
        contents.first&.concat(setup.images)
        # untyped: at a terminal the input is an IO, which can be waited for.
        keys = @input #: untyped
        notices = @notices #: TUI::Notices
        app.run(TUI::Screen.new(@env), keys, agent: agent, session: session, history: history, prompts: contents,
                                             notices: notices, first_run: FirstRun.new(@home),
                                             context: @listing)
      rescue StandardError => error
        # The terminal is restored by now, and the text may come from anywhere.
        raise Refused, TUI.clean(error.message)
      end

      # As in Pi, --no-session wins over --session.
      def open_session(config)
        cwd = Dir.pwd
        id = @args.session_id
        return Session::Store.memory(cwd: cwd, id: id) if @args.no_session?

        given = @args.session_dir
        folder = given ? File.expand_path(given) : config.session_dir
        dir = folder || (Session::Store.folder(@home, cwd) unless @home.empty?)
        return fork_session(cwd, folder, dir) if @args.fork

        # An empty name is no name, as in Pi.
        argument = @args.session.to_s
        unless argument.empty?
          path = Session::Store.find(argument, home: @home, cwd: cwd, folder: folder)
          return Session::Store.open(path, cwd: cwd, warnings: @err)
        end
        dir ? session_in(dir, cwd, id) : unsaved(cwd, id)
      end

      def unsaved(cwd, id)
        @err.puts "warning: HOME is not set, so this conversation is not saved"
        Session::Store.memory(cwd: cwd, id: id)
      end

      # The session --session-id or --continue names in +dir+, or a new one.
      def session_in(dir, cwd, id)
        found = if id then Session::Store.local(dir, id, cwd: cwd)
                elsif @args.continue? then Session::Store.recent(dir, cwd: cwd)
                end
        return Session::Store.open(found, cwd: cwd, warnings: @err) if found

        @err.puts "Warning: No project session found with id '#{id}'; creating a new session with that id." if id
        Session::Store.create(dir, cwd: cwd, warnings: @err, id: id)
      end

      def fork_session(cwd, folder, dir)
        id = @args.session_id
        raise Refused, "Session already exists with id '#{id}'" if id && dir && Session::Store.local(dir, id, cwd: cwd)

        source = Session::Store.find(@args.fork.to_s, home: @home, cwd: cwd, folder: folder)
        Session::Store.fork(source, cwd: cwd, warnings: @err, folder: dir, id: id)
      end

      def in_folder_of(session)
        folder = session.cwd
        return yield if !folder || folder == Dir.pwd

        unless File.directory?(folder)
          raise Session::Error, "Stored session working directory does not exist: #{folder}\n" \
                                "Session file: #{session.path}\nCurrent working directory: #{Dir.pwd}"
        end

        Dir.chdir(folder) { yield }
      end

      # Piped text and the @files go in front of the first message, as in Pi.
      def prompts(attached)
        piped = @input.tty? ? "" : CLI.text(@input.read).strip
        first, *others = @args.messages
        initial = "#{piped}#{attached}#{first}"
        initial.empty? ? others : [initial, *others]
      end

      # The text for the @files of the command line, and the images among them.
      def files
        text = +""
        images = [] #: Array[LLM::Image]
        return [text, images] if @args.file_args.empty?

        require_relative "image"
        require_relative "tools/path"
        require_relative "tools/read"
        @args.file_args.each { |given| attach(given, text, images) }
        [text, images]
      end

      def attach(given, text, images)
        _, path = Tools::Path.find(given, Dir.pwd)
        raise Refused, "File not found: #{path}" unless File.exist?(path)
        return if File.empty?(path)

        type = Tools::Read.image_type(File.binread(path, Tools::Read::SNIFF_BYTES).to_s)
        content = type ? picture(path, type, images) : "\n#{plain(File.binread(path))}\n"
        text << "<file name=\"#{CLI.text(path)}\">#{content}</file>\n"
      rescue SystemCallError => error
        raise Refused, "Could not read file #{given}: #{error.message}"
      end

      def plain(bytes) = bytes.force_encoding(Encoding::UTF_8).scrub.delete_prefix("\uFEFF")

      # Adds the image and returns what its file tag says.
      def picture(path, type, images)
        prepared = Image.prepare_file(path, type)
        image = prepared.image
        images << image if image
        prepared.note.to_s
      end
    end

    def self.run(argv, out: $stdout, err: $stderr, input: $stdin, env: ENV, tools: DEFAULT_TOOLS, limits: nil,
                 retries: nil, plugins: [])
      args = Args.parse(argv.map { |argument| text(argument) })
      args.warnings.each { |warning| err.puts "Warning: #{warning}" }
      unless args.errors.empty?
        args.errors.each { |error| err.puts "Error: #{error}" }
        return 1
      end
      return about(args, out) if args.version? || args.help?
      if args.acp?
        return serve_acp(args, err: err, env: env, tools: tools, limits: limits, retries: retries, plugins: plugins)
      end

      # As in Pi: print mode when asked for, and whenever input or output is
      # not a terminal.
      screen = !(args.mode == "json" || args.print? || !terminal?(input) || !terminal?(out))
      Start.new(args, out: out, err: err, input: input, env: env, tools: tools, limits: limits, retries: retries,
                      plugins: plugins, screen: screen).call
    rescue Interrupt
      130
    rescue Refused => error
      err.puts "Error: #{error.message}"
      1
    rescue StandardError => error
      err.puts error.message
      1
    end

    # Loaded here, so `--version` needs none of it.
    def self.serve_acp(args, err:, env:, tools:, limits:, retries:, plugins:)
      refused = beside_acp(args)
      unless refused.empty?
        refused.each { |named| err.puts "Error: #{named} cannot be used with --acp" }
        return 1
      end

      require_relative "acp/agent"
      ACP::Agent.serve(args: args, env: env, tools: tools, limits: limits, retries: retries, plugins: plugins)
    end

    # What only a run with a prompt of its own can use.
    def self.beside_acp(args)
      { "--print" => args.print?, "--mode" => args.mode, "--continue" => args.continue?, "--session" => args.session,
        "--session-id" => args.session_id, "--fork" => args.fork, "--name" => args.name,
        "messages" => !args.messages.empty?, "@files" => !args.file_args.empty? }.select { |_, given| given }.keys
    end

    # A kernel with every built-in plugin loaded, +tools+ naming what the model
    # is offered and working in +cwd+. +asker+ answers a plugin's questions
    # about a call. Loaded here, so `--version` needs none of it.
    def self.boot(env, warnings:, tools: DEFAULT_TOOLS, provider: "anthropic", cwd: Dir.pwd, asker: nil)
      require_relative "tools/pipeline"
      # In the order the tools are registered and offered.
      %w[read bash edit write grep find ls].each { |tool| require_relative "tools/#{tool}" }

      kernel = Kernel.new(warnings: warnings)
      kernel.load(llm_plugin(provider, env))
      kernel.load(ChosenTools.new(tools, asker: asker))
      [Tools::Read::Plugin, Tools::Bash::Plugin, Tools::Edit::Plugin, Tools::Write::Plugin,
       Tools::Grep::Plugin, Tools::Find::Plugin, Tools::Ls::Plugin].each { |plugin| kernel.load(plugin.new(cwd: cwd)) }
      kernel
    end

    def self.llm_plugin(provider, env)
      if provider == "openai"
        require_relative "llm/openai_responses"
        LLM::OpenAIResponses::Plugin.new(env)
      else
        require_relative "llm/anthropic"
        LLM::Anthropic::Plugin.new(env)
      end
    end

    def self.about(args, out)
      args.version? ? out.puts("tlruby #{VERSION}") : out.write(Args::HELP)
      0
    end

    def self.terminal?(stream) = stream.respond_to?(:tty?) && stream.tty?

    # Arguments and input are UTF-8 whatever the locale says.
    def self.text(bytes) = bytes.dup.force_encoding(Encoding::UTF_8).scrub("")

    private_class_method :serve_acp, :beside_acp, :llm_plugin, :about, :terminal?
  end
end

