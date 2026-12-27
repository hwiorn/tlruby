# frozen_string_literal: true

require_relative "../llm/message"
require_relative "../mcp/settings"
require_relative "../session/export"
require_relative "../tools/path"
require_relative "connection"

module TLRuby
  module ACP
    # What tlruby's side of ACP v1 looks like: the parameters it takes and the
    # payloads it sends. Nothing here keeps state.
    module Messages
      PROTOCOL_VERSION = 1
      # What is implemented; nothing else is advertised.
      CAPABILITIES = { loadSession: true,
                       promptCapabilities: { image: false, audio: false, embeddedContext: false },
                       mcpCapabilities: { http: false, sse: false },
                       sessionCapabilities: {} #: Hash[Symbol, LLM::json]
                     }.freeze
      KINDS = { "read" => "read", "bash" => "execute", "edit" => "edit", "write" => "edit",
                "grep" => "search", "find" => "search", "ls" => "search" }.freeze
      PERMISSION_OPTIONS = [{ optionId: "allow", name: "Allow", kind: "allow_once" },
                            { optionId: "reject", name: "Reject", kind: "reject_once" }].freeze
      # Of a final action the policy asks about.
      CONFIRM_OPTIONS = [{ optionId: "allow", name: "Once", kind: "allow_once" },
                         { optionId: "session", name: "This session", kind: "allow_always" },
                         { optionId: "always", name: "Always", kind: "allow_always" },
                         { optionId: "reject", name: "No", kind: "reject_once" }].freeze
      # Of an action no lasting permission may cover.
      ONCE_OPTIONS = [CONFIRM_OPTIONS.fetch(0), CONFIRM_OPTIONS.fetch(3)].freeze
      ANSWERS = { "allow" => :once, "session" => :session, "always" => :always }.freeze #: Hash[String, :once | :session | :always]
      # Characters that would not be seen, or would reorder what stands around them.
      UNSEEN = /[[:cntrl:]\p{Cf}&&[^\n]]/
      TITLE_LENGTH = 120

      def self.initialize_result(params)
        version = object(params)["protocolVersion"]
        unless version.is_a?(Integer) && version.between?(0, 65_535)
          raise RequestError.invalid_params("protocolVersion is a number from 0 to 65535")
        end

        # Version 1 is the only one, so it answers every request.
        { protocolVersion: PROTOCOL_VERSION, agentCapabilities: CAPABILITIES, authMethods: [],
          agentInfo: { name: "tlruby", title: "tlruby", version: VERSION } }
      end

      # Whether the client shows notices.
      def self.notices?(params)
        capabilities = object(params)["clientCapabilities"]
        session = capabilities["session"] if capabilities.is_a?(Hash)
        session.is_a?(Hash) && !session["notices"].nil?
      end

      # The folder of session/new and its ephemeral stdio definitions.
      def self.new_session(params)
        cwd = object(params)["cwd"]
        raise RequestError.invalid_params("cwd is a string") unless cwd.is_a?(String)
        raise RequestError.invalid_params("cwd must be an absolute path: #{cwd}") unless File.absolute_path?(cwd)
        raise RequestError.invalid_params("cwd is not a directory: #{cwd}") unless File.directory?(cwd)

        [File.expand_path(cwd), server_definitions(object(params)["mcpServers"])]
      end

      def self.server_definitions(servers)
        raise RequestError.invalid_params("mcpServers is a list of objects") unless servers.is_a?(Array)

        definitions = {} #: MCP::Manager::entries
        servers.each do |server|
          raise RequestError.invalid_params("invalid stdio server") unless server.is_a?(Hash)

          name = server["name"]
          command = server["command"]
          args = server["args"]
          env = server["env"]
          unless name.is_a?(String) && !definitions.key?(name) && command.is_a?(String) &&
                 !command.include?("\0") && File.absolute_path?(command) && args.is_a?(Array) &&
                 env.is_a?(Array) && (server.keys & %w[type url headers]).empty?
            raise RequestError.invalid_params("invalid stdio server")
          end
          values = {} #: Hash[String, LLM::json]
          env.each do |pair|
            raise RequestError.invalid_params("invalid stdio env") unless pair.is_a?(Hash)

            key = pair["name"]
            raise RequestError.invalid_params("invalid stdio env") unless key.is_a?(String) && !values.key?(key)

            values[key] = pair["value"]
          end
          entry = { "command" => command, "args" => args, "env" => values } #: MCP::definition
          MCP::Settings.validate(name, entry)
          definitions[name] = entry
        end
        definitions
      rescue MCP::Failure
        raise RequestError.invalid_params("invalid stdio server")
      end

      def self.session_id(params)
        id = object(params)["sessionId"]
        raise RequestError.invalid_params("sessionId is a string") unless id.is_a?(String)

        id
      end

      # The content of a prompt as the model is given it.
      def self.prompt(params)
        blocks = object(params)["prompt"]
        raise RequestError.invalid_params("prompt is a list of content blocks") unless blocks.is_a?(Array)

        blocks.map { |block| LLM::Text.new(prompt_text(block)) }
      end

      def self.prompt_text(block)
        raise RequestError.invalid_params("a content block is an object") unless block.is_a?(Hash)

        case block["type"]
        when "text"
          return block["text"] if block["text"].is_a?(String)
        when "resource_link"
          name, uri = block.values_at("name", "uri")
          return "[#{name}](#{uri})" if name.is_a?(String) && uri.is_a?(String)
        else
          raise RequestError.invalid_params("tlruby takes text and resource_link, not #{block["type"].inspect}")
        end
        raise RequestError.invalid_params("an incomplete #{block["type"]} block")
      end

      def self.chunk(update, text, message_id)
        { sessionUpdate: update, content: { type: "text", text: text }, messageId: message_id }
      end

      def self.notice(title, description)
        { sessionUpdate: "notice", severity: "warning", title: title, description: description }
      end

      # The whole to-do list as the editor's plan. A plan has no word for an
      # item that was given up, so those are left out.
      def self.plan(items)
        entries = items.reject { |item| item.status == "cancelled" }.map do |item|
          { content: item.text, priority: "medium", status: item.status }
        end
        { sessionUpdate: "plan", entries: entries }
      end

      # What the client is shown holds no known key. The call itself keeps its
      # arguments, and a title is cut only after its keys are taken out.
      def self.tool_call(id, name, arguments, cwd)
        mask = TLRuby::Session::Export.mask
        masked = mask.call(arguments)
        { sessionUpdate: "tool_call", toolCallId: id, name: name, title: title(name, masked),
          kind: kind(name), status: "pending", locations: mask.call(locations(name, arguments, cwd)),
          rawInput: masked }
      end

      # The content is a tool's output, or the difference it made to a file.
      def self.tool_update(id, status, content = nil)
        { sessionUpdate: "tool_call_update", toolCallId: id, status: status,
          content: TLRuby::Session::Export.mask.call(content) }.compact
      end

      def self.tool_content(result)
        result.content.map do |block|
          content = if block.is_a?(LLM::Text)
                      { type: "text", text: block.text }
                    else
                      { type: "image", data: block.data, mimeType: block.mime_type }
                    end
          { type: "content", content: content }
        end
      end

      def self.permission(session_id, tool_call_id, question, call, options = PERMISSION_OPTIONS)
        mask = TLRuby::Session::Export.mask
        arguments = mask.call(call.arguments)
        { sessionId: session_id,
          toolCall: { toolCallId: tool_call_id, title: shown(mask.call(question), call.name, arguments),
                      kind: kind(call.name), status: "pending", rawInput: arguments },
          options: options }
      end

      # The question and the whole call, for a client that shows only the title.
      # Each argument is written as JSON, so none can pass for another.
      def self.shown(question, name, arguments)
        given = arguments.map { |key, value| "#{key}: #{JSON.generate(value)}" }
        [question, "", name, *given].join("\n").gsub(UNSEEN) { |found| format("<U+%04X>", found.ord) }
      end

      # What the client chose of the +offered+ options; anything else denies.
      def self.chosen(answer, offered)
        result = answer["result"] if answer.is_a?(Hash) && !answer.key?("error")
        outcome = result["outcome"] if result.is_a?(Hash)
        return :deny unless outcome.is_a?(Hash) && outcome["outcome"] == "selected"

        id = outcome["optionId"]
        picked = ANSWERS[id] if offered.any? { |option| option[:optionId] == id }
        return :deny unless picked

        picked
      end

      # Why the answer to an approval request does not allow the call, or nil
      # when it does. +answer+ is the client's message, or :cancelled.
      def self.refusal(answer)
        return "no answer came to the approval request in time" if answer == :expired
        return "the turn was cancelled before the user answered" unless answer.is_a?(Hash)

        if answer.key?("error")
          error = answer["error"]
          return "the client could not answer the approval request (#{error.is_a?(Hash) ? error["message"] : error})"
        end

        outcome_refusal(answer["result"])
      end

      def self.outcome_refusal(result)
        outcome = result["outcome"] if result.is_a?(Hash)
        unclear = "the client sent an answer tlruby does not understand"
        return unclear unless outcome.is_a?(Hash)

        case outcome["outcome"]
        when "cancelled" then "the client cancelled the approval request"
        when "selected" then option_refusal(outcome["optionId"])
        else unclear
        end
      end

      def self.option_refusal(option)
        case option
        when "allow" then nil
        when "reject" then "the user rejected it"
        else "the client chose an unknown option #{option.inspect}"
        end
      end

      def self.object(params)
        raise RequestError.invalid_params("params is an object") unless params.is_a?(Hash)

        params
      end

      def self.kind(name) = KINDS.fetch(name, "other")

      def self.title(name, arguments)
        key = { "bash" => "command", "grep" => "pattern", "find" => "pattern" }.fetch(name, "path")
        subject = arguments[key] if arguments.is_a?(Hash)
        return name unless subject.is_a?(String)

        line = subject.lines.first.to_s.chomp
        line = "#{line[0, TITLE_LENGTH]}..." if line.length > TITLE_LENGTH
        name == "bash" ? "bash: #{line}" : "#{name} #{line}"
      end

      # The file a call works on, for an editor that follows along.
      def self.locations(name, arguments, cwd)
        path = arguments["path"] if arguments.is_a?(Hash)
        return [] unless KINDS.key?(name) && name != "bash" && path.is_a?(String) && !path.include?("\0")

        line = arguments["offset"] if name == "read" && arguments.is_a?(Hash)
        [{ path: Tools::Path.resolve(path, cwd), line: (line if line.is_a?(Integer) && line.positive?) }.compact]
      end

      private_class_method :prompt_text, :server_definitions, :outcome_refusal, :option_refusal, :object, :kind, :title,
                           :locations
    end
  end
end
