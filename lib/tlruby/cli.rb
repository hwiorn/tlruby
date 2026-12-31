# frozen_string_literal: true

# The order of the startup steps, the choice of the mode, the model and the
# thinking level, the @file texts and the first message are adapted from Pi
# (packages/coding-agent/src/main.ts, cli/file-processor.ts,
# cli/initial-message.ts, core/model-resolver.ts and core/sdk.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "cli/args"
require_relative "cli/errors"
require_relative "on_demand"

module TLRuby
  # The `tlruby` command. Returns the process exit code.
  module CLI
    # Pi's default models.
    DEFAULT_MODEL = "claude-opus-5-5"
    # A bare model name the catalog does not list goes to the provider its start
    # names.
    MODEL_NAMES = { "anthropic" => /\Aclaude/, "openai" => /\A(?:gpt-|chatgpt-|o\d)/ }.freeze
    # The tools the model is offered unless another choice is made: Pi's four
    # plus questions, to-do work and one-shot timers.
    DEFAULT_TOOLS = %w[read bash edit write todo ask timer subagent ptc].freeze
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

        def tools = @context.tools.select { |tool| @names.include?(tool.name) }.sort_by(&:name)

        def hooks(event) = @context.hooks(event)
      end

      def initialize(names, asker: nil, reporter: nil, policy: nil)
        @names = names
        @asker = asker
        @reporter = reporter
        @policy = policy
      end

      def name = "tools"

      def apply(context)
        context.service("tools", Tools::Pipeline.new(Registry.new(context, @names), asker: @asker,
                                                                                    reporter: @reporter,
                                                                                    events: context.events,
                                                                                    policy: @policy))
      end
    end

    # One run of the command on the screen, in print mode or in JSON mode.
    class Start
      # +screen+ says to open the full screen; +plugins+ are loaded after the
      # built-in ones.
      def initialize(args, out:, err:, input:, env:, tools:, limits:, retries:, reporter:, plugins: [], screen: false)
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
        @reporter = reporter
        @app = nil #: TUI::App?
        @notices = nil #: TUI::Notices?
        return unless screen

        require_relative "tui/app"
        require_relative "tui/model_question"
        require_relative "cli/live"
        # From here on a warning goes where the screen can show it.
        @err = @notices = TUI::Notices.new(err)
        reporter.say = ->(line) { @err.puts(line) }
      end

      # The session is opened first, and the rest runs in its directory, so
      # that the tools work where the conversation did. What the command line
      # names is read before, from where it was typed.
      def call
        require_relative "cli/choice"
        require_relative "cli/onboarding"
        require_relative "cli/resources"
        @profile = Onboarding.profile(@args, home: @home, env: @env, input: @input, screen: !@notices.nil?,
                                             say: @err)
        # The profile may only have been made just now.
        CLI.place_log(@reporter, @env, @args.profile)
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
        Config.load(home: @home, cwd: Dir.pwd, env: @env, folder: @profile.folder, project: !@args.no_approve?)
      end

      def run(config, session, prompts, images, custom, append)
        choice = Choice.new(@args, config: config, cwd: Dir.pwd, tools: @tools, warnings: @err)
        config.notices.each { |notice| choice.say(notice) }
        name = @args.name
        # With a session still to be chosen, the name is for the chosen one.
        session.rename(name) if name && !choosing?
        chosen = choice.model(session.model)
        # A screen opens without a key, so there the model of another provider
        # may stand in.
        if @notices
          other = choice.stand_in(chosen)
          choice.say_stand_in(chosen, other) unless other == chosen
          chosen = other
        end
        provider, model_id = chosen
        # A key command is run at the start only when a message may follow.
        needed = !@notices.nil? || !prompts.empty?
        spec = choice.spec(chosen)
        choice.say("Warning: #{spec.note}") if spec&.note
        connection = choice.connection(provider, keyed: needed, model: spec)
        @reporter.log.session_id = session.id
        if needed && !connection.key
          unless @notices
            choice.say(choice.missing_key(provider))
            return 1
          end
          choice.say(choice.several?(provider) ? choice.choose_one(provider) : choice.no_key(provider))
        end

        asker = ->(question, call) { @app&.ask(question, call) || false } if @notices
        names = choice.tools
        confirm = ->(reason, call, once) { @app&.confirm_action(reason, call, once) || :deny } if @notices
        responder = ->(question, options, many) { @app&.ask_model(question, options, many) } if @notices
        notice = ->(text) { choice.say(text) }
        policy = ->(made) { choice.policy(made, session: session, notice: notice, confirm: confirm) }
        default_subagent_model = config.default_model || (model_id && !model_id.empty? ? "#{provider}/#{model_id}" : nil)
        kernel = CLI.boot(choice.environment(provider, connection), warnings: @err, tools: names,
                                                                     provider: provider, asker: asker,
                                                                     images: !spec || spec.images?,
                                                                     reporter: @reporter, policy: policy,
                                                                     responder: responder,
                                                                     default_model: default_subagent_model)
        begin
          if kernel.plugins.include?("timer")
            tasks = kernel.service("tasks") #: Tasks
            tasks.enabled = config.background
          end
          if config.disable_all_hooks
            kernel.registry.disable_plugin_hooks
            choice.say("Warning: #{Hooks::DISABLED}")
          end
          kernel.load(Session::Plugin.new(session, warnings: @err))
          require_relative "tools/todo"
          kernel.load(Tools::Todo::Plugin.new)
          require_relative "tools/goal"
          kernel.load(Tools::Goal::Plugin.new(session))
          # Only a screen has a status area. It is a plugin like any other, loaded
          # before the caller's so that theirs take its places.
          motion = TUI::Motion.new(@env, strength: config.motion) if @notices
          if motion
            require_relative "mods/status_area"
            kernel.load(Mods::StatusArea.new(cwd: Dir.pwd, motion: motion, profile: @profile.label,
                                             options: config.status_area, env: @env))
          end
          disabled_mods = @env["TLRUBY_DISABLE_MODS"].to_s.split(",").map(&:strip)
          unless disabled_mods.include?("cache-watch")
            require_relative "mods/cache_watch"
            kernel.load(Mods::CacheWatch.new)
          end
          unless disabled_mods.include?("code-shift")
            require_relative "mods/code_shift"
            kernel.load(Mods::CodeShift.new(cwd: Dir.pwd))
          end
          @plugins.each { |plugin| kernel.load(plugin) }
          choice.load_files(kernel, names, @profile, @env)
          kernel.registry.pi.fire("session_start") { { reason: "startup" } }
          resources = resources_of(config, choice)
          pipeline = kernel.service("tools") #: Tools::Pipeline
          pipeline.resources = resources
          if needed && !@args.no_mcp? && !@args.no_tools? && !@args.offline?
            require_relative "mcp/manager"
            mcp = @mcp = MCP::Manager.new(@args, choice, kernel, names, cwd: Dir.pwd, home: @home,
                                                                     folder: @profile.folder, screen: !motion.nil?)
            mcp.start
            mcp.drain_warnings.each { |line| choice.say(line) } unless motion
            kernel.registry.pi.mcp_servers_change(mcp.statuses) unless motion || mcp.statuses.empty?
          end
          setup = setup(choice, session, kernel, connection, chosen, custom, append, images)
          limits = @limits || config.limits
          retries = @retries || config.retry
          if motion
            show(prompts, chosen[1], setup, motion: motion, config: config, registry: kernel.registry) do |notice|
              Live.new(@args, config: config, choice: choice, kernel: kernel, chosen: chosen, setup: setup,
                              folder: @folder, custom: custom, append: append, limits: limits, retries: retries,
                              home: @home, agent: @profile.folder, warnings: @err, notice: notice,
                              key_source: connection.key_source, instructions: @instructions, reporter: @reporter,
                              resources: resources, mcp: @mcp)
            end
          else
            sent = prompts.map { |parts| resources.expand(parts.join) { |text| choice.say(text) } }
            sent.include?(nil) ? 1 : converse(sent.compact, chosen[1], kernel, setup, limits: limits, retries: retries)
          end
        ensure
          @mcp&.drain_warnings&.each { |line| choice.say(line) }
          @mcp&.close
          children = kernel.service("children") if kernel.plugins.include?("subagent")
          children.cancel_all(reason: "quit") if children.is_a?(Agent::Children)
          kernel.registry.pi.fire("session_shutdown") { { reason: "quit" } }
          kernel.plugins.reverse_each { |plugin| kernel.unload(plugin) }
        end
      end

      # Skills and prompt templates, and the skills the system prompt is to name.
      def resources_of(config, choice)
        resources = Resources.new(@args, config: config, home: @home, cwd: Dir.pwd, env: @env,
                                         agent_dir: @profile.folder)
        resources.open(screen: !@notices.nil?).each { |text| choice.say(text) }
        choice.skills = resources.skills.prompt
        resources
      end

      def setup(choice, session, kernel, connection, chosen, custom, append, images)
        pipeline = kernel.service("tools") #: Tools::Pipeline
        prompt = choice.system_prompt(chosen, pipeline.tools.map(&:name), custom: custom, append: append)
        level, asked = choice.thinking(connection, chosen, used: session.thinking,
                                                           asked_before: session.asked_thinking)
        choice.tell(chosen, connection, prompt)
        # The full screen lists them itself, unless --verbose has said them, and
        # /status lists them either way.
        @instructions = SystemPrompt::Instructions.listing(prompt.files)
        @listing = @instructions unless @args.verbose?
        Modes::Print::Setup.new(system_prompt: prompt.text, thinking: level, asked: asked, images: images,
                                spec: choice.spec(chosen), compaction: choice.compaction, todo: choice.todo) do
          if choice.file_plugins&.refresh
            choice.system_prompt(chosen, pipeline.tools.map(&:name), custom: custom, append: append, tell: false).text
          end
        end
      end

      def converse(prompts, model, kernel, setup, limits:, retries:)
        mode = if @args.mode == "json"
                 require_relative "modes/json"
                 Modes::Json
               else
                 Modes::Print
               end
        introduce
        marked do
          mode.run(prompts, model: model, kernel: kernel, out: @out, err: @err, limits: limits, retries: retries,
                            setup: setup)
        end
      end

      # Marks the run for as long as it goes, so that the next start learns of
      # one that did not end. --no-session writes nothing.
      def marked
        return yield if @args.no_session?

        ErrorLog::RunMarker.new(@reporter.log).guard { yield }
      end

      # The first run says once how tools are permitted.
      def introduce
        require_relative "cli/first_run"
        first = FirstRun.new(@profile.folder)
        return unless first.due?

        @err.puts FirstRun::NOTICE
        failed = first.record
        @err.puts failed if failed
      end

      # --use-theme is for this run; a choice with /theme is the user's setting.
      def theme_choice(config)
        folder = @profile.folder
        TUI::Theme::Choice.new(name: @args.use_theme || config.theme, flag: !@args.use_theme.nil?,
                               file: folder && File.join(folder, "settings.json"))
      end

      # The full screen, until the user leaves it.
      def show(prompts, model, setup, motion:, config:, registry:)
        mouse = config.mouse
        app = @app = TUI::App.new(cwd: Dir.pwd, model: model, thinking: setup.thinking, home: @home,
                                keys: TUI::Keybindings.load(@home, @env, folder: @profile.folder),
                                motion: motion, mouse: mouse, profile: @profile.label, theme: theme_choice(config),
                                join_pasted_lines: config.join_pasted_lines, reporter: @reporter, registry: registry,
                                banner: !@args.no_banner?,
                                auto_fold_tools: !@args.no_auto_fold_tools? && config.auto_fold_tools,
                                progress: TUI::TerminalProgress.new(@env, title: config.terminal_title,
                                                                          progress: config.terminal_progress))
        live = yield ->(text) { app.notice(text) }
        session, history, agent = live.start
        # untyped: at a terminal the input is an IO, which can be waited for.
        keys = @input #: untyped
        notices = @notices #: TUI::Notices
        screen = TUI::Screen.new(@env, mouse: mouse, log: @reporter.log, regular: @args.regular?)
        marker = ErrorLog::RunMarker.new(@reporter.log)
        status = marker.guard do
          last = marker.sweep
          app.notice(last) if last
          app.run(screen, keys, agent: agent, session: session, history: history, prompts: prompts, notices: notices,
                                first_run: FirstRun.new(@profile.folder), context: @listing, live: live,
                                pick_session: choosing?)
        end
        farewell(app, status)
        status
      rescue Refused
        raise
      rescue StandardError => error
        # The terminal is restored by now, and the text may come from anywhere.
        entry = @reporter.record("tui.run", error, handled: "closed the screen")
        place = " (details in #{@reporter.log.shown_path})" if entry.written
        raise Refused, "#{TUI.clean(error.message)}#{place}"
      end

      # --resume without a session: the screen opens with the list of them.
      def choosing? = @args.resume? && !@args.resume

      # What is said on the normal screen once the full one is left, unless the
      # terminal is gone.
      def farewell(app, status)
        return if status == 128 + Signal.list.fetch("HUP")
        return @out.puts("No session selected") if app.unpicked?

        command = Session::List.command_to_reopen(app.session, folder: @lookup, profile: @profile.reopen_arguments)
        @out.puts("Resume this session with: #{command}") if command
      end

      # The session --resume names, or one that nothing is written to while it
      # is still to be chosen.
      def resumed(folder, dir, cwd)
        named = @args.resume
        return dir ? Session::Store.create(dir, cwd: cwd, warnings: @err) : unsaved(cwd, nil) unless named

        path = Session::List.find(named, home: @home, cwd: cwd, folder: folder, agent: @profile.folder)
        Session::Store.open(path, cwd: cwd, warnings: @err)
      end

      # As in Pi, --no-session wins over --session.
      def open_session(config)
        cwd = Dir.pwd
        id = @args.session_id
        given = @args.session_dir
        folder = given ? File.expand_path(given) : config.session_dir
        dir = folder || @profile.session_folder(cwd)
        # Where the screen looks for the sessions to resume, and where --resume
        # will look when tlruby is started here again.
        @folder = dir
        @lookup = config.session_dir || @profile.session_folder(cwd)
        return Session::Store.memory(cwd: cwd, id: id) if @args.no_session?

        return fork_session(cwd, folder, dir) if @args.fork
        return resumed(folder, dir, cwd) if @args.resume?

        # An empty name is no name, as in Pi.
        argument = @args.session.to_s
        unless argument.empty?
          path = Session::Store.find(argument, home: @home, cwd: cwd, folder: folder, agent: @profile.folder)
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

        source = Session::Store.find(@args.fork.to_s, home: @home, cwd: cwd, folder: folder, agent: @profile.folder)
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
      # Each message is in parts: a text, or an image file as [path, type].
      def prompts(attached)
        piped = @input.tty? ? "" : CLI.text(@input.read).strip
        first, *others = @args.messages
        initial = [piped, *attached, first.to_s].reject { |part| part == "" }
        later = others.map { |message| [message] } #: Array[Array[String | [String, String]]]
        initial.empty? ? later : [initial, *later]
      end

      # The parts the @files of the command line stand for, and the images that
      # are prepared already.
      def files
        parts = [] #: Array[String | [String, String]]
        images = [] #: Array[LLM::Image]
        return [parts, images] if @args.file_args.empty?

        require_relative "image"
        require_relative "tools/path"
        require_relative "tools/read"
        @args.file_args.each { |given| attach(given, parts, images) }
        [parts, images]
      end

      def attach(given, parts, images)
        _, path = Tools::Path.find(given, Dir.pwd)
        raise Refused, "File not found: #{path}" unless File.exist?(path)
        return if File.empty?(path)

        type = Tools::Read.image_type(File.binread(path, Tools::Read::SNIFF_BYTES).to_s)
        # The screen prepares the images itself, so that it can say that it does.
        return parts << [path, type] if type && @notices

        content = type ? picture(path, type, images) : "\n#{plain(File.binread(path))}\n"
        parts << "<file name=\"#{CLI.text(path)}\">#{content}</file>\n"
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
                 retries: nil, plugins: [], mcp_login_seconds: 120.0)
      # @type var reporter: Reporter?
      reporter = nil
      args = Args.parse(argv.map { |argument| text(argument) })
      args.warnings.each { |warning| err.puts "Warning: #{warning}" }
      unless args.errors.empty?
        args.errors.each { |error| err.puts "Error: #{error}" }
        return 1
      end
      return about(args, out) if args.version? || args.help?
      if (command = args.mcp_args)
        require_relative "cli/mcp_command"
        return McpCommand.run(command, profile: args.profile, env: env, out: out, timeout: mcp_login_seconds)
      end

      reporter = made = CLI.reporter(env, err)
      CLI.place_log(made, env, args.profile)
      if args.acp?
        return serve_acp(args, err: err, env: env, tools: tools, limits: limits, retries: retries, plugins: plugins,
                               reporter: made)
      end

      # As in Pi: print mode when asked for, and whenever input or output is
      # not a terminal.
      screen = !(args.mode == "json" || args.print? || !terminal?(input) || !terminal?(out))
      raise Refused, "--resume without a session needs a terminal" if args.resume? && !args.resume && !screen

      if args.export
        require_relative "cli/export"
        return ExportFile.run(args, env: env, input: input, out: out, err: err)
      end
      if args.import_pi?
        require_relative "cli/onboarding"
        return Onboarding.command(args, home: env["HOME"].to_s, env: env, input: input, out: out, screen: screen)
      end

      Start.new(args, out: out, err: err, input: input, env: env, tools: tools, limits: limits, retries: retries,
                      reporter: made, plugins: plugins, screen: screen).call
    rescue Interrupt
      130
    rescue Refused => error
      err.puts "Error: #{error.message}"
      1
    rescue StandardError => error
      err.puts(reporter ? ended(reporter, error) : error.message)
      1
    ensure
      CLI.close(reporter)
    end

    # Loaded here, so `--version` needs none of it.
    def self.serve_acp(args, err:, env:, tools:, limits:, retries:, plugins:, reporter:)
      refused = beside_acp(args)
      unless refused.empty?
        refused.each { |named| err.puts "Error: #{named} cannot be used with --acp" }
        return 1
      end

      require_relative "acp/agent"
      ACP::Agent.serve(args: args, env: env, tools: tools, limits: limits, retries: retries, plugins: plugins,
                       reporter: reporter)
    end

    # What only a run with a prompt of its own can use.
    def self.beside_acp(args)
      { "--print" => args.print?, "--mode" => args.mode, "--continue" => args.continue?, "--resume" => args.resume?,
        "--session" => args.session,
        "--session-id" => args.session_id, "--fork" => args.fork, "--name" => args.name,
        "messages" => !args.messages.empty?, "@files" => !args.file_args.empty? }.select { |_, given| given }.keys
    end

    # A kernel with every built-in plugin loaded, +tools+ naming what the model
    # is offered and working in +cwd+. +asker+ answers a plugin's questions
    # about a call and +responder+ the model's own; +policy+ makes, of the
    # kernel, whoever permits the model's calls. Loaded here, so `--version`
    # needs none of it.
    def self.boot(env, warnings:, tools: DEFAULT_TOOLS, provider: "anthropic", cwd: Dir.pwd, asker: nil,
                  images: true, reporter: nil, policy: nil, responder: nil, default_model: nil)
      require_relative "tools/pipeline"
      # In the order the tools are registered and offered.
      %w[read bash edit write grep find ls ask timer subagent ptc].each { |tool| require_relative "tools/#{tool}" }
      require_relative "agent/budget"
      require_relative "agent/children"
      require_relative "ptc/runner"

      kernel = Kernel.new(warnings: warnings, reporter: reporter)
      require_relative "llm/plugin"
      kernel.load(LLM::ClientPlugin.new(env, provider: provider, images: images))
      guard = policy&.call(kernel)
      kernel.load(ChosenTools.new(tools, asker: asker, reporter: reporter, policy: guard))
      outside = ->(command) { guard.outside(command) } if guard
      budget = Agent::Budget.new
      fallback_model = default_model && !default_model.empty? ? default_model : "anthropic/claude-sonnet-4-5"
      children = Agent::Children.new(budget: budget, root_dir: cwd, default_model: fallback_model)
      child_runner = lambda do |ticket|
        require "async"
        require_relative "agent/doom_loop"
        llm = kernel.service("llm") #: Modes::Print::_Provided
        pipe = kernel.service("tools") #: Tools::Pipeline
        allowed_names = if ticket.read_only
                          %w[read grep find ls bash]
                        else
                          %w[read grep find ls write edit bash]
                        end
        child_tools = pipe.tools.select { |t| allowed_names.include?(t.name) }
        model_id = ticket.effective_model.split("/", 2).last || ticket.effective_model
        doom = Agent::DoomLoop.new
        cancel = Agent::Cancel.new
        messages = [LLM::UserMessage.new(content: ticket.assignment)] #: Array[LLM::message]
        system_prompt = if ticket.read_only
                          "Complete the assigned read-only subtask concisely using the available tools (including bash for read-only commands such as git diff/log/status or inspection). Do not modify files."
                        else
                          "Complete the assigned subtask concisely using the available tools."
                        end
        tokens = 0
        text = ""
        reply = nil #: LLM::AssistantMessage?
        12.times do
          request = LLM::Request.new(
            model: model_id,
            messages: messages,
            system_prompt: system_prompt,
            tools: child_tools,
            prompt_cache_key: ticket.parent_session_id,
            signal: cancel
          )
          current_reply = Sync do
            llm.stream(request) do |event|
              case event.type
              when "thinking_delta" then doom.feed_thinking(event.delta)
              when "text_delta" then doom.feed_text(event.delta)
              when "toolcall_start", "toolcall_delta" then doom.feed_tool_call
              end
              cancel.abort! if doom.tripped?
            end
          end
          reply = current_reply
          tokens += current_reply.usage.input + current_reply.usage.output + current_reply.usage.cache_read + current_reply.usage.cache_write
          text = current_reply.content.filter_map { |b| b.text if b.is_a?(LLM::Text) }.join
          break if doom.tripped? || current_reply.stop_reason == "error" || current_reply.stop_reason == "aborted"

          calls = current_reply.content.filter_map { |b| b if b.is_a?(LLM::ToolCall) }
          break if calls.empty?

          messages << current_reply
          calls.each do |call|
            if !allowed_names.include?(call.name)
              res = Tools::Result.text("Tool #{call.name} is not allowed in this subagent.", is_error: true)
            else
              prepared = pipe.prepare(call, signal: cancel)
              res = prepared.is_a?(Tools::Result) ? prepared : pipe.execute(prepared, signal: cancel)
            end
            messages << LLM::ToolResultMessage.new(
              tool_call_id: call.id,
              tool_name: call.name,
              content: res.content,
              is_error: res.is_error
            )
          end
        end
        if (verdict = doom.verdict)
          Agent::Children::Outcome.new(state: :failed, text: text,
                                       reason: "Doom-loop detected: #{verdict.reason}", tokens: tokens)
        elsif reply && (reply.stop_reason == "error" || reply.stop_reason == "aborted")
          Agent::Children::Outcome.new(state: :failed, text: text, reason: reply.error_message || reply.stop_reason,
                                       tokens: tokens)
        else
          Agent::Children::Outcome.new(state: :completed, text: text, tokens: tokens)
        end
      end
      ptc_broker = lambda do |tool_name, tool_args|
        pipe = kernel.service("tools") #: Tools::Pipeline
        call = LLM::ToolCall.new(id: "ptc-#{tool_name}", name: tool_name, arguments: tool_args)
        prepared = pipe.prepare(call, signal: nil)
        result = prepared.is_a?(Tools::Result) ? prepared : pipe.execute(prepared, signal: nil)
        text = result.content.filter_map { |b| b.text if b.is_a?(LLM::Text) }.join
        raise text if result.is_error

        text
      end
      ptc_runner = PTC::Runner.new(budget: budget, broker: ptc_broker)
      [Tools::Read::Plugin.new(cwd: cwd),
       Tools::Bash::Plugin.new(cwd: cwd, sandbox: guard&.sandbox, outside: outside),
       *[Tools::Edit::Plugin, Tools::Write::Plugin, Tools::Grep::Plugin, Tools::Find::Plugin,
         Tools::Ls::Plugin].map { |plugin| plugin.new(cwd: cwd) },
       Tools::Ask::Plugin.new(responder: responder),
       Tools::Timer::Plugin.new,
       Tools::Subagent::Plugin.new(children: children, cwd: cwd, parent_session_id: "root",
                                   generation: 1, runner: child_runner),
       Tools::Ptc::Plugin.new(runner: ptc_runner)].each { |plugin| kernel.load(plugin) }
      kernel
    end

    def self.about(args, out)
      args.version? ? out.puts("tlruby #{VERSION}") : out.write(Args::HELP)
      0
    end

    def self.terminal?(stream) = stream.respond_to?(:tty?) && stream.tty?

    # Arguments and input are UTF-8 whatever the locale says.
    def self.text(bytes) = bytes.dup.force_encoding(Encoding::UTF_8).scrub("")

    private_class_method :serve_acp, :beside_acp, :about, :terminal?
  end
end

