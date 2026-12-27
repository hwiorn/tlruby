# frozen_string_literal: true

require_relative "pipeline"

module TLRuby
  module Tools
    # A question the model puts to the user. An answer is only text for the
    # model: it never permits a tool call.
    class Ask
      DESCRIPTION = <<~TEXT.gsub("\n", " ").strip
        Ask the user a question with a few options and wait for the answer. The
        user may type another answer or close the question without answering. An
        answer never grants permission to run a tool.
      TEXT
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "question" => { "type" => "string", "description" => "The question to ask" },
          "options" => { "type" => "array", "items" => { "type" => "string" },
                         "description" => "Distinct, non-empty answers to choose from" },
          "multiple" => { "type" => "boolean", "description" => "Whether several options may be chosen" }
        },
        "required" => %w[question options],
        "additionalProperties" => false
      }.freeze
      SNIPPET = "Ask the user a question and wait for the answer"
      GUIDELINES = ["Use ask only when the answer changes what you do next"].freeze

      # Registers the tool. Without a +responder+ there is no one to ask.
      class Plugin
        def initialize(responder: nil)
          @responder = responder
        end

        def name = "ask"

        def apply(context)
          context.tool(Tools::Ask.new(responder: @responder))
        end
      end

      # The responder returns the answer, or nil when the user closed the question.
      def initialize(responder: nil)
        @responder = responder
        # One question has the keyboard at a time.
        @turn = Thread::Mutex.new
      end

      def name = "ask"
      def description = DESCRIPTION
      def parameters = PARAMETERS
      def changed_path(_arguments) = nil

      # Checked before the arguments are coerced, so that a number is not taken
      # for an option.
      def prepare_arguments(arguments)
        question = arguments["question"]
        raise "question must be a non-empty string" unless text?(question)

        options = arguments["options"]
        unless options.is_a?(Array) && !options.empty? && options.all? { text?(_1) } && options.uniq == options
          raise "options must be a non-empty array of distinct, non-empty strings"
        end
        raise "multiple must be true or false" unless [nil, true, false].include?(arguments["multiple"])

        arguments
      end

      def execute(arguments, signal:)
        responder = @responder
        return Result.text("Unable to ask: there is no interactive screen to answer on.") unless responder

        @turn.synchronize do
          check(signal)
          answer = responder.call(arguments.fetch("question").to_s, Array(arguments["options"]).map(&:to_s),
                                  arguments["multiple"] == true)
          check(signal)
          Result.text(reply(answer))
        end
      end

      private

      def text?(value) = value.is_a?(String) && !value.strip.empty?

      def check(signal)
        raise "Operation aborted" if signal&.aborted?
      end

      def reply(answer)
        return "The question is unanswered: the user closed it without choosing." if answer.nil?

        "The user answered: #{JSON.generate(answer)}"
      end
    end
  end
end
