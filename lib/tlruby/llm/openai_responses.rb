# frozen_string_literal: true

# Adapted from Pi's Responses client (packages/ai/src/api/openai-responses.ts
# and openai-responses-shared.ts at 9d2e941), MIT License, Copyright (c) 2026
# Earendil Inc. See NOTICE.

require "securerandom"
require_relative "openai_completions"

module TLRuby
  module LLM
    # A client of the Responses protocol, OpenAI's own.
    class OpenAIResponses < OpenAIClient
      API = "openai-responses"
      ENCRYPTED = ["reasoning.encrypted_content"].freeze
      PHASES = %w[commentary final_answer].freeze

      def api = API

      private

      def path = "responses"

      def status_error(status, body)
        text = "OpenAI API error (#{status}): #{body}"
        return text unless %w[404 405].include?(status) && @base_url != DEFAULT_BASE_URL

        "#{text}\nThe server at OPENAI_BASE_URL may only speak Chat Completions. " \
          "If it does, set OPENAI_API=#{OpenAICompletions::API}."
      end

      def read(response, message, &emit)
        reply = Reply.new(message, openrouter: @openrouter, &emit)
        each_event(response) { |event| reply.event(event) }
        reply.finish
      end

      def payload(request)
        system = request.system_prompt.to_s
        reasons = reasons?(request)
        role = reasons ? "developer" : "system"
        input = system.empty? ? [] : [{ role: role, content: clean(system) }] #: Array[json]
        input.concat(items(history(request) { |id, turn| item_id(id, turn) }, request.model))
        limit = [limit_of(request), 16].max
        effort = reasoning(request)
        cache_key = request.prompt_cache_key&.strip
        cache_key = nil if cache_key&.empty?
        {
          model: request.model, input: input, stream: true, store: false, max_output_tokens: limit,
          prompt_cache_key: cache_key,
          tools: request.tools.empty? ? nil : tools(request.tools),
          # Nothing is stored there, so reasoning has to come back encrypted.
          include: reasons || (effort && effort[:effort] != "none") ? ENCRYPTED : nil, reasoning: effort
        }.compact
      end

      def reasoning(request)
        effort = effort_of(request) or return
        effort == "none" ? { effort: effort } : { effort: effort, summary: "auto" }
      end

      # A call id is "call|item". The item id of another API is not one OpenAI
      # made, so a short one stands for it.
      def item_id(id, turn)
        call, item = id.split("|", 2)
        return id_part(id) unless item

        foreign = turn.provider != provider || turn.api != API
        item = foreign ? "fc_#{short_hash(item)}" : id_part(item)
        item = id_part("fc_#{item}") unless item.start_with?("fc_")
        "#{id_part(call.to_s)}|#{item}"
      end

      def id_part(part) = part.gsub(/[^a-zA-Z0-9_-]/, "_")[0, 64].to_s.sub(/_+\z/, "")

      def items(history, model)
        number = 0
        seen_ids = {} #: Hash[String, true]
        seen_call_ids = {} #: Hash[String, true]
        pending_remaps = Hash.new { |h, k| h[k] = [] } #: Hash[String, Array[String]]
        history.flat_map do |message|
          made = case message
                 when UserMessage then [user(message)].compact
                 when AssistantMessage then assistant(message, model, number, seen_ids, seen_call_ids, pending_remaps)
                 else [result(message, pending_remaps)]
                 end
          number += 1 unless made.empty?
          made
        end
      end

      def user(turn)
        content = turn.content
        content = [Text.new(content)] if content.is_a?(String)
        parts = content.map { |block| part(block) }
        { role: "user", content: parts } unless parts.empty?
      end

      def part(block)
        case block
        when Text then { type: "input_text", text: clean(block.text) }
        else { type: "input_image", detail: "auto", image_url: data_url(block) }
        end
      end

      def assistant(turn, model, number, seen_ids, seen_call_ids, pending_remaps)
        # An item id belongs to the model that made it.
        other = turn.provider == provider && turn.api == API && turn.model != model
        texts = 0
        calls = 0
        non_calls = [] #: Array[json]
        tool_calls = [] #: Array[json]
        turn.content.each do |block|
          case block
          when Text
            fallback = texts.zero? ? "msg_pi_#{number}" : "msg_pi_#{number}_#{texts}"
            texts += 1
            item = said(block, fallback, seen_ids)
            non_calls << item if item
          when Thinking
            item = reasoning_item(block)
            non_calls << item if item
          when ToolCall
            calls += 1
            tool_calls << function_call(block, other, number, calls, seen_ids, seen_call_ids, pending_remaps)
          end
        end
        # Always keep function_call items at the end of an assistant turn so
        # they stay strictly adjacent to the following function_call_output items.
        non_calls + tool_calls
      end

      # The reasoning item as it came.
      def reasoning_item(block)
        signature = block.signature.to_s
        JSON.parse(signature) unless signature.empty?
      end

      ACP_BANNER_LINE = /\A(?:📦|📊|🫧|📐|⏸)\s*\[ACP\][^\n]*\z/
      EMPTY_PLACEHOLDER = /\A(?:\(empty\)|\[empty\]|<empty>|\(no output\)|\(no content\)|\(none\))\z/i

      def said(block, fallback, seen_ids = nil)
        id, phase = signed(block.signature.to_s, fallback)
        return nil if id == "msg_omnia_acp"

        cleaned = strip_acp_banners(clean(block.text))
        return nil if cleaned.strip.empty? || cleaned.strip.match?(EMPTY_PLACEHOLDER)

        id = "msg_#{short_hash(id)}" if id.length > 64
        if seen_ids
          id = fallback if seen_ids[id]
          id = "msg_#{short_hash("#{id}_#{seen_ids.size}")}" if seen_ids[id]
          seen_ids[id] = true
        end
        none = [] #: Array[json]
        { type: "message", role: "assistant", status: "completed", id: id, phase: phase,
          content: [{ type: "output_text", text: cleaned, annotations: none }] }.compact
      end

      def strip_acp_banners(text)
        return text unless text.include?("[ACP]")

        text.each_line.reject { |line| line.strip.match?(ACP_BANNER_LINE) }.join.sub(/\A\n+/, "")
      end

      # The id and phase in a textSignature: Pi's JSON, or a bare id.
      def signed(signature, fallback)
        return [fallback, nil] if signature.empty?

        stored = JSON.parse(signature) if signature.start_with?("{")
        return [signature, nil] unless stored && stored["v"] == 1 && stored["id"].is_a?(String)

        [stored["id"], (stored["phase"] if PHASES.include?(stored["phase"]))]
      rescue JSON::ParserError
        # A bare id that begins like JSON, which Pi takes as it is.
        [signature, nil]
      end

      def extract_call_id(id)
        call_id, item = id.to_s.split("|", 2)
        return call_id unless call_id.nil? || call_id.empty?
        return item unless item.nil? || item.empty?

        "call_missing"
      end

      def function_call(call, other, number = 0, seq = 0, seen_ids = nil, seen_call_ids = nil, pending_remaps = nil)
        base_call_id = extract_call_id(call.id)
        call_id = base_call_id
        if seen_call_ids
          if seen_call_ids[call_id]
            call_id = "#{base_call_id}_t#{number}_#{seq}"
            call_id = "call_#{short_hash(call_id)}" if call_id.length > 64
          end
          seen_call_ids[call_id] = true
          if pending_remaps
            bucket = pending_remaps[call.id] ||= [] #: Array[String]
            bucket << call_id
          end
        end
        _, item = call.id.split("|", 2)
        item = nil if other || !item&.start_with?("fc_")
        if item && seen_ids
          item = nil if seen_ids[item]
          seen_ids[item] = true if item
        end
        { type: "function_call", id: item, call_id: call_id, name: call.name, status: "completed",
          arguments: JSON.generate(call.arguments) }.compact
      end

      def result(result, pending_remaps = nil)
        text = clean(result.content.filter_map { |block| block.text if block.is_a?(Text) }.join("\n"))
        images = result.content.filter_map { |block| block if block.is_a?(Image) }
        said = text.strip.empty? ? nil : { type: "input_text", text: text }
        output = if !images.empty? then [said, *images.map { |image| part(image) }].compact
                 elsif said then text
                 else "(no tool output)"
                 end
        remapped_list = pending_remaps && pending_remaps[result.tool_call_id]
        remapped = remapped_list && !remapped_list.empty? ? remapped_list.shift : nil
        { type: "function_call_output", call_id: remapped || extract_call_id(result.tool_call_id), output: output }
      end

      def tools(tools)
        tools.sort_by(&:name).map do |tool|
          { type: "function", name: tool.name, description: tool.description, parameters: tool.parameters,
            strict: false }
        end
      end

      # Turns the events into the message and Pi's events. Items are told apart
      # by their place in the output.
      class Reply
        BLOCKS = { "reasoning" => Thinking, "message" => Text, "function_call" => ToolCall }.freeze
        DELTAS = { Thinking => "thinking_delta", Text => "text_delta", ToolCall => "toolcall_delta" }.freeze

        def initialize(message, openrouter: false, &emit)
          @openrouter = openrouter
          @message = message
          @emit = emit
          @items = {}
          @calls = []
          @active_text = nil
          @parsed_tool = nil
          @parsed_thinking = nil
          @item_tools_before = 0
          @text_parser = TextToolParser.new(
            on_text: ->(piece) { emit_parsed_text(piece) },
            on_thinking: ->(piece) { emit_parsed_thinking(piece) },
            on_tool_start: ->(id, name) { start_parsed_tool(id, name) },
            on_tool_delta: ->(json) { delta_parsed_tool(json) },
            on_tool_end: -> { end_parsed_tool }
          )
          @ended = false
        end

        def event(event)
          index = event["output_index"]
          case event["type"]
          when "response.created" then @message.response_id = event.dig("response", "id")
          when "response.output_item.added" then add(index, event["item"])
          when "response.reasoning_summary_text.delta", "response.reasoning_text.delta"
            append(index, Thinking, event["delta"])
          when "response.reasoning_summary_part.done" then append(index, Thinking, "\n\n")
          when "response.output_text.delta", "response.refusal.delta"
            item = @items[index]
            item = open(index, Text.new(""), "text_start") unless item.is_a?(Text)
            @active_text = item if item.is_a?(Text)
            @text_parser.push(event["delta"].to_s)
          when "response.function_call_arguments.delta" then append(index, ToolCall, event["delta"])
          when "response.function_call_arguments.done" then arguments(index, event["arguments"])
          when "response.output_item.done" then done(index, event["item"])
          when "response.completed", "response.incomplete" then ended(event["response"])
          when "response.failed" then failed(event["response"])
          when "error" then raise "Error Code #{event["code"]}: #{event["message"]}"
          end
        end

        def finish
          raise "OpenAI Responses stream ended before a terminal response event" unless @ended

          call = @calls.first
          if @message.stop_reason == "toolUse" && call
            raise "OpenAI Responses stream completed with an unfinished tool call: #{call.name} (#{call.id})"
          end
          raise @message.error_message.to_s if @message.stop_reason == "error"
        end

        private

        def add(index, item)
          case item["type"]
          when "reasoning" then open(index, Thinking.new(""), "thinking_start")
          when "message"
            @item_tools_before = @text_parser.tool_calls_count
            open(index, Text.new(""), "text_start")
          when "function_call"
            raw_call = item["call_id"].to_s
            raw_item = item["id"].to_s
            raw_call = "call_#{SecureRandom.hex(8)}" if raw_call.empty?
            combined = raw_item.empty? ? raw_call : "#{raw_call}|#{raw_item}"
            call = ToolCall.new(id: combined, name: item["name"].to_s)
            arguments = item["arguments"].to_s
            call.append(arguments) unless arguments.empty?
            @calls << call
            open(index, call, "toolcall_start")
          end
        end

        def open(index, block, type)
          @items[index] = block
          @message.content << block
          emit(type, block)
          block
        end

        def append(index, kind, piece)
          block = @items[index]
          return unless block && block.instance_of?(kind)

          block.append(piece)
          emit(DELTAS.fetch(kind), block, delta: piece)
        end

        # The whole arguments, which may go on past what the pieces gave.
        def arguments(index, whole)
          block = @items[index]
          return unless block.is_a?(ToolCall)

          had = block.json
          block.json = whole
          rest = whole.delete_prefix(had)
          emit("toolcall_delta", block, delta: rest) if whole.start_with?(had) && !rest.empty?
        end

        def done(index, item)
          kind = BLOCKS[item["type"]]
          return unless kind

          # An item may be finished without having been added.
          block = @items[index]
          block = add(index, item) unless block.instance_of?(kind)
          @items.delete(index)
          case block
          when Thinking then thought(block, item)
          when Text then written(block, item)
          when ToolCall then called(block, item)
          end
        end

        def thought(block, item)
          text = joined(item["summary"])
          text = joined(item["content"]) if text.empty?
          block.thinking = text unless text.empty?
          block.signature = JSON.generate(item)
          emit("thinking_end", block, content: block.thinking)
        end

        def joined(parts) = (parts || []).map { |part| part["text"] }.join("\n\n")

        def written(block, item)
          @text_parser.finish
          end_parsed_thinking
          @active_text = nil
          if block.text.empty? && (@text_parser.tool_calls_count - @item_tools_before).zero?
            raw = item["content"].map { |part| part[part["type"] == "output_text" ? "text" : "refusal"] }.join
            @active_text = block
            @text_parser.push(raw)
            @text_parser.finish
            end_parsed_thinking
            @active_text = nil
          end
          block.signature = JSON.generate({ v: 1, id: item["id"], phase: item["phase"] }.compact)
          emit("text_end", block, content: block.text)
        end

        def emit_parsed_text(piece)
          end_parsed_thinking
          block = @active_text or return
          block.append(piece)
          emit("text_delta", block, delta: piece)
        end

        def emit_parsed_thinking(piece)
          block = @parsed_thinking
          unless block
            block = Thinking.new("")
            @message.content << block
            @parsed_thinking = block
            emit("thinking_start", block)
          end
          block.append(piece)
          emit("thinking_delta", block, delta: piece)
        end

        def end_parsed_thinking
          block = @parsed_thinking or return
          @parsed_thinking = nil
          emit("thinking_end", block, content: block.thinking)
        end

        def start_parsed_tool(id, name)
          end_parsed_thinking
          call = ToolCall.new(id: id.to_s, name: name)
          @message.content << call
          @parsed_tool = call
          emit("toolcall_start", call)
        end

        def delta_parsed_tool(json)
          call = @parsed_tool or return
          call.append(json)
          emit("toolcall_delta", call, delta: json)
        end

        def end_parsed_tool
          call = @parsed_tool or return
          @parsed_tool = nil
          call.finish
          emit("toolcall_end", call, tool_call: call)
        end

        def called(block, item)
          arguments = item["arguments"].to_s
          block.json = arguments unless arguments.empty?
          block.finish
          @calls.delete(block)
          emit("toolcall_end", block, tool_call: block)
        end

        def ended(response)
          @text_parser.finish
          end_parsed_thinking
          @ended = true
          @message.response_id = response["id"] if response["id"]
          response["output"]&.each { |item| encrypted(item) }
          usage(response["usage"]) if response["usage"]
          status = response["status"]
          reason = response.dig("incomplete_details", "reason")
          @message.raw_stop_reason = reason ? "#{status}.#{reason}" : status
          stop(status, reason)
        end

        def stop(status, reason)
          case status
          when "incomplete"
            return @message.stop_reason = "length" if reason == "max_output_tokens"

            why = reason ? ": #{reason}" : " without a provider reason"
            @message.error_message = "Response incomplete#{why}"
            @message.stop_reason = "error"
          when "failed", "cancelled" then @message.stop_reason = "error"
          else
            @message.stop_reason = @message.content.any?(ToolCall) ? "toolUse" : "stop"
          end
        end

        # Some servers put the encrypted reasoning only in the final response.
        def encrypted(item)
          secret = item["encrypted_content"]
          return unless item["type"] == "reasoning" && secret

          @message.content.each do |block|
            next unless block.is_a?(Thinking)

            signature = block.signature
            next unless signature

            stored = JSON.parse(signature)
            next unless stored["id"] == item["id"] && !stored["encrypted_content"]

            block.signature = JSON.generate(stored.merge("encrypted_content" => secret))
          end
        end

        # The cached tokens are part of the input's count.
        def usage(sent)
          counts = Usage.counted(sent)
          details = counts["input_tokens_details"] || counts["prompt_tokens_details"] || {}
          read = details["cached_tokens"] || counts["prompt_cache_hit_tokens"] ||
                 counts["cached_tokens"] || counts["cache_read_input_tokens"] || 0
          write = details["cache_write_tokens"] || counts["cache_creation_input_tokens"] || 0
          usage = @message.usage
          usage.billed = (OpenRouter.charged(sent) if @openrouter) || Usage.billed_from(sent) || usage.billed
          input_total = counts["input_tokens"] || counts["prompt_tokens"] || 0
          usage.input = [0, input_total - read - write].max
          usage.output = counts["output_tokens"] || counts["completion_tokens"] || 0
          usage.cache_read = read
          usage.cache_write = write
          usage.reasoning = counts.dig("output_tokens_details", "reasoning_tokens") || 0
        end

        def failed(response)
          @message.raw_stop_reason = response["status"]
          error = response["error"]
          raise "#{error["code"] || "unknown"}: #{error["message"] || "no message"}" if error

          reason = response.dig("incomplete_details", "reason")
          raise reason ? "incomplete: #{reason}" : "Unknown error (no error details in response)"
        end

        def emit(type, block, delta: nil, content: nil, tool_call: nil)
          @emit.call(Event.new(type: type, message: @message, content_index: @message.content.index(block),
                               delta: delta, content: content, tool_call: tool_call))
        end
      end
    end
  end
end
