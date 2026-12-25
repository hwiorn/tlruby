# frozen_string_literal: true

require_relative "../llm/message"
require_relative "../session/entry"

module TLRuby
  class PiHooks
    # tlruby's objects as Pi's values and back.
    #
    # A value is Pi's JSON with each field name in snake_case and a Symbol:
    # toolCallId is :tool_call_id, isError is :is_error. What a field holds is
    # left as it is, so a block's type stays "toolCall", and so are the keys of
    # what a tool, a provider or a server names: arguments, input, args,
    # details, payload and headers.
    module Values
      FREE = %i[arguments input args details payload headers].freeze
      ROLES = %w[user assistant toolResult custom].freeze

      # A message a before_agent_start hook added: the model reads it as the
      # user's, the session keeps it as Pi's custom message.
      class CustomMessage < LLM::UserMessage
        # @dynamic custom_type, display, details
        attr_reader :custom_type, :display, :details

        def initialize(custom_type:, content:, display: true, details: nil, timestamp: LLM.now_ms)
          super(content: content, timestamp: timestamp)
          @custom_type = custom_type
          @display = display
          @details = details
        end

        def to_h = super.merge(role: "custom", customType: @custom_type, display: @display, details: @details).compact

        # The session entry, in Pi's shape.
        def record
          said = to_h
          { "type" => "custom_message", "customType" => @custom_type, "content" => Values.camel(said[:content]),
            "display" => @display, "details" => @details }.compact
        end
      end

      def self.wire(value)
        case value
        when Hash
          value.to_h do |key, held|
            name = key.to_s.gsub(/(?<=[a-z0-9])[A-Z]/) { |letter| "_#{letter}" }.downcase.to_sym
            [name, FREE.include?(name) ? plain(held) : wire(held)]
          end
        when Array then value.map { |held| wire(held) }
        else plain(value)
        end
      end

      # +value+ as data alone, its keys as they are.
      def self.plain(value)
        case value
        when Hash then value.to_h { |key, held| [key, plain(held)] }
        when Array then value.map { |held| plain(held) }
        when String, Numeric, Symbol, true, false, nil then value
        else value.respond_to?(:to_h) ? plain(value.to_h) : value.to_s
        end
      end

      # A wire value with Pi's own field names again, as the session records it.
      def self.camel(value)
        case value
        when Hash
          value.to_h do |key, held|
            name = key.to_s.gsub(/_([a-z0-9])/) { Regexp.last_match(1).to_s.upcase }
            [name, FREE.include?(key.to_sym) ? held : camel(held)]
          end
        when Array then value.map { |held| camel(held) }
        else value
        end
      end

      # The message a wire value says, or nil when it says none.
      def self.message(said)
        return unless said.is_a?(Hash) && ROLES.include?(said[:role]) && said[:content]

        found, skipped = Session::Entry.context([{ "type" => "message", "message" => camel(said) }])
        found.first if skipped.zero? && found.size == 1
      end

      # The messages +answered+ says. One that a hook left as it was is the
      # object it was made from, so that what is sent does not change.
      def self.messages(originals, answered)
        known = originals.to_h { |message| [wire(message.to_h), message] }
        answered.map { |said| known[said] || message(said) || raise(ArgumentError, "a message cannot be read") }
      end

      # The blocks of a tool's result or of a prompt.
      def self.blocks(list)
        list.map do |block|
          if block[:type] == "image"
            LLM::Image.new(data: block[:data], mime_type: block[:mime_type])
          else
            LLM::Text.new(block[:text], signature: block[:text_signature])
          end
        end
      end

      # +blocks+, or the content of a message, with the keys the program knows
      # taken out of its text: what a hook wrote is shown and kept like the
      # output of a command.
      def self.masked(blocks)
        return Hooks.masked(blocks) if blocks.is_a?(String)

        blocks.map do |block|
          block.is_a?(LLM::Text) ? LLM::Text.new(Hooks.masked(block.text), signature: block.signature) : block
        end
      end

      def self.result(result)
        { content: result.content.map { |block| wire(block.to_h) }, details: plain(result.details),
          is_error: result.is_error }
      end

      def self.model(model)
        { id: model.id, name: model.name, api: model.api, provider: model.provider, base_url: model.base_url,
          reasoning: model.reasoning?, input: model.input, context_window: model.context_window,
          max_tokens: model.max_tokens }
      end
    end
  end
end
