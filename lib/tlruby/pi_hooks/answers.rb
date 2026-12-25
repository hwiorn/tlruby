# frozen_string_literal: true

require_relative "values"

module TLRuby
  class PiHooks
    # What one hook's answer does to the event and to what is decided.
    #
    # Only a Hash is an answer, as every Ruby block returns something. A Hash
    # that cannot be read raises Unusable, which the hook is held to like any
    # other error of its own: it is passed over, or blocks when it guards.
    module Answers
      class Unusable < StandardError; end

      KEYS = {
        "session_before_switch" => %i[cancel], "session_before_fork" => %i[cancel],
        "session_before_tree" => %i[cancel], "session_before_compact" => %i[cancel],
        "tool_call" => %i[block reason terminate input], "tool_result" => %i[content details is_error],
        "input" => %i[action text images], "context" => %i[messages],
        "before_agent_start" => %i[message system_prompt], "message_end" => %i[message],
        "before_provider_headers" => %i[headers], "user_bash" => %i[result]
      }.freeze

      # Returns [state, whether the hooks after this one are left out].
      def self.apply(spec, state, answer)
        event = state.fetch(:event)
        return [state, false] if spec.role == :observe || !answer.is_a?(Hash) || answer.equal?(event)
        return payload(state, answer) if spec.name == "before_provider_request"

        keys = KEYS.fetch(spec.name)
        unknown = answer.keys - keys
        unusable("#{unknown.join(", ")}, which #{spec.name} does not take") unless unknown.empty?

        case spec.name
        when "tool_call" then tool_call(state, answer)
        when "tool_result" then tool_result(state, answer)
        when "input" then input(state, answer)
        when "context" then context(state, answer)
        when "before_agent_start" then before_agent_start(state, answer)
        when "message_end" then message_end(state, answer)
        when "before_provider_headers" then headers(state, answer)
        when "user_bash" then user_bash(state, answer)
        else answer[:cancel] ? decided(state, { cancel: true }, ended: true) : [state, false]
        end
      end

      def self.headers(state, answer)
        headers = answer[:headers]
        unless headers.is_a?(Hash) && headers.to_a.flatten.all?(String)
          unusable("headers that are not names and values")
        end

        decided(state, { changed: true }, fields: { headers: headers })
      end

      # An answer without a result leaves the line to be run.
      def self.user_bash(state, answer)
        result = answer[:result]
        return [state, false] unless result
        unless result.is_a?(Hash) && result[:output].is_a?(String) && [NilClass, Integer].include?(result[:exit_code].class)
          unusable("a result without output, or with an exit_code that is no number")
        end

        decided(state, { result: result }, ended: true)
      end

      def self.unusable(what)
        raise Unusable, "answered with #{what}"
      end

      # +state+ with +fields+ of the event replaced and +out+ added.
      def self.decided(state, out, fields: {}, ended: false)
        [{ event: state.fetch(:event).merge(fields), out: state.fetch(:out).merge(out) }, ended]
      end

      def self.payload(state, answer)
        unusable("a body without :model") unless answer.key?(:model)

        decided(state, { changed: true }, fields: { payload: answer })
      end

      def self.tool_call(state, answer)
        if answer[:block]
          return decided(state, { block: true, reason: answer[:reason].to_s }, ended: true)
        end
        return [state, false] unless answer.key?(:input)

        input = answer[:input]
        unusable("an input that is not a Hash") unless input.is_a?(Hash)
        decided(state, { input: true }, fields: { input: input })
      end

      def self.tool_result(state, answer)
        unusable("content that is not a list of blocks") if answer.key?(:content) && !blocks?(answer[:content])
        unusable("details that are not a Hash") if answer.key?(:details) && !answer[:details].is_a?(Hash)
        unusable("an is_error that is not true or false") unless [nil, true, false].include?(answer[:is_error])

        decided(state, { changed: true }, fields: answer.compact)
      end

      def self.input(state, answer)
        case answer[:action]
        when "continue" then [state, false]
        when "handled" then decided(state, { handled: true }, ended: true)
        when "transform"
          images = answer[:images]
          unusable("a transform without text") unless answer[:text].is_a?(String)
          unusable("images that are not images") if images && !blocks?(images, %w[image])
          decided(state, { changed: true }, fields: { text: answer[:text], images: images }.compact)
        else unusable("an action that is not continue, transform or handled")
        end
      end

      def self.context(state, answer)
        messages = answer[:messages]
        unless messages.is_a?(Array) && messages.all? { |said| Values.message(said) }
          unusable("messages that cannot be read")
        end

        decided(state, { changed: true }, fields: { messages: messages })
      end

      def self.before_agent_start(state, answer)
        out = {} #: Hash[Symbol, untyped] # what a hook gave, checked here
        fields = {} #: Hash[Symbol, untyped] # the event's own fields
        added = answer[:message]
        if added
          unusable("a message without custom_type and content") unless custom?(added)
          out[:messages] = [*state.fetch(:out)[:messages], added]
        end
        prompt = answer[:system_prompt]
        if prompt
          unusable("a system_prompt that is not a String") unless prompt.is_a?(String)
          out[:system_prompt] = fields[:system_prompt] = prompt
        end
        decided(state, out, fields: fields)
      end

      def self.message_end(state, answer)
        said = answer[:message]
        was = state.fetch(:event).fetch(:message)
        unusable("a message of another role") unless said.is_a?(Hash) && said[:role] == was[:role]

        free = was[:role] == "toolResult" ? %i[content details is_error] : %i[content]
        rest = ->(message) { message.reject { |key, _| free.include?(key) } }
        unless rest.call(said) == rest.call(was)
          unusable("a change of more than #{free.join(", ")}")
        end
        unusable("content that cannot be read") unless said == was || Values.message(said)

        decided(state, { changed: true }, fields: { message: said })
      end

      def self.custom?(said)
        said.is_a?(Hash) && said[:custom_type].is_a?(String) &&
          (said[:content].is_a?(String) || blocks?(said[:content]))
      end

      def self.blocks?(list, types = %w[text image])
        list.is_a?(Array) && list.all? do |block|
          next false unless block.is_a?(Hash) && types.include?(block[:type])

          fields = block[:type] == "text" ? %i[text] : %i[data mime_type]
          fields.all? { |field| block[field].is_a?(String) }
        end
      end

      private_class_method :unusable, :decided, :payload, :tool_call, :tool_result, :input, :context,
                           :before_agent_start, :message_end, :headers, :user_bash, :custom?, :blocks?
    end
  end
end
