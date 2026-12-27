# frozen_string_literal: true

require_relative "../note"
require_relative "values"

module TLRuby
  class PiHooks
    # The places of the program that raise an event and go by what came back.
    # Each takes and returns tlruby's own objects, and does nothing but return
    # what it was given when nothing is hooked.
    module Calls
      # What to send for the user's text: [text, images], or nil when nothing is
      # to be sent, because a hook handled it or a guarding one failed.
      def input(text, images = [], source: "interactive", streaming_behavior: nil)
        outcome = fire("input") do
          { text: text, images: images.map { |image| Values.wire(image.to_h) }, source: source,
            streaming_behavior: streaming_behavior }.compact
        end
        return [text, images] unless outcome
        return if outcome.out[:handled]
        return [text, images] unless outcome.out[:changed]

        [Hooks.masked(outcome.event[:text]), Values.blocks(outcome.event[:images])]
      rescue Hooks::Refused
        # The hook's failure has been reported, and nothing is sent past it.
        nil
      end

      # The arguments a call is to run with, as the hooks at "tool_arguments"
      # left them.
      def tool_arguments(call, arguments)
        return arguments unless @hooks.hooked?("tool_arguments")

        request = Hooks::ToolRequest.new(id: call.id, name: call.name, arguments: arguments)
        same = ->(answer) { answer.is_a?(Hooks::ToolRequest) && answer.id == call.id && answer.name == call.name }
        answered = @hooks.call("tool_arguments", request, subject: call.name, accept: same) { |asked| asked }
        # A copy of its own, as the tool may change what it is given.
        Marshal.load(Marshal.dump(answered.arguments))
      end

      # What the tool the block runs gave, as the hooks at "tool" left it: they
      # may answer themselves, and may not change what it runs with.
      def around_tool(call, arguments)
        return yield unless @hooks.hooked?("tool")

        request = Hooks::ToolRequest.new(id: call.id, name: call.name, arguments: arguments)
        result = ->(answer) { answer.is_a?(Tools::Result) }
        @hooks.call("tool", request, subject: call.name, accept: result) do |asked|
          unless asked.arguments == arguments
            raise ArgumentError, "the arguments of a tool cannot be changed at \"tool\": use \"tool_arguments\""
          end

          yield
        end
      end

      # [why the call is blocked or nil, the arguments to run it with].
      def tool_call(call, arguments)
        outcome = fire("tool_call", subject: call.name) do
          { tool_call_id: call.id, tool_name: call.name, input: arguments }
        end
        return [nil, arguments] unless outcome
        return [outcome.out[:reason], arguments] if outcome.out[:block]

        # A copy of its own, as the tool may change what it is given.
        [nil, outcome.out[:input] ? Marshal.load(Marshal.dump(outcome.event[:input])) : arguments]
      end

      def tool_result(call, arguments, result)
        outcome = fire("tool_result", subject: call.name) do
          { tool_call_id: call.id, tool_name: call.name, input: arguments, **Values.result(result) }
        end
        return result unless outcome&.out&.fetch(:changed, false)

        reviewed(result, outcome.event)
      end

      # The messages of one request. What is kept is not changed.
      def context(messages)
        outcome = fire("context") { { messages: messages.map { |message| Values.wire(message.to_h) } } }
        return messages.dup unless outcome&.out&.fetch(:changed, false)

        Values.messages(messages, outcome.event[:messages])
      end

      # Puts what the hooks made of the body into +payload+ itself, which the
      # client goes on to send.
      def before_provider_request(payload)
        outcome = fire("before_provider_request") { { payload: Values.plain(payload) } }
        payload.replace(outcome.event[:payload]) if outcome&.out&.fetch(:changed, false)
        payload
      end

      def after_provider_response(response)
        fire("after_provider_response") { { status: response.code.to_i, headers: response.each_header.to_h } }
        nil
      end

      # What is to be told of each response of a request, or nil when nothing
      # is hooked.
      def response_listener
        return unless heard?("after_provider_response")

        ->(response) { after_provider_response(response) }
      end

      # [the messages the hooks add, the system prompt for this run or nil].
      def before_agent_start(prompts, system_prompt)
        outcome = fire("before_agent_start") do
          content = prompts.first&.content
          blocks = content.is_a?(String) ? [LLM::Text.new(content)] : content.to_a
          { message_type: "user", prompt: blocks.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join("\n"),
            images: blocks.grep(LLM::Image).map { |image| Values.wire(image.to_h) },
            system_prompt: system_prompt.to_s }
        end
        return [[], nil] unless outcome

        added = outcome.out.fetch(:messages, []).map { |said| custom(said) }
        [added, outcome.out[:system_prompt]]
      end

      # +message+ with what the hooks made of its content.
      def message_end(message)
        outcome = fire("message_end") { { message: Values.wire(message.to_h) } }
        return message unless outcome&.out&.fetch(:changed, false)

        said = outcome.event[:message]
        said == Values.wire(message.to_h) ? message : replaced(message, said)
      end

      # Whether a hook of a session_before_ event said to leave it be, or a
      # guarding one failed.
      def cancelled?(name, &)
        fire(name, &)&.out&.fetch(:cancel, false) || false
      rescue Hooks::Refused
        # The hook's failure has been reported.
        true
      end

      # Do not serialize a server or a diagnostic: neither a definition nor
      # a reply from an untrusted server belongs in an observer event.
      def mcp_servers_change(servers)
        fire("mcp_servers_change") do
          visible = servers.map do |server|
            name = server.name.match?(/\A[A-Za-z0-9_-]{1,48}\z/) ? Hooks.masked(server.name) : "[invalid name]"
            source = %w[profile project editor].include?(server.source) ? server.source : "unknown"
            { name: name, source: source, state: server.state.to_s, tool_count: server.tools.size }
          end
          { servers: visible }
        end
        nil
      end

      def model_select(model, previous, source)
        fire("model_select") do
          { model: Values.model(model), previous_model: previous && Values.model(previous), source: source }.compact
        end
        nil
      end

      def thinking_level_select(level, previous)
        return if level == previous

        fire("thinking_level_select") { { level: level, previous_level: previous } }
        nil
      end

      # What a hook answered a ! line with in place of running it, or nil.
      # Raises Hooks::Refused when a guarding one failed.
      def user_bash(command, excluded, cwd)
        outcome = fire("user_bash") { { command: command, exclude_from_context: excluded, cwd: cwd } }
        outcome&.out&.fetch(:result, nil)
      end

      # What changes the headers of a request before it is sent, or nil when
      # nothing is hooked.
      def header_rewriter
        return unless heard?("before_provider_headers")

        lambda do |headers|
          outcome = fire("before_provider_headers") { { headers: headers.dup } }
          outcome&.out&.fetch(:changed, false) ? outcome.event[:headers] : headers
        end
      end

      # Whether a summary is to be left out, as a hook of
      # session_before_compact said.
      def compaction_cancelled?(plan, entries, instructions:, reason:, will_retry:)
        cancelled?("session_before_compact") do
          { preparation: { first_kept_entry_id: plan.first_kept_id, tokens_before: plan.tokens_before },
            branch_entries: Values.wire(entries), custom_instructions: instructions, reason: reason,
            will_retry: will_retry }
        end
      end

      # Tells how a summary came out.
      def compacted(result, reason:, will_retry:)
        if result.status == :compacted
          fire("session_compact") do
            { compaction_entry: Values.wire(result.entry), reason: reason, will_retry: will_retry }
          end
        else
          fire("session_compact_failed") do
            { reason: reason, error_message: result.error, aborted: result.status == :cancelled,
              will_retry: will_retry }.compact
          end
        end
        nil
      end

      # +listener+ of a run's events, with the hooks told of each before it.
      def listening(listener)
        turn = -1
        lambda do |event|
          turn += 1 if event.type == "turn_start"
          told(event, turn)
          listener.call(event)
        end
      end

      private

      OBSERVED = %w[agent_start agent_end turn_start turn_end message_start message_update tool_execution_start
                    tool_execution_update tool_execution_end].freeze
      private_constant :OBSERVED

      def told(event, turn)
        name = event.type
        return unless OBSERVED.include?(name)

        subject = event.tool_name
        fire(name, subject: subject) { fields(event, turn) }
      end

      # The fields of a run's event, under Pi's names.
      def fields(event, turn)
        call = { tool_call_id: event.tool_call_id, tool_name: event.tool_name }
        case event.type
        when "agent_end" then { messages: event.messages.to_a.map { |message| Values.wire(message.to_h) } }
        when "turn_start" then { turn_index: turn, timestamp: LLM.now_ms }
        when "turn_end"
          { turn_index: turn, message: Values.wire(event.message.to_h),
            tool_results: event.tool_results.to_a.map { |message| Values.wire(message.to_h) } }
        when "message_start" then { message: Values.wire(event.message.to_h) }
        when "message_update"
          { message: Values.wire(event.message.to_h),
            assistant_message_event: Values.wire(event.assistant_event.to_h) }
        when "tool_execution_start" then { **call, args: Values.plain(event.args) }
        when "tool_execution_update"
          partial = event.partial_result
          { **call, args: Values.plain(event.args), partial_result: partial && Values.result(partial) }.compact
        when "tool_execution_end"
          result = event.result
          { **call, result: result && Values.result(result).slice(:content, :details), is_error: event.is_error,
            duration_ms: event.duration_ms }.compact
        else {}
        end
      end

      # +result+ as the hooks left it: what none of them changed stays the
      # tool's own object, not the plain copy the hooks were shown.
      def reviewed(result, event)
        was = Values.result(result)
        content = event[:content] == was[:content] ? result.content : Values.blocks(event[:content])
        details = if event[:details] == was[:details] then result.details
                  else Marshal.load(Marshal.dump(event[:details])).transform_keys(&:to_sym)
                  end
        Tools::Result.new(content, details: details, is_error: event[:is_error])
      end

      def custom(said)
        content = said[:content]
        Values::CustomMessage.new(
          custom_type: said[:custom_type],
          content: Values.masked(content.is_a?(String) ? [LLM::Text.new(content)] : Values.blocks(content)),
          display: said.fetch(:display, true), details: said[:details] && Marshal.load(Marshal.dump(said[:details]))
        )
      end

      def replaced(message, said)
        parsed = Values.message(said) or raise ArgumentError, "a message cannot be read"

        # untyped: the role is the same, so the content is of the kind the message holds.
        content = Values.masked(parsed.content) #: untyped
        case message
        when LLM::AssistantMessage then message.with_content(content)
        when Note
          # Redaction must not convert a task wake into user input, which
          # would reset the unattended-run counter and persist the wrong role.
          text = content.is_a?(String) ? content : content.grep(LLM::Text).map(&:text).join("\n")
          Note.new(content: Note.note?(text) ? text : Note.wrap(text), timestamp: message.timestamp)
        when Values::CustomMessage
          Values::CustomMessage.new(custom_type: message.custom_type, content: content,
                                    display: message.display, details: message.details, timestamp: message.timestamp)
        when LLM::ToolResultMessage
          LLM::ToolResultMessage.new(tool_call_id: message.tool_call_id, tool_name: message.tool_name,
                                     content: content, is_error: said[:is_error],
                                     timestamp: message.timestamp,
                                     details: Marshal.load(Marshal.dump(said[:details] || {})))
        else LLM::UserMessage.new(content: content, timestamp: message.timestamp)
        end
      end
    end
  end
end
