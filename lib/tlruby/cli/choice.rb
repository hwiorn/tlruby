# frozen_string_literal: true

# The choice of the model and of the thinking level is adapted from Pi
# (packages/coding-agent/src/core/model-resolver.ts and core/sdk.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../modes/print"

module TLRuby
  module CLI
    # What one run, or one session of an editor's, starts with: the command line
    # over the settings of its folder.
    class Choice
      # A --system-prompt or --append-system-prompt that names a file stands for
      # its content, as in Pi.
      def self.prompt_text(given)
        return given unless given && File.file?(given)

        File.binread(given).force_encoding(Encoding::UTF_8).scrub.delete_prefix("\uFEFF")
      end

      # +tools+ are those offered when nothing chooses others, and +warnings+
      # takes what the user should know.
      def initialize(args, config:, home:, cwd:, tools:, warnings:)
        @args = args
        @config = config
        @home = home
        @cwd = cwd
        @base = tools
        @warnings = warnings
      end

      def say(line)
        @warnings.puts(Modes::Print.clean(line))
      end

      # --model, then the +previous+ one of the session, then the settings'.
      def model(previous)
        named = @args.model
        return reference(named, @args.provider, @config.default_provider) if named

        provider, model = previous
        if provider && model
          return [provider, model, nil] if PROVIDERS.include?(provider)

          say("warning: the session used #{provider}/#{model}, which tlruby cannot use yet, " \
              "so #{DEFAULT_MODEL} is used")
          return ["anthropic", DEFAULT_MODEL, nil]
        end
        configured
      end

      def connection(provider, keyed: true)
        @config.connection(provider, api_key: @args.api_key, keyed: keyed)
      end

      def missing_key(provider)
        "No API key for provider: #{provider}. Set #{Config::KEY_VARIABLES.fetch(provider)}, add it to " \
          "~/.tlruby/agent/auth.json, or pass --api-key with --model."
      end

      # What the provider's plugin reads in place of the environment. ENV itself
      # stays as it was, so the commands the model runs see no key from a file
      # or from --api-key.
      def environment(provider, connection)
        prefix = provider.upcase
        { "#{prefix}_API_KEY" => connection.key.to_s, "#{prefix}_BASE_URL" => connection.base_url,
          "OPENAI_API" => (connection.api if provider == "openai") }
      end

      # Pi's order: the settings, --no-tools, --tools, then --exclude-tools.
      def tools
        chosen = Config.choose_tools(@config.default_tools, @base)
        chosen = chosen.take(0) if @args.no_tools? || @args.no_builtin_tools?
        chosen = Config.choose_tools(@args.tools, chosen)
        excluded = @args.exclude_tools.to_a
        chosen.reject { |name| excluded.any? { |pattern| File.fnmatch(pattern, name) } }
      end

      # The level to ask for, and the one the user named on the command line.
      # +used+ and +asked_before+ are those of the session.
      #
      # Sending thinking fields to a model that takes none is an error. So a
      # level nobody asked for goes only to a model known to reason, on its
      # provider's own address; elsewhere only what the user asked for by name
      # or in their own settings goes out.
      def thinking(connection, chosen, used: nil, asked_before: nil)
        provider, model, suffix = chosen
        asked = @args.thinking || suffix
        known = connection.official? &&
                (provider == "openai" ? LLM::OpenAIModels.reasoning?(model) : LLM::Effort.claude_reasons?(model))
        level = if known
                  asked || used || @config.default_thinking || "medium"
                else
                  asked || asked_before || @config.user_thinking
                end
        [level, asked]
      end

      # +names+ are the tools that are on, +custom+ and +append+ the texts of
      # the command line.
      def system_prompt(chosen, names, custom:, append:)
        provider, model, = chosen
        agent_dir = File.join(@home, ".tlruby", "agent") unless @home.empty?
        prompt = SystemPrompt.build(cwd: @cwd, agent_dir: agent_dir, tools: names, model: model, provider: provider,
                                    custom: custom, append: append, context_files: !@args.no_context_files?,
                                    settings: @config.context_files)
        prompt.notices.each { |notice| say(notice) }
        prompt
      end

      # What --verbose says of the choice.
      def tell(chosen, connection, prompt)
        return unless @args.verbose?

        provider, model, = chosen
        say("Model: #{provider}/#{model}")
        say("API key: #{connection.key_source}") if connection.key_source
        listing = SystemPrompt::Instructions.listing(prompt.files)
        say(listing) if listing
      end

      # Where sessions are kept when the user chose a folder. --session-dir is
      # read from where it was typed.
      def session_folder
        given = @args.session_dir
        given ? File.expand_path(given) : @config.session_dir
      end

      private

      def configured
        provider = @config.default_provider
        if provider && !PROVIDERS.include?(provider)
          say("Warning: the defaultProvider #{provider} is not supported yet, so it is ignored")
          provider = nil
        end
        model = @config.default_model
        return reference(model, provider, nil) if model

        provider ||= "anthropic"
        [provider, DEFAULT_MODELS.fetch(provider), nil]
      end

      # "openai/gpt-6.2-sol:high" is that model of that provider at that level.
      def reference(text, provider, fallback)
        model = text
        head, colon, level = text.rpartition(":")
        suffix = nil #: String?
        if !colon.empty? && !head.empty? && Args::THINKING_LEVELS.include?(level)
          model = head
          suffix = level
        end
        return named(model, provider, suffix) if provider

        first, rest = model.split("/", 2)
        return [first, rest, suffix] if first && rest && PROVIDERS.include?(first)

        found = MODEL_NAMES.find { |_, pattern| pattern.match?(model) }&.first || fallback
        unless found
          raise Refused, "Cannot tell which provider serves \"#{model}\". Write it as anthropic/#{model} or " \
                         "openai/#{model}, or add --provider."
        end
        named(model, found, suffix)
      end

      def named(model, provider, suffix)
        unless PROVIDERS.include?(provider)
          raise Refused, "Unknown provider \"#{provider}\". tlruby supports anthropic and openai."
        end

        [provider, model.delete_prefix("#{provider}/"), suffix]
      end
    end
  end
end
