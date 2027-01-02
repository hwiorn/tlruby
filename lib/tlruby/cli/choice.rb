# frozen_string_literal: true

# The choice of the model and of the thinking level is adapted from Pi
# (packages/coding-agent/src/core/model-resolver.ts and core/sdk.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../agent/judge"
require_relative "../modes/print"
require_relative "../tools/policy"
require_relative "../tools/sandbox"

module TLRuby
  module CLI
    # The judge of the session in use, which the user can change on the screen:
    # its cost belongs to that one.
    class LiveJudge < Agent::Judge
      private

      def record(request, reply, provider, id)
        @session = @kernel.service("session")
        super
      end
    end

    # What one run, or one session of an editor's, starts with: the command line
    # over the settings of its folder.
    class Choice
      # Who decides whether a call of the model may run. +confirm+ puts the
      # question to the user and is nil when there is no screen.
      def policy(kernel, session:, notice:, confirm:)
        model = @config.judge_model
        judge = model && LiveJudge.new(config: @config, kernel: kernel, session: session, model: model,
                                       notice: notice)
        current = lambda do
          store = kernel.service("session") #: Session::Store
          store.id
        end
        Tools::Policy.new(cwd: @cwd, folder: @config.folder, session_id: current, judge: judge,
                          sandbox: (Tools::Sandbox.new(cwd: @cwd) if @config.sandbox), confirm: confirm,
                          bypass: @args.bypass? || @config.bypass_permissions)
      end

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
      def initialize(args, config:, cwd:, tools:, warnings:)
        @args = args
        @config = config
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
        setting = @config.default_provider
        resumed = previous && previous[0] && previous[1]
        @unchosen = !@args.model && !resumed && !@config.default_model && !(setting && providers.include?(setting))
        chosen
      end

      # For a user who named no model and has no key for the default provider,
      # the model of the one other provider that has a key; else +chosen+.
      def stand_in(chosen)
        return chosen unless @unchosen && !keyed?(chosen.first)

        other, *more = keyed_providers
        return chosen unless other && more.empty?

        [other, @config.catalog.default_id(other).to_s, nil]
      end

      def say_stand_in(from, to)
        say("#{from.first} has no API key, so #{to[0]}/#{to[1]} is used. /model chooses another.")
      end

      # Whether it is for the user to choose: no model was named, +provider+
      # has no key and several others have one.
      def several?(provider) = !!@unchosen && !keyed?(provider) && keyed_providers.size > 1

      # What the screen says of a +provider+ without a key, and how to give one.
      def no_key(provider)
        variable = Config::KEY_VARIABLES[provider]
        ways = if variable
                 "Set #{variable} and start again, or save the key in #{@config.shown("auth.json")}, " \
                   "or add a provider of your own to #{@config.shown("models.json")}."
               else
                 "Save it as apiKey of #{provider} in #{@config.shown("models.json")}, " \
                   "or in #{@config.shown("auth.json")}."
               end
        "No API key for #{provider} yet. #{ways} Guide: docs/guide/first-start.md"
      end

      def choose_one(provider)
        "No API key for #{provider} yet. Choose a model of a provider that has one."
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
        where = if variable
                  "Set #{variable}, add it to #{@config.shown("auth.json")}"
                else
                  "Add it as apiKey to #{@config.shown("models.json")} or to auth.json"
                end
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

      def background = @config.background

      # @dynamic file_plugins
      attr_reader :file_plugins

      def load_files(kernel, names, profile, env)
        @config.command_hooks.each_with_index { |hook, i| hook.install(kernel.registry.hooks, i + 1) }
        unless @config.disable_all_hooks
          begin
            kernel.registry.pi.command("session_start", "SessionStart", fields: { cwd: @cwd })
          rescue Hooks::Refused => error
            say(error.message)
          end
        end
        return if @args.no_mods? || !profile.folder

        require_relative "../file_plugins"
        shared = profile.default? && env["TLRUBY_CODING_AGENT_DIR"].to_s.empty?
        files = FilePlugins.new(kernel, self, names, profile.folder, @config.plugins, shared)
        files.refresh
        @file_plugins = files
      end

      # Pi's order: the settings, --no-tools, --tools, then --exclude-tools.
      # The to-do tool is one of the default tools unless it is off.
      def tools(extra = [])
        available = Config::TOOLS + extra
        chosen = Config.choose_tools(@config.default_tools, @base + extra, available)
        # The goal tool is built in too, though a plugin brings it.
        chosen &= extra - ["goal"] if @args.no_builtin_tools?
        chosen = chosen.take(0) if @args.no_tools?
        chosen = Config.choose_tools(@args.tools, chosen, available)
        excluded = @args.exclude_tools.to_a
        excluded += ["todo"] unless todo.tool
        selected = chosen.reject { |name| excluded.any? { |pattern| File.fnmatch(pattern, name) } }
        selected.include?("bash") ? selected : selected - ["ptc"]
      end

      # Avoid starting a command just to discover a catalog the session
      # cannot use. Final selection still runs against the actual names.
      def mcp_selected?(server)
        prefix = "mcp__#{server}__"
        probes = ["#{prefix}probe"]
        (@config.default_tools.to_a + @args.tools.to_a).each do |pattern|
          suffix = pattern.delete_prefix("+").split("__").last.to_s
          probes << "#{prefix}#{suffix.tr("*?", "xx")}" unless suffix.empty?
        end
        !(tools(probes) & probes).empty?
      end

      # The level to ask for, and the one the user named on the command line.
      # +used+ and +asked_before+ are those of the session.
      #
      # Sending thinking fields to a model that takes none is an error. So a
      # level nobody asked for goes only to a model known to reason: one of the
      # catalogue, whatever server it is asked of, or one told by its name on its
      # provider's own address. To others only what the user asked for by name or
      # in their own settings goes out.
      def thinking(connection, chosen, used: nil, asked_before: nil)
        provider, model, suffix = chosen
        asked = @args.thinking || suffix
        listed = listed(chosen)
        known = (connection.official? && reasons?(listed, provider, model)) || listed&.reasoning? == true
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
        prompt = SystemPrompt.build(cwd: @cwd, agent_dir: @config.folder, tools: names, model: model, provider: provider,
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

      # Those that have a key and a model to start with.
      def keyed_providers = providers.select { |name| keyed?(name) && @config.catalog.default_id(name) }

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
        return named(model, guessed, suffix) if guessed
        raise Refused, unknown_provider(model) if model.include?("/")

        raise Refused, "Cannot tell which provider serves \"#{model}\". Write it as anthropic/#{model} or " \
                       "openai/#{model}, or add --provider."
      end

      # Of a name whose part before the "/" is no provider that is known.
      def unknown_provider(model)
        *others, last = providers
        "Unknown provider \"#{model[%r{\A[^/]*}]}\". tlruby knows #{others.join(", ")} and #{last}. " \
          "Add a new one to #{@config.shown("models.json")} (guide: docs/guide/models.md), " \
          "or add --provider if the \"/\" is part of the model's name."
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
