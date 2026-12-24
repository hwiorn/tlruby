# frozen_string_literal: true

module TLRuby
  # The `tlruby` command. Returns the process exit code.
  module CLI
    USAGE = "usage: tlruby --version"
    # Pi's default Anthropic model.
    DEFAULT_MODEL = "claude-opus-5-5"
    # The providers a model reference may name, as in Pi's "provider/model".
    PROVIDERS = %w[anthropic openai].freeze
    # The tools the model is offered unless another choice is made, as in Pi.
    DEFAULT_TOOLS = %w[read bash edit write].freeze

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

    class Options
      # @dynamic model, messages, session, no_session
      attr_reader :model, :messages, :session, :no_session

      def initialize(model:, messages:, session:, no_session:)
        @model = model
        @messages = messages
        @session = session
        @no_session = no_session
      end
    end

    def self.run(argv, out: $stdout, err: $stderr, input: $stdin, env: ENV, tools: DEFAULT_TOOLS, limits: nil,
                 retries: nil, plugins: [])
      if argv == ["--version"]
        out.puts "tlruby #{VERSION}"
        return 0
      end
      return serve_acp(env: env, tools: tools, limits: limits, retries: retries, plugins: plugins) if argv == ["--acp"]

      options = parse(argv)
      unless options
        err.puts USAGE
        return 1
      end

      print_mode(options, out: out, err: err, input: input, env: env, tools: tools, limits: limits,
                          retries: retries)
    rescue Interrupt
      130
    rescue StandardError => error
      err.puts error.message
      1
    end

    # Reads `-p` the way Pi does. Returns nil for what tlruby cannot do yet.
    def self.parse(argv)
      model = nil #: String?
      session = nil #: String?
      messages = [] #: Array[String]
      print = false
      no_session = false
      rest = argv.map { |argument| text(argument) }
      while (argument = rest.shift)
        case argument
        when "-p", "--print" then print = true
        when "--no-session" then no_session = true
        when "--model", "--session"
          value = rest.shift
          return nil unless value

          argument == "--model" ? model = value : session = value
        else
          return nil if argument.start_with?("@") || (argument.start_with?("-") && !argument.start_with?("---"))

          messages << argument
        end
      end
      Options.new(model: model, messages: messages, session: session, no_session: no_session) if print
    end

    # Loaded here, so `--version` needs none of it.
    def self.serve_acp(env:, tools:, limits:, retries:, plugins:)
      require_relative "acp/agent"
      ACP::Agent.serve(env: env, tools: tools, limits: limits, retries: retries, plugins: plugins)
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

    # The session is opened first, and the rest runs in its directory, so that
    # the tools work where the conversation did.
    def self.print_mode(options, out:, err:, input:, env:, tools:, limits:, retries:)
      require_relative "modes/print"

      session = open_session(options, env["HOME"].to_s, err)
      begin
        in_folder_of(session) do
          provider, model = model_for(options, session, err)
          kernel = boot(env, warnings: err, tools: tools, provider: provider)
          begin
            kernel.load(Session::Plugin.new(session, warnings: err))
            Modes::Print.run(prompts(options.messages, input), model: model, kernel: kernel, out: out, err: err,
                                                               limits: limits, retries: retries)
          ensure
            kernel.plugins.reverse_each { |name| kernel.unload(name) }
          end
        end
      ensure
        session.close
      end
    end

    # As in Pi, --no-session wins over --session.
    def self.open_session(options, home, err)
      cwd = Dir.pwd
      return Session::Store.memory(cwd: cwd) if options.no_session

      # An empty name is no name, as in Pi.
      argument = options.session.to_s
      if !argument.empty?
        path = Session::Store.find(argument, home: home, cwd: cwd)
        Session::Store.open(path, cwd: cwd, warnings: err)
      elsif home.empty?
        err.puts "warning: HOME is not set, so this conversation is not saved"
        Session::Store.memory(cwd: cwd)
      else
        Session::Store.create(Session::Store.folder(home, cwd), cwd: cwd, warnings: err)
      end
    end

    def self.in_folder_of(session)
      folder = session.cwd
      return yield if !folder || folder == Dir.pwd

      unless File.directory?(folder)
        raise Session::Error, "Stored session working directory does not exist: #{folder}\n" \
                              "Session file: #{session.path}\nCurrent working directory: #{Dir.pwd}"
      end

      Dir.chdir(folder) { yield }
    end

    # The provider and model to talk to. A resumed conversation keeps both
    # unless --model names another.
    def self.model_for(options, session, err)
      named = options.model
      return reference(named) if named

      provider, model = session.model
      return ["anthropic", DEFAULT_MODEL] unless provider && model
      return [provider, model] if PROVIDERS.include?(provider)

      err.puts "warning: the session used #{provider}/#{model}, which tlruby cannot use yet, " \
               "so #{DEFAULT_MODEL} is used"
      ["anthropic", DEFAULT_MODEL]
    end

    # "openai/gpt-6.2-sol" is that model of that provider. Without a provider
    # tlruby knows, the whole text is a model of Anthropic's.
    def self.reference(text)
      provider, model = text.split("/", 2)
      provider && model && PROVIDERS.include?(provider) ? [provider, model] : ["anthropic", text]
    end

    # Piped text goes in front of the first message, as in Pi.
    def self.prompts(messages, input)
      piped = input.tty? ? "" : text(input.read).strip
      first, *others = messages
      initial = "#{piped}#{first}"
      initial.empty? ? others : [initial, *others]
    end

    # Arguments and input are UTF-8 whatever the locale says.
    def self.text(bytes) = bytes.dup.force_encoding(Encoding::UTF_8).scrub("")

    private_class_method :parse, :serve_acp, :llm_plugin, :print_mode, :open_session, :in_folder_of, :model_for, :reference,
                         :prompts, :text
  end
end
