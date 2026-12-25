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

      # What the system prompt says of the skills, from Skills#prompt.
      # @dynamic skills=
      attr_writer :skills

      # +tools+ are those offered when nothing chooses others, and +warnings+
      # takes what the user should know.
      def initialize(args, config:, home:, cwd:, tools:, warnings:)
        @args = args
        @config = config
        @home = home
        @cwd = cwd
        @base = tools
        @warnings = warnings
        @skills = ""
      end

      def say(line)
        @warnings.puts(Modes::Print.clean(line))
      end

      # --model, then the +previous+ one of the session, then the settings'.
      def model(previous)
        chosen = chosen_model(previous)
        @started ||= chosen.first
        chosen
      end

      # What the catalog says of +chosen+, nil of a provider it knows nothing
      # of.
      def spec(chosen) = @config.catalog.model(chosen[0], chosen[1].to_s)

      # --api-key is for the provider the run started with only.
      def connection(provider, keyed: true, model: nil)
        key = @args.api_key if @started.nil? || provider == @started
        @config.connection(provider, api_key: key, keyed: keyed, model: model)
      end

      # Whether +provider+ has a key, without running a command that gives one.
      def keyed?(provider)
        key = @args.api_key if @started.nil? || provider == @started
        @config.key?(provider, api_key: key)
      end

      def missing_key(provider)
        variable = Config::KEY_VARIABLES[provider]
        where = variable ? "Set #{variable}, add it to ~/.tlruby/agent/auth.json" : "Add it as apiKey to " \
          "~/.tlruby/agent/models.json or to auth.json"
        "No API key for provider: #{provider}. #{where}, or pass --api-key with --model."
      end

      # What the provider's plugin reads in place of the environment. ENV itself
      # stays as it was, so the commands the model runs see no key from a file
      # or from --api-key.
      def environment(provider, connection)
        prefix = provider.upcase
        { "#{prefix}_API_KEY" => connection.key.to_s, "#{prefix}_BASE_URL" => connection.base_url,
          "#{prefix}_API" => connection.api }
      end

      # How the conversation is summarized, as the settings say.
      def compaction = @config.compaction

      # How the to-do list works, as the settings say.
      def todo = @config.todo

      # Pi's order: the settings, --no-tools, --tools, then --exclude-tools.
      # The to-do tool is one of the default tools unless it is off.
      def tools
        chosen = Config.choose_tools(@config.default_tools, @base)
        chosen = chosen.take(0) if @args.no_tools? || @args.no_builtin_tools?
        chosen = Config.choose_tools(@args.tools, chosen)
        excluded = @args.exclude_tools.to_a
        excluded += ["todo"] unless todo.tool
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
        listed = listed(chosen)
        known = connection.official? && reasons?(listed, provider, model)
        level = if known
                  asked || used || @config.default_thinking || "medium"
                else
                  asked || asked_before || @config.user_thinking
                end
        level = listed.clamp_thinking(level) if listed && level
        [level, asked]
      end

      # +names+ are the tools that are on, +custom+ and +append+ the texts of
      # the command line.
      def system_prompt(chosen, names, custom:, append:, tell: true)
        provider, model, = chosen
        agent_dir = File.join(@home, ".tlruby", "agent") unless @home.empty?
        prompt = SystemPrompt.build(cwd: @cwd, agent_dir: agent_dir, tools: names, model: model, provider: provider,
                                    custom: custom, append: append, context_files: !@args.no_context_files?,
                                    settings: @config.context_files, skills: @skills)
        prompt.notices.each { |notice| say(notice) } if tell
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

      def chosen_model(previous)
        named = @args.model
        return reference(named, @args.provider, @config.default_provider) if named

        provider, model = previous
        if provider && model
          return [provider, model, nil] if providers.include?(provider)

          say("warning: the session used #{provider}/#{model}, which tlruby cannot use yet, " \
              "so #{DEFAULT_MODEL} is used")
          return ["anthropic", DEFAULT_MODEL, nil]
        end
        configured
      end

      def providers = @config.catalog.providers

      # The spec of +chosen+ when the catalog lists it.
      def listed(chosen)
        found = spec(chosen)
        found if found && !found.note
      end

      def reasons?(listed, provider, model)
        return listed.reasoning? if listed

        provider == "openai" ? LLM::OpenAIModels.reasoning?(model.to_s) : LLM::Effort.claude_reasons?(model.to_s)
      end

      def configured
        provider = @config.default_provider
        if provider && !providers.include?(provider)
          say("Warning: the defaultProvider #{provider} is not supported yet, so it is ignored")
          provider = nil
        end
        model = @config.default_model
        return reference(model, provider, nil) if model

        provider ||= "anthropic"
        id = @config.catalog.default_id(provider)
        raise Refused, "models.json gives the provider #{provider} no model. Name one with --model." unless id

        [provider, id, nil]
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

        first, id = @config.catalog.split(model)
        return [first.to_s, id.to_s, suffix] if first

        found = listed_as(model)
        return [found.provider, found.id, suffix] if found

        guessed = MODEL_NAMES.find { |_, pattern| pattern.match?(model) }&.first || fallback
        unless guessed
          raise Refused, "Cannot tell which provider serves \"#{model}\". Write it as anthropic/#{model} or " \
                         "openai/#{model}, or add --provider."
        end
        named(model, guessed, suffix)
      end

      # The listed model that +name+ means, or nil. A name of several providers
      # that each have a key is refused.
      def listed_as(name)
        found = @config.catalog.resolve(name) { |provider| @config.key?(provider, api_key: @args.api_key) }
        return found.first if found.size <= 1

        raise Refused, "\"#{name}\" names a model of several providers: #{found.map(&:reference).join(", ")}. " \
                       "Write the one you mean, or add --provider."
      end

      def named(model, provider, suffix)
        unless providers.include?(provider)
          *others, last = providers
          raise Refused, "Unknown provider \"#{provider}\". tlruby supports #{others.join(", ")} and #{last}."
        end

        [provider, model.delete_prefix("#{provider}/"), suffix]
      end
    end
  end
end
