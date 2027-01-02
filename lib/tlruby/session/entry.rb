# frozen_string_literal: true

# The records of a session file and how they become the conversation again.
# Adapted from Pi's session manager and message kinds
# (packages/coding-agent/src/core/session-manager.ts and messages.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require "securerandom"
require_relative "../llm/message"
require_relative "../note"

module TLRuby
  module Session
    class Error < StandardError
    end

    module Entry
      VERSION = 3
      # Records of tlruby's own, kept in `custom` entries, which never reach the
      # model: the calls an assistant message made, each call as it starts, and
      # each result of several as it ends.
      TOOL_CALLS = "tlruby.tool_calls"
      TOOL_START = "tlruby.tool_start"
      TOOL_RESULT = "tlruby.tool_result"
      # Far more than a tool call needs, and short of what would exhaust the stack.
      MAX_NESTING = 512
      STARTED = "The run was interrupted while this tool call was running. It had started, so it may have " \
                "finished, partly finished or changed nothing. It was not run again. Check the current state " \
                "before you repeat it."
      NOT_STARTED = "The run was interrupted before this tool call started. It was not run."
      UNKNOWN = "This tool call has no result. It is not known whether it had started, and it was not run " \
                "again. Check the current state before you repeat it."
      BRANCH_SUMMARY = "The following is a summary of a branch that this conversation came back from:\n\n" \
                       "<summary>\n%s</summary>"
      COMPACTION_SUMMARY = "The conversation history before this point was compacted into the following " \
                           "summary:\n\n<summary>\n%s\n</summary>\n\n#{Note::AFTER_SUMMARY}".freeze

      def self.timestamp = Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")

      # Eight hex digits that no entry of the file has, as Pi makes them.
      def self.new_id(used)
        100.times do
          id = SecureRandom.hex(4)
          return id unless used.key?(id)
        end
        SecureRandom.uuid
      end

      def self.line(entry)
        "#{JSON.generate(entry, max_nesting: false)}\n"
      rescue JSON::GeneratorError
        "#{JSON.generate(writable(entry), max_nesting: false)}\n"
      end

      # Bytes that are not UTF-8 and numbers JSON cannot hold are changed as
      # JavaScript would change them, so that the record can still be written.
      def self.writable(value)
        case value
        when Hash then value.to_h { |key, member| [writable(key), writable(member)] }
        when Array then value.map { |member| writable(member) }
        when String then value.dup.force_encoding(Encoding::UTF_8).scrub
        when Float then value.finite? ? value : nil
        else value
        end
      end

      # The record on one line, or nil when the line is not one.
      def self.parse(line)
        record = JSON.parse(line, max_nesting: MAX_NESTING)
        record if record.is_a?(Hash) && record["type"].is_a?(String)
      rescue JSON::ParserError
        nil
      end

      # A message a plugin's hook added says itself what is kept of it.
      def self.message(said)
        return said.public_send(:record) if said.respond_to?(:record)

        # untyped: session entry record holds string-keyed metadata alongside message hash.
        entry = { "type" => "message", "message" => said.to_h } #: Hash[String, untyped]
        if said.is_a?(LLM::UserMessage)
          entry["origin"] = said.origin if said.origin
          entry["promptSource"] = said.prompt_source if said.prompt_source
          entry["queueOpId"] = said.queue_op_id if said.queue_op_id
          entry["queueSeq"] = said.queue_seq if said.queue_seq
        end
        entry
      end

      def self.model_change(provider, model) = { "type" => "model_change", "provider" => provider, "modelId" => model }

      def self.thinking_level(level) = { "type" => "thinking_level_change", "thinkingLevel" => level }

      def self.custom(kind, data) = { "type" => "custom", "customType" => kind, "data" => data }

      # The entries from the first to +leaf+, the last one written unless the
      # conversation went back, following parents.
      # An entry is taken once, so parents that go in a circle end the walk.
      def self.branch(entries, leaf = entries.last&.fetch("id"))
        left = entries.to_h { |entry| [entry["id"], entry] }
        path = [] #: Array[record]
        id = leaf
        while (entry = left.delete(id))
          path.unshift(entry)
          id = entry["parentId"]
        end
        path
      end

      # What the model is told of +branch+, and how many of its entries could not
      # be read.
      def self.context(branch)
        entries = context_entries(branch)
        edits = entries.select { |entry| entry["type"] == "context_edit" }
                       .to_h { |entry| [entry["targetId"], entry["replacement"]] }
        messages = [] #: Array[LLM::message]
        skipped = 0
        entries.each_with_index do |entry, index|
          # An older compaction inside the kept range has had its say already.
          next if entry["type"] == "compaction" && index.positive?

          shown = edits.key?(entry["id"]) ? edited(entry, edits[entry["id"]]) : entry
          next unless shown

          found = conversation(shown)
          found ? messages.concat(found) : skipped += 1
        end
        [messages, skipped]
      end

      # With a compaction on the branch: its summary, the entries it kept and
      # what came after it. Doom-loop assistant turns without tool calls are
      # excluded from the kept tail so they cannot poison the resumed context.
      def self.context_entries(branch)
        at = branch.rindex { |entry| entry["type"] == "compaction" }
        return branch unless at

        compaction = branch.fetch(at)
        first_kept = compaction["firstKeptEntryId"]
        kept = first_kept ? branch.take(at).drop_while { |entry| entry["id"] != first_kept } : [] #: Array[record]
        [compaction, *kept.reject { |entry| system?(entry) || entry["type"] == "compaction" || doom_loop?(entry) },
         *branch.drop(at + 1)]
      end

      # True when an assistant turn without tool calls was aborted for a
      # doom-loop or contains repeated hesitation/monologue text.
      def self.doom_loop?(entry)
        return false unless entry["type"] == "message"

        said = entry["message"]
        return false unless said.is_a?(Hash) && said["role"] == "assistant"

        parts = said["content"]
        return false if parts.is_a?(Array) && parts.any? { |p| p.is_a?(Hash) && p["type"] == "toolCall" }
        return true if said["stopReason"] == "aborted" && said["errorMessage"].to_s.include?("doom-loop")
        return false unless parts.is_a?(Array)

        require_relative "../agent/doom_loop"
        text = parts.filter_map { |p| p["text"] if p.is_a?(Hash) && p["type"] == "text" }.join("\n")
        return true if !text.empty? && Agent::DoomLoop.repeated?(text)

        thinking = parts.filter_map { |p| p["thinking"] if p.is_a?(Hash) && p["type"] == "thinking" }.join("\n")
        !thinking.empty? && Agent::DoomLoop.repeated?(thinking)
      end

      def self.system?(entry)
        said = entry["message"]
        entry["type"] == "message" && said.is_a?(Hash) && said["role"] == "system"
      end

      # +entry+ as a context edit left it, or nil when the edit removed it.
      def self.edited(entry, replacement)
        return if replacement.nil?

        content = replacement["content"] if replacement.is_a?(Hash)
        return entry unless content
        return entry.merge("content" => content) if entry["type"] == "custom_message"

        said = entry["message"]
        return entry unless said.is_a?(Hash) && %w[user assistant toolResult custom].include?(said["role"])

        if content.is_a?(String) && %w[assistant toolResult].include?(said["role"])
          content = [{ "type" => "text", "text" => content }]
        end
        entry.merge("message" => said.merge("content" => content))
      end

      def self.conversation(entry)
        case entry["type"]
        when "message" then from_message(entry["message"])
        when "custom_message" then user(entry["content"])
        when "branch_summary" then entry["summary"].to_s.empty? ? [] : summary(BRANCH_SUMMARY, entry["summary"])
        when "compaction" then summary(COMPACTION_SUMMARY, entry["summary"])
        else []
        end
      end

      def self.from_message(said)
        return unless said.is_a?(Hash)

        case said["role"]
        when "user", "custom" then user(said["content"])
        when "assistant" then assistant(said)
        when "toolResult" then tool_result(said)
        when "bashExecution" then bash(said)
        when "branchSummary" then summary(BRANCH_SUMMARY, said["summary"])
        when "compactionSummary" then summary(COMPACTION_SUMMARY, said["summary"])
        # Pi's record of its own system prompt. tlruby sends its own.
        when "system" then []
        end
      end

      def self.user(content)
        content = content.is_a?(String) ? content : inputs(content || [])
        content && [LLM::UserMessage.new(content: content)]
      end

      def self.summary(frame, text)
        [LLM::UserMessage.new(content: [LLM::Text.new(format(frame, text))])] if text.is_a?(String)
      end

      def self.assistant(said)
        blocks = said["content"] || []
        return unless blocks.is_a?(Array)

        stop = said["stopReason"]
        message = LLM::AssistantMessage.new(
          model: said["model"].to_s, content: blocks.filter_map { |block| output(block) },
          stop_reason: stop.is_a?(String) ? stop : "stop", provider: said["provider"].to_s, api: said["api"].to_s
        )
        count_usage(message.usage, said["usage"])
        [message]
      end

      def self.tool_result(said)
        id = said["toolCallId"]
        content = inputs(said["content"] || [])
        return unless id.is_a?(String) && content

        timestamp, details = said.values_at("timestamp", "details")
        [LLM::ToolResultMessage.new(tool_call_id: id, tool_name: said["toolName"].to_s, content: content,
                                    is_error: said["isError"] == true,
                                    timestamp: timestamp.is_a?(Integer) ? timestamp : LLM.now_ms,
                                    details: details.is_a?(Hash) ? details.transform_keys(&:to_sym) : {})]
      end

      # A command the user ran in Pi with `!`, told as Pi tells it.
      def self.bash(said)
        return [] if said["excludeFromContext"] == true

        command, output, code = said.values_at("command", "output", "exitCode")
        return unless command.is_a?(String) && output.is_a?(String)

        text = "Ran `#{command}`\n#{output.empty? ? "(no output)" : "```\n#{output}\n```"}"
        if said["cancelled"] == true then text += "\n\n(command cancelled)"
        elsif code.is_a?(Integer) && code != 0 then text += "\n\nCommand exited with code #{code}"
        end
        if said["truncated"] == true
          full, failure = said.values_at("fullOutputPath", "fullOutputError")
          note = if full then ". Full output: #{full}"
                 elsif failure then ". Could not save the full output: #{failure}"
                 end
          text += "\n\n[Output truncated#{note}]"
        end
        [LLM::UserMessage.new(content: [LLM::Text.new(text)])]
      end

      def self.inputs(content)
        content.filter_map { |block| input(block) } if content.is_a?(Array)
      end

      def self.input(block)
        return unless block.is_a?(Hash)

        type, text, data, mime = block.values_at("type", "text", "data", "mimeType")
        if type == "text" && text.is_a?(String) then LLM::Text.new(text)
        elsif type == "image" && data.is_a?(String) && mime.is_a?(String)
          LLM::Image.new(data: data, mime_type: mime)
        end
      end

      def self.output(block)
        return unless block.is_a?(Hash)

        case block["type"]
        when "text"
          signature = block["textSignature"]
          LLM::Text.new(block["text"].to_s, signature: (signature if signature.is_a?(String)))
        when "thinking"
          signature = block["thinkingSignature"]
          LLM::Thinking.new(block["thinking"].to_s, signature: (signature if signature.is_a?(String)),
                                                    redacted: block["redacted"] == true)
        when "toolCall"
          id, name, arguments = block.values_at("id", "name", "arguments")
          return unless id.is_a?(String) && name.is_a?(String)

          LLM::ToolCall.new(id: id, name: name, arguments: arguments.is_a?(Hash) ? arguments : {})
        end
      end

      def self.count_usage(usage, counts)
        return unless counts.is_a?(Hash)

        input, output, read, write, long, reasoning =
          counts.values_at("input", "output", "cacheRead", "cacheWrite", "cacheWrite1h", "reasoning")
                .map { |count| count if count.is_a?(Integer) }
        usage.input = input || 0
        usage.output = output || 0
        usage.cache_read = read || 0
        usage.cache_write = write || 0
        usage.cache_write_1h = long
        usage.cost = Usage.cost_said(counts["cost"])
        usage.billed = Usage.billed_said(counts)
        usage.reasoning = reasoning
      end

      # +messages+ with an answer for every call that has none, so that the model
      # is told what became of it. A failed turn is not sent, so its calls get none.
      def self.answered(messages, branch)
        waiting = {} #: Hash[String, LLM::ToolCall]
        told = [] #: Array[LLM::message]
        answer = lambda do
          waiting.each_value { |call| told << interrupted(call, branch) }
          waiting.clear
        end
        messages.each do |message|
          message.is_a?(LLM::ToolResultMessage) ? waiting.delete(message.tool_call_id) : answer.call
          told << message
          waiting.merge!(calls_of(message.content)) if sent?(message)
        end
        answer.call
        told
      end

      # The calls of the last turn that have no result, when nothing but results
      # came after it: what the run that wrote them was interrupted in.
      def self.unfinished(messages)
        at = messages.rindex { |message| message.is_a?(LLM::AssistantMessage) }
        return [] unless at

        turn = messages.fetch(at)
        results = messages.drop(at + 1).grep(LLM::ToolResultMessage) #: Array[LLM::ToolResultMessage]
        return [] unless sent?(turn) && results.size == messages.size - at - 1

        calls_of(turn.content).except(*results.map { |result| result.tool_call_id }).values
      end

      def self.sent?(message)
        message.is_a?(LLM::AssistantMessage) && !%w[error aborted].include?(message.stop_reason)
      end

      def self.calls_of(content)
        content.is_a?(Array) ? content.grep(LLM::ToolCall).to_h { |call| [call.id, call] } : {}
      end

      # The answer for a call that was cut off, saying as much as the file knows.
      def self.interrupted(call, branch)
        text = if marked(branch, TOOL_START, "toolCallId").include?(call.id) then STARTED
               elsif marked(branch, TOOL_CALLS, "toolCallIds").flatten.include?(call.id) then NOT_STARTED
               else UNKNOWN
               end
        LLM::ToolResultMessage.new(tool_call_id: call.id, tool_name: call.name, content: [LLM::Text.new(text)],
                                   is_error: true)
      end

      def self.marked(branch, kind, key)
        branch.filter_map do |entry|
          data = entry["data"]
          data[key] if entry["type"] == "custom" && entry["customType"] == kind && data.is_a?(Hash)
        end
      end

      private_class_method :writable, :system?, :edited, :conversation, :from_message, :user,
                           :summary, :assistant, :tool_result, :bash, :inputs, :input, :output, :count_usage,
                           :sent?, :calls_of, :marked
    end
  end
end
