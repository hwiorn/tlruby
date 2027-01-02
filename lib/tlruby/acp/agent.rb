# frozen_string_literal: true

require "async"
require "securerandom"
require_relative "../agent/loop"
require_relative "../cli/choice"
require_relative "../cli/first_run"
require_relative "../cli/resources"
require_relative "../mcp/manager"
require_relative "../profile"
require_relative "../session/paused"
require_relative "../session/store"
require_relative "../tools/files"
require_relative "../tools/goal"
require_relative "../tools/path"
require_relative "../tools/pipeline"
require_relative "../tools/todo"
require_relative "messages"

module TLRuby
  module ACP
    # Reports when a tool starts to run, and keeps what edit and write changed:
    # the file is read right before the tool and right after it, while the
    # pipeline holds it.
    class Watch
      # A longer file is shown without its diff.
      DIFF_BYTES = 1024 * 1024
      CHANGING = %w[edit write].freeze

      def initialize(cwd, &started)
        @cwd = cwd
        @started = started
        @before = {} #: Hash[String, [String, String?]]
        @diffs = {} #: Hash[String, Hash[Symbol, String?]]
      end

      def name = "acp"

      def apply(context)
        context.hook("tool_execute") do |call|
          @started.call(call)
          remember(call)
        end
        context.hook("tool_result") { |outcome| compare(outcome.call.id) }
      end

      # The diff of the call, once.
      def diff(call_id) = @diffs.delete(call_id)

      private

      def remember(call)
        path = call.arguments["path"] if CHANGING.include?(call.name) && call.arguments.is_a?(Hash)
        return unless path.is_a?(String) && !path.include?("\0")

        path = Tools::Path.resolve(path, @cwd)
        readable, text = read(path)
        @before[call.id] = [path, text] if readable
      end

      # Returns nil, which leaves the result of the tool as it is.
      def compare(call_id)
        path, old = @before.delete(call_id)
        return unless path

        readable, new = read(path)
        @diffs[call_id] = { type: "diff", path: path, oldText: old, newText: new } if readable && new && new != old
        nil
      end

      # Whether what +path+ holds can be shown, and the text of it: nil for no
      # file.
      def read(path)
        return [true, nil] unless File.exist?(path)
        return [false, nil] unless File.file?(path) && File.size(path) <= DIFF_BYTES

        text = File.binread(path).force_encoding(Encoding::UTF_8)
        [text.valid_encoding?, text]
      rescue SystemCallError
        [false, nil]
      end
    end

    # One session of the client's: its folder, its session file, its plugins and
    # the prompt that runs.
    class Conversation
      # How long an approval request waits for the person at the client.
      APPROVAL_SECONDS = 600

      # The settings, the instructions and the keys are those of +cwd+, the
      # session's folder, never the folder tlruby was started in. What is wrong
      # with them raises here and is the error of session/new.
      def initialize(cwd, saved: nil, servers: {}, connection:, log:, notices:, args:, env:, tools:, limits:, retries:, plugins:, reporter: nil)
        @reporter = reporter
        @cwd = cwd
        @connection = connection
        @log = log
        @notices = notices
        @profile = profile_of(args, env)
        # Until it has been said.
        @first_run = CLI::FirstRun.new(@profile.folder) #: CLI::FirstRun?
        @tool_ids = {} #: Hash[String, String]
        @shown = {} #: Hash[String, bool]
        @warnings = [] #: Array[[String, String]]
        @cancel = nil #: TLRuby::Agent::Cancel?
        @agent = nil #: TLRuby::Agent::Loop?
        # Where a prompt waits for a usage limit to lift, until it is cancelled.
        @gate = LLM::Limit::Gate.new
        @task = nil #: Async::Task?
        @message_id = ""
        @streamed = false
        # Apart from the reactor, where Ruby warns about IO::Buffer on stderr.
        choice, config, chosen, link, @store = Tools::Files.apart { chosen_for(args, env, tools, saved) }
        @choice = choice
        @limits = limits || config.limits
        @retries = LLM::Retry.new(retries || config.retry)
        provider, @model, = chosen
        # Told when a prompt needs it, so that the session can be opened.
        @missing = (choice.missing_key(provider) unless link.key)
        spec = @spec = choice.spec(chosen)
        @log.puts("warning: #{spec.note}") if spec&.note
        @models = config.catalog.available { |name| choice.keyed?(name) }
        @session_id = @store.id
        @reporter&.log&.session_id = @session_id
        @command_revision = -1
        @plugin_commands = {} #: Hash[String, CommandNames::Entry]
        @kernel = boot(choice, provider, link, plugins, env)
        if config.disable_all_hooks
          @kernel.registry.disable_plugin_hooks
          @log.puts("warning: #{Hooks::DISABLED}")
        end
        @kernel.registry.pi.fire("session_start") { { reason: "startup" } }
        mcp = @mcp = MCP::Manager.new(args, choice, @kernel, @names, cwd: @cwd, home: env["HOME"].to_s,
                                      folder: @profile.folder, editor: servers)
        Tools::Files.apart { mcp.start }
        @kernel.registry.pi.mcp_servers_change(mcp.statuses) unless mcp.statuses.empty?
        @client = @kernel.service("llm") #: Conversation::_Client
        start_session(args, choice, chosen, link, saved)
        @guard = LLM::PrefixGuard.new(@store.last_prefix)
      rescue StandardError
        @mcp&.close
        @store&.close
        raise
      end

      def id = @store.id

      def running? = !@cancel.nil?

      def config
        options = @models.map { |spec| { value: "#{spec.provider}/#{spec.id}", name: spec.id } }
        current = "#{@client.provider}/#{@model}"
        return {} unless options.any? { |option| option[:value] == current }

        { configOptions: [{ id: "model", category: "model", type: "select", name: "Model",
                            currentValue: current, options: options }] }
      end

      def select_model(params)
        raise RequestError.invalid_request("session busy") if running?
        raise RequestError.invalid_params("unknown option") unless params.is_a?(Hash) && params["configId"] == "model"

        spec = @models.find { |item| "#{item.provider}/#{item.id}" == params["value"] }
        raise RequestError.invalid_params("unknown model") unless spec

        link = Tools::Files.apart { @choice.connection(spec.provider, model: spec) }
        raise RequestError.invalid_params("model unavailable") unless link.key

        clients = @kernel.service("llm_clients") #: LLM::Clients
        client = clients.build(provider: spec.provider, api: link.api, key: link.key.to_s, base_url: link.base_url,
                               images: spec.images?) #: Conversation::_Client
        thinking, = @choice.thinking(link, [spec.provider, spec.id, nil], used: @thinking,
                                     asked_before: @store.asked_thinking)
        @store.change_model(provider: spec.provider, model: spec.id, thinking: thinking)
        @client, @spec, @model, @thinking, @missing = client, spec, spec.id, thinking, nil
        config
      end

      def commands
        plugins = @kernel.registry.commands
        @command_revision = plugins.revision
        @plugin_commands = plugins.resolve(@resources.templates, @resources.skills)
        available = @resources.templates.templates.map do |template|
          name = template.name
          long = CommandNames::CORE.call(name) || CommandNames.long?(name) || plugins.qualified(name) ||
                 !CommandNames::NAME.match?(name)
          { name: long ? "prompt:#{name}" : name, description: template.description.to_s }
        end
        @resources.skills.commands(taken: @resources.taken).each do |_, skill|
          available << { name: "skill:#{skill.name}", description: skill.description.to_s }
        end
        @plugin_commands.each do |name, entry|
          available << { name: name, description: Profile.printable(entry.description) }
        end
        send_update({ sessionUpdate: "available_commands_update", availableCommands: available })
      end

      def replay
        @store.messages.each do |message|
          next if message.is_a?(LLM::UserMessage) && Note.note?(message.content)

          if message.is_a?(LLM::ToolResultMessage)
            status = message.is_error ? "failed" : "completed"
            send_update(Messages.tool_update(tool_id(message.tool_call_id), status, Messages.tool_content(message)))
            next
          end

          kind = message.is_a?(LLM::UserMessage) ? "user_message_chunk" : "agent_message_chunk"
          content = message.content
          blocks = content.is_a?(String) ? [LLM::Text.new(content)] : content
          message_id = SecureRandom.uuid
          blocks.each do |block|
            case block
            when LLM::Text then send_update(Messages.chunk(kind, block.text, message_id))
            when LLM::ToolCall
              call_id = @tool_ids[block.id] = unused(block.id)
              send_update(Messages.tool_call(call_id, block.name, block.arguments, @cwd))
            end
          end
        end
      end

      # Answers +content+ in a task of its own. Yields the result of the prompt,
      # or the error, when the session takes a prompt again.
      def start(content, &answered)
        cancel = @cancel = TLRuby::Agent::Cancel.new
        @task = Async do
          Fiber[ErrorLog::SESSION] = @session_id
          answered.call(answer(content, cancel))
        rescue RequestError => error
          answered.call(error)
        rescue StandardError => error
          @reporter&.record("acp.prompt", error, handled: "answered the prompt with an error",
                                                 data: { prompt: content })
          answered.call(RequestError.new(error.message, code: RequestError::INTERNAL_ERROR))
        end
      end

      # The client's cancel is the user giving up, a limit's wait too.
      def cancel
        @agent&.decline
        @cancel&.abort!
      end

      # Waits +seconds+ for the running prompt to end, then stops it.
      def finish(seconds)
        task = @task
        return unless task

        Async::Task.current.with_timeout(seconds) { task.wait }
      rescue Async::TimeoutError
        task&.stop
      end

      def close
        owner = @kernel.service("tasks") #: Tasks
        owner.close
        @kernel.registry.pi.fire("session_shutdown") { { reason: "quit" } }
        @mcp&.close
        @kernel.plugins.reverse_each { |name| @kernel.unload(name) }
      end

      def report_servers
        @mcp&.drain_warnings&.each do |title|
          @log.puts("warning: #{title}")
          @warnings << [title, "The model cannot use tools from this server."]
        end
        warn_client if @notices
      end

      private

      # The result of the prompt. The session takes the next one before the
      # client is told.
      def answer(content, cancel)
        run(content, cancel)
      ensure
        @cancel = nil
      end

      # The profile of the command line or of TLRUBY_PROFILE. An editor is not
      # asked anything, so one that is not there is refused.
      def profile_of(args, env)
        profile = Profile.select(home: env["HOME"].to_s, env: env, option: args.profile, cwd: @cwd)
        raise Profile::Refused, profile.missing(screen: false) unless profile.exist?

        profile.notices.each { @log.puts("warning: #{_1}") }
        profile
      end

      def chosen_for(args, env, tools, saved)
        config = Config.load(home: env["HOME"].to_s, cwd: @cwd, env: env, folder: @profile.folder,
                             project: !args.no_approve?)
        choice = CLI::Choice.new(args, config: config, cwd: @cwd, tools: tools, warnings: @log)
        config.notices.each { |notice| choice.say(notice) }
        take_up_skills(choice, config, args, env)
        store = open_store(args, choice.session_folder, saved)
        chosen = choice.model(store.model)
        [choice, config, chosen, choice.connection(chosen.first, model: choice.spec(chosen)), store]
      rescue StandardError
        store&.close
        raise
      end

      # Skills and prompt templates. There is nobody to ask about a folder, so an
      # untrusted project's are not used, which the log and the editor are told.
      def take_up_skills(choice, config, args, env)
        home = env["HOME"].to_s
        resources = @resources = CLI::Resources.new(args, config: config, home: home, cwd: @cwd, env: env,
                                                          agent_dir: @profile.folder)
        resources.open(screen: false).each do |notice|
          choice.say(notice)
          @warnings << [notice, "tlruby goes on without it"]
        end
        choice.skills = resources.skills.prompt
      end

      def open_store(args, folder, saved)
        if saved
          folder ||= @profile.session_folder(@cwd)
          path = Session::Store.local(folder, saved, cwd: @cwd) if folder && !args.no_session?
          unless path && File.file?(path) && !File.symlink?(path) && File.readable?(path)
            raise RequestError.invalid_params("session not found")
          end

          store = Session::Store.open(path, cwd: @cwd, warnings: @log)
          return store if store.id == saved && store.cwd == @cwd

          store.close
          raise RequestError.invalid_params("session changed")
        end

        return Session::Store.memory(cwd: @cwd) if args.no_session?

        folder ||= @profile.session_folder(@cwd)
        return Session::Store.create(folder, cwd: @cwd, warnings: @log) if folder

        @log.puts("warning: HOME is not set, so this conversation is not saved")
        Session::Store.memory(cwd: @cwd)
      end

      def boot(choice, provider, link, plugins, env)
        asker = ->(question, call) { ask(question, call) }
        names = @names = choice.tools
        notice = ->(text) { tell("Judge", text) }
        confirm = ->(reason, call, once_only) { confirm(reason, call, once_only) }
        policy = ->(made) { choice.policy(made, session: @store, notice: notice, confirm: confirm) }
        kernel = CLI.boot(choice.environment(provider, link), warnings: @log, tools: names, provider: provider,
                                                              cwd: @cwd, asker: asker, policy: policy,
                                                              images: @spec&.images? != false, reporter: @reporter)
        @watch = Watch.new(@cwd) { |call| send_update(Messages.tool_update(tool_id(call.id), "in_progress")) }
        [Session::Plugin.new(@store, warnings: @log), Tools::Todo::Plugin.new, Tools::Goal::Plugin.new(@store),
         *plugins, @watch].each { |plugin| kernel.load(plugin) }
        @file_plugins = choice.load_files(kernel, names, @profile, env)
        kernel
      end

      # One guard for the session, so that it knows what was asked before. The
      # editor is shown the list as its plan.
      def keep_todo(settings, pipeline)
        board = @kernel.service("todo") #: Todo::Board
        board.attach(@store)
        board.watch { |list| send_update(Messages.plan(list.items)) }
        offered = pipeline.tools.any? { |tool| tool.name == "todo" }
        TLRuby::Agent::TodoGuard.new(board, on: settings.go_on && offered)
      end

      # The system prompt is built once, so that every request of the session
      # starts with the same bytes.
      def start_session(args, choice, chosen, link, saved)
        pipeline = @kernel.service("tools") #: Tools::Pipeline
        prompt = Tools::Files.apart do
          custom = CLI::Choice.prompt_text(args.system_prompt)
          append = args.append_system_prompt.filter_map { |given| CLI::Choice.prompt_text(given) }
          choice.system_prompt(chosen, pipeline.tools.map(&:name), custom: custom, append: append)
        end
        @system_prompt = prompt.text
        @compactor = TLRuby::Agent::Compactor.new(session: @store, settings: choice.compaction, reporter: @reporter,
                                                  events: @kernel.registry.pi)
        owner = @kernel.service("tasks") #: Tasks
        owner.enabled = choice.background
        owner.attach(@store, mode: :acp)
        pipeline.tasks = owner
        pipeline.resources = @resources
        pipeline.start_files
        @todo = keep_todo(choice.todo, pipeline)
        @thinking, asked = choice.thinking(link, chosen, used: @store.thinking, asked_before: @store.asked_thinking)
        @store.start(provider: @client.provider, model: @model, thinking: @thinking, asked: asked) unless saved
        choice.tell(chosen, link, prompt)
      end

      # A key command that failed, as of a locked password store, is asked once
      # more with each prompt until it gives a key.
      def retake_key
        provider = @client.provider
        spec = @spec
        link = Tools::Files.apart { @choice.connection(provider, model: spec) }
        return unless link.key

        clients = @kernel.service("llm_clients") #: LLM::Clients
        client = clients.build(provider: provider, api: link.api, key: link.key.to_s, base_url: link.base_url,
                               images: !spec || spec.images?) #: untyped # an LLM client, as the service "llm" is
        @client = client
        @missing = nil
      end

      # +content+ as hooks of input leave the text +sent+ and the images, and
      # whether one took the prompt for itself.
      def heard(content, sent, events)
        images = content.drop(1).grep(LLM::Image) #: Array[LLM::Image]
        text, kept = events.input(sent, images, source: "rpc")
        return [content, true] unless text
        return [content, false] if text == sent && kept == images

        rest = content.drop(1).grep_v(LLM::Image) #: Array[LLM::Text]
        made = [LLM::Text.new(text), *rest, *kept.to_a] #: Array[LLM::input]
        [made, false]
      end

      def plugin_command?(text)
        line = text.strip
        return false unless line.start_with?("/")

        name, _, argument = line.delete_prefix("/").partition(" ")
        entry = @plugin_commands[name] || @kernel.registry.commands.qualified(name)
        return false unless entry

        entry.run.call(argument.strip)
        true
      end

      def run(content, cancel)
        @started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @file_plugins&.refresh
        commands if @kernel.registry.commands.revision != @command_revision
        introduce
        warn_client
        return finished("end_turn", "the prompt is empty") if content.all? { |block| block.text.strip.empty? }

        if content.one? && plugin_command?(content.fetch(0).text)
          commands if @kernel.registry.commands.revision != @command_revision
          return finished("end_turn", "plugin command")
        end

        retake_key if @missing
        missing = @missing
        raise RequestError.new(missing, code: RequestError::INTERNAL_ERROR) if missing

        # A skill or a prompt template the first block calls is filled in.
        first = content.fetch(0)
        refused = +""
        # The file is read apart from the reactor, where Ruby warns about IO::Buffer.
        sent = Fiber.blocking do
          @resources.expand(first.text) do |message|
            @log.puts("warning: #{message}")
            refused << message
          end
        end
        return finished("end_turn", refused) unless sent

        content = [LLM::Text.new(sent), *content.drop(1)] unless sent == first.text
        events = @kernel.registry.pi
        content, taken = heard(content, sent, events)
        return finished("end_turn", "a hook took the prompt") if taken

        overflowed = false
        pipeline = @kernel.service("tools") #: Tools::Pipeline
        agent = @agent = TLRuby::Agent::Loop.new(
          compactor: @compactor, todo: @todo,
          client: @client, pipeline: pipeline, model: @model,
          system_prompt: @system_prompt, thinking: @thinking, spec: @spec,
          messages: @store.resume, controller: TLRuby::Agent::Controller.new(limits: @limits), guard: @guard,
          record: ->(verdict) { @store.keep_verdict(verdict) }, notice: ->(text) { @log.puts(text) },
          retries: @retries, on_overflow: ->(_reply) { overflowed = true },
          gate: @gate, keep_pause: ->(pause) { TLRuby::Session::Paused.keep(@store, pause) }, events: events,
          keep_result: ->(message) { @store.keep_result(message) },
          notes: TLRuby::Agent::Notes.new(pipeline: pipeline, todo: @todo, session: @store),
          prompt_cache_key: @store.id
        )
        agent.run([LLM::UserMessage.new(content: content)], signal: cancel) { |event| handle(event) }
        events.fire("agent_settled") { { aborted: cancel.aborted? } }
        ending(agent, cancel, overflowed)
      end

      # The stop reason the verdict on the run comes to.
      def ending(agent, cancel, overflowed)
        verdict = agent.verdict
        raise "the run ended without a verdict" unless verdict
        return finished("cancelled", "the run was cancelled") if cancel.aborted? || verdict.kind == :cancelled

        case verdict.kind
        when :limit
          tokens = @limits.tokens
          stopped(tokens && agent.spent.total >= tokens ? "max_tokens" : "max_turn_requests", verdict.reason)
        when :blocked
          return stopped("end_turn", verdict.reason) if @todo&.blocked

          unless overflowed || cut_off?(agent)
            raise RequestError.new(verdict.reason, code: RequestError::INTERNAL_ERROR)
          end

          stopped("max_tokens", verdict.reason)
        else finished("end_turn", verdict.reason)
        end
      end

      def cut_off?(agent)
        reply = agent.messages.reverse_each.find { |message| message.is_a?(LLM::AssistantMessage) }
        reply.is_a?(LLM::AssistantMessage) && reply.stop_reason == "length"
      end

      def stopped(stop_reason, why)
        tell("tlruby stopped", why)
        finished(stop_reason, why)
      end

      def finished(stop_reason, why) = { stopReason: stop_reason, _meta: { tlruby: { reason: why } } }

      def handle(event)
        case event.type
        when "message_start" then new_message if event.message.is_a?(LLM::AssistantMessage)
        when "message_update" then stream(event.assistant_event)
        when "message_end" then record(event.message)
        when "auto_retry_start" then retrying(event)
        when "limit_wait_start" then waiting(event)
        when "tool_execution_start" then tool_started(event)
        when "tool_execution_update" then tool_progress(event)
        when "tool_execution_end" then tool_ended(event)
        when "compaction_end" then summarized(event)
        when "summarization_retry_scheduled"
          @log.puts("the summary request failed and is made again: #{event.error_message}")
        end
      end

      def summarized(event)
        event = event #: TLRuby::Agent::CompactionEvent
        line = event.line
        tell("tlruby summarized", line) if line
      end

      def new_message
        @message_id = SecureRandom.uuid
        @streamed = false
      end

      def stream(event)
        return unless event

        update = { "text_delta" => "agent_message_chunk", "thinking_delta" => "agent_thought_chunk" }[event.type]
        return unless update

        @streamed = true
        send_update(Messages.chunk(update, event.delta.to_s, @message_id))
      end

      def record(message)
        return unless message

        @store.record(message)
        @store.auto_name! if message.is_a?(LLM::UserMessage) || message.is_a?(LLM::AssistantMessage)
      end

      # ACP cannot take text back, so the client is told that what it was shown
      # of the failed reply no longer counts.
      def retrying(event)
        @store.omit_failed_reply
        told = "retry #{event.attempt} of #{event.max_attempts} in #{event.delay_ms.to_i / 1000.0}s"
        @log.puts("#{told}: #{event.error_message}")
        return unless @streamed

        tell("the answer above was cut off and is discarded", "#{event.error_message}; #{told}")
      end

      def waiting(event)
        @store.omit_failed_reply if event.message
        told = LLM::Pause.new(why: "usage_limit", message: event.error_message.to_s, resets_at: event.resets_at).notice
        @log.puts("#{told}: #{event.error_message}")
        tell(told, "tlruby goes on by itself then. Cancel to stop here.")
      end

      def tool_started(event)
        call_id = event.tool_call_id.to_s
        @tool_ids[call_id] = unused(call_id)
        send_update(Messages.tool_call(tool_id(call_id), event.tool_name.to_s, event.args, @cwd))
      end

      # A client knows a call by its id, which some servers give out again.
      def unused(call_id)
        candidate = call_id
        number = 1
        candidate = "#{call_id}-#{number += 1}" while @shown[candidate]
        @shown[candidate] = true
        candidate
      end

      def tool_id(call_id) = @tool_ids.fetch(call_id, call_id)

      # A later partial result outdates one the client has not been sent.
      def tool_progress(event)
        partial = event.partial_result
        return unless partial

        id = tool_id(event.tool_call_id.to_s)
        send_update(Messages.tool_update(id, "in_progress", Messages.tool_content(partial)), key: "#{self.id}/#{id}")
      end

      def tool_ended(event)
        result = event.result
        return unless result

        call_id = event.tool_call_id.to_s
        diff = @watch&.diff(call_id)
        content = Messages.tool_content(result)
        content = [diff, *content] if diff && !result.is_error
        status = result.is_error ? "failed" : "completed"
        send_update(Messages.tool_update(tool_id(call_id), status, content))
      end

      # Asks the client whether a call a plugin has a question about may run.
      # Returns true, or why it may not.
      def ask(question, call)
        cancel = @cancel
        return "Not run: #{Messages.refusal(:cancelled)}." if cancel.nil? || cancel.aborted?

        shown = "#{question}\nWorking folder: #{@cwd}\nScope: this one call"
        refusal = Messages.refusal(approval(shown, call, cancel))
        return "Not run: #{refusal}." if refusal

        true
      end

      # The policy's question about a final action. A turn that was cancelled
      # permits nothing, whatever the client answers.
      def confirm(reason, call, once_only)
        cancel = @cancel
        return :deny if cancel.nil? || cancel.aborted?

        options = once_only ? Messages::ONCE_OPTIONS : Messages::CONFIRM_OPTIONS
        answer = approval(reason, call, cancel, options)
        cancel.aborted? ? :deny : Messages.chosen(answer, options)
      end

      # The client's answer to an approval request, :cancelled, or :expired when
      # none came in APPROVAL_SECONDS or in what is left of the run's time.
      def approval(question, call, cancel, options = Messages::PERMISSION_OPTIONS)
        limit = @limits.seconds
        # The Float comes first, so that what is left is a Float too.
        left = @started - Process.clock_gettime(Process::CLOCK_MONOTONIC) + limit if limit
        @connection.request("session/request_permission",
                            Messages.permission(id, tool_id(call.id), question, call, options),
                            cancel: cancel, seconds: left && left < APPROVAL_SECONDS ? left : APPROVAL_SECONDS)
      end

      # The first run says once how tools are permitted. It is said with
      # the first prompt, when the client knows the session.
      def introduce
        first = @first_run or return
        @first_run = nil
        return unless first.due?

        title = "How tools are permitted"
        tell(title, CLI::FirstRun::NOTICE)
        failed = first.record
        tell(title, failed) if failed
      end

      def warn_client
        @warnings.shift(@warnings.size).each { |title, description| tell(title, description) }
      end

      # A notice where the client shows them, else part of the answer.
      def tell(title, description)
        return send_update(Messages.notice(title, description)) if @notices

        send_update(Messages.chunk("agent_message_chunk", "\n\n[tlruby: #{title}: #{description}]\n\n",
                                   SecureRandom.uuid))
      end

      def send_update(update, key: nil)
        @connection.notify("session/update", { sessionId: id, update: update }, key: key)
      end
    end

    # `tlruby --acp`: an ACP v1 agent for one client over stdio.
    class Agent
      # How long stopping may take before what still runs is torn down, and how
      # long the client has to take what is left to say.
      SHUTDOWN_SECONDS = 2.0
      SIGNALS = %w[INT TERM HUP].freeze

      # Where logs and warnings go. Written from a thread: in the reactor's,
      # Ruby warns about IO::Buffer.
      class Log
        def initialize(io)
          @io = io
        end

        def puts(text) = Tools::Files.apart { @io.puts(text) }
      end

      # Serves until the client closes its end or a signal arrives. Returns the
      # exit status. The keywords are what every conversation is booted with.
      def self.serve(args:, env:, tools:, limits:, retries:, plugins:, reporter:)
        input = $stdin.dup
        output = $stdout.dup
        # Standard output carries the protocol only: whatever else prints, a
        # plugin or a child process, ends up on standard error, and nothing but
        # this reads standard input.
        $stdin.reopen(File::NULL)
        $stdout.reopen($stderr)
        $stdout.sync = true
        stdio = Stdio.new(input, output)
        log = Log.new($stderr)
        reporter.say = ->(line) { log.puts(line) }
        agent = new(stdio, log, loadable: !args.no_session?, reporter: reporter) do |cwd, connection, notices, saved, servers|
          Conversation.new(cwd, saved: saved, servers: servers, connection: connection, log: log, notices: notices, args: args, env: env, tools: tools,
                                limits: limits, retries: retries, plugins: plugins, reporter: reporter)
        end
        begin
          ErrorLog::RunMarker.new(reporter.log).guard { agent.run }
        ensure
          stdio.close(SHUTDOWN_SECONDS)
        end
      end

      # +open+ boots the conversation of a new session.
      def initialize(stdio, log, loadable: true, reporter: nil, &open)
        @loadable = loadable
        @stdio = stdio
        @open = open
        @connection = Connection.new(stdio, log, reporter: reporter)
        @conversations = {} #: Hash[String, Conversation]
        @initialized = false
        @notices = false
      end

      def run
        stopped_by = nil #: Integer?
        trapped(->(signal) { stopped_by = signal }) do
          Sync do
            @connection.serve(self)
          ensure
            stop
          end
        end
        stopped_by ? 128 + stopped_by : 0
      ensure
        @conversations.each_value(&:close)
      end

      # A request of the client's, answered here or by the task it starts.
      def request(name, params, id)
        return initialize_connection(params, id) if name == "initialize"
        raise RequestError.invalid_request("initialize comes first") unless @initialized

        case name
        when "session/new" then new_session(params, id, nil)
        when "session/load" then new_session(params, id, Messages.session_id(params))
        when "session/set_config_option"
          session = @conversations[Messages.session_id(params)]
          raise RequestError.invalid_params("unknown session") unless session

          @connection.respond(id, session.select_model(params))
        when "session/prompt" then prompt(params, id)
        else raise RequestError.new("Method not found: #{name}", code: RequestError::METHOD_NOT_FOUND)
        end
      end

      # A cancel of a session that is not known or runs nothing is ignored.
      def notification(name, params)
        @conversations[Messages.session_id(params)]&.cancel if name == "session/cancel"
      end

      private

      def initialize_connection(params, id)
        result = Messages.initialize_result(params)
        result[:agentCapabilities] = Messages::CAPABILITIES.merge(loadSession: false) unless @loadable
        @notices = Messages.notices?(params)
        @initialized = true
        @connection.respond(id, result)
      end

      def new_session(params, id, saved)
        cwd, servers = Messages.new_session(params)
        raise RequestError.invalid_request("session already open") if saved && @conversations.key?(saved)

        conversation = @open.call(cwd, @connection, @notices, saved, servers)
        @conversations[conversation.id] = conversation
        conversation.replay if saved
        result = conversation.config
        result[:sessionId] = conversation.id unless saved
        @connection.respond(id, result)
        conversation.report_servers
        conversation.commands
      end

      def prompt(params, id)
        session_id = Messages.session_id(params)
        conversation = @conversations[session_id]
        unless conversation
          raise RequestError.new("Unknown session: #{session_id}", code: RequestError::RESOURCE_NOT_FOUND,
                                                                   data: { sessionId: session_id })
        end

        content = Messages.prompt(params)
        raise RequestError.invalid_request("a prompt is already running in this session") if conversation.running?

        conversation.start(content) do |answer|
          answer.is_a?(RequestError) ? @connection.refuse(id, answer) : @connection.respond(id, answer)
        end
      end

      # Stops everything that runs: the client is gone or tlruby was told to end.
      def stop
        @conversations.each_value(&:cancel)
        @conversations.each_value { |conversation| conversation.finish(SHUTDOWN_SECONDS) }
      end

      # A signal ends the input, so that running tools are stopped on the way out.
      def trapped(noted)
        reader, writer = IO.pipe
        watcher = Thread.new { interrupt_on(reader, noted) }
        before = SIGNALS.to_h { |name| [name, trap(name) { writer.write_nonblock("#{Signal.list[name]}\n") }] }
        begin
          yield
        ensure
          before.each { |name, handler| trap(name, handler) }
          writer.close
          watcher.join
          reader.close
        end
      end

      def interrupt_on(reader, noted)
        line = reader.gets
        return unless line

        noted.call(line.to_i)
        @stdio.interrupt
      end
    end
  end
end
