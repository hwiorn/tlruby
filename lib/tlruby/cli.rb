# frozen_string_literal: true

module TLRuby
  # The `tlruby` command. Returns the process exit code.
  module CLI
    USAGE = "usage: tlruby --version"
    # Pi's default Anthropic model.
    DEFAULT_MODEL = "claude-opus-5-5"

    class Options
      # @dynamic model, messages
      attr_reader :model, :messages

      def initialize(model:, messages:)
        @model = model
        @messages = messages
      end
    end

    def self.run(argv, out: $stdout, err: $stderr, input: $stdin, env: ENV)
      if argv == ["--version"]
        out.puts "tlruby #{VERSION}"
        return 0
      end

      options = parse(argv)
      unless options
        err.puts USAGE
        return 1
      end

      print_mode(options, out: out, err: err, input: input, env: env)
    rescue Interrupt
      130
    rescue StandardError => error
      err.puts error.message
      1
    end

    # Reads `-p` the way Pi does. Returns nil for what tlruby cannot do yet.
    def self.parse(argv)
      model = DEFAULT_MODEL
      messages = [] #: Array[String]
      print = false
      rest = argv.map { |argument| text(argument) }
      while (argument = rest.shift)
        case argument
        when "-p", "--print" then print = true
        when "--model"
          value = rest.shift
          return nil unless value

          model = value
        else
          return nil if argument.start_with?("@") || (argument.start_with?("-") && !argument.start_with?("---"))

          messages << argument
        end
      end
      Options.new(model: model, messages: messages) if print
    end

    # Loaded here, so `--version` needs none of it.
    def self.print_mode(options, out:, err:, input:, env:)
      require_relative "llm/anthropic"
      require_relative "modes/print"
      require_relative "tools/read"

      kernel = Kernel.new(warnings: err)
      begin
        kernel.load(LLM::Anthropic::Plugin.new(env))
        kernel.load(Tools::Pipeline::Plugin.new)
        kernel.load(Tools::Read::Plugin.new)
        Modes::Print.run(prompts(options.messages, input), model: options.model, kernel: kernel, out: out, err: err)
      ensure
        kernel.plugins.reverse_each { |name| kernel.unload(name) }
      end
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

    private_class_method :parse, :print_mode, :prompts, :text
  end
end
