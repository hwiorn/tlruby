# frozen_string_literal: true

# The mapping of thinking levels is adapted from Pi (packages/ai/src/api/
# anthropic-messages.ts, openai-responses.ts and catalog/families/*.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module LLM
    # Pi reads what each model takes from its model catalog. tlruby has none, so
    # these rules go by the model's name, for the levels the official models are
    # known to refuse.
    module Effort
      LEVELS = %w[off minimal low medium high xhigh max].freeze
      # Pi's token budgets for Claude models without adaptive thinking.
      BUDGETS = { "minimal" => 1024, "low" => 2048, "medium" => 8192, "high" => 16_384, "xhigh" => 16_384,
                  "max" => 16_384 }.freeze
      # What is left of the output limit beside the thinking.
      MIN_ANSWER = 1024
      # Claude 3.7, and every Claude model from 4 on.
      CLAUDE_REASONS = /claude-(?:(?:opus|sonnet|haiku)-[4-9]|3[.-]7|(?:fable|mythos)-\d)/
      ADAPTIVE = /(?:opus-4[.-][678]|sonnet-4[.-]6|(?:opus|sonnet|haiku)[.-]5|fable-5|mythos-5)/
      ALWAYS_THINKS = /(?:(?:opus|sonnet)-5-[56]|fable-5|mythos-5)/
      HAS_XHIGH = /(?:opus-4[.-][78]|(?:opus|sonnet|haiku)[.-]5|fable-5|mythos-5)/

      def self.claude_reasons?(model) = CLAUDE_REASONS.match?(model)

      # The fields a Messages request takes. nil asks for nothing at all. +spec+
      # is what the catalog says of the model; without it the name decides.
      def self.anthropic(level, model, spec: nil, max_tokens: nil)
        return {} unless level && (!spec || spec.reasoning?)

        adaptive = spec ? spec.adaptive_thinking? : ADAPTIVE.match?(model)
        stops = spec ? spec.can_stop_thinking? : !(adaptive && ALWAYS_THINKS.match?(model))
        return { thinking: { type: "disabled" } } if level == "off" && stops
        return budget(level, max_tokens) unless adaptive

        effort = spec ? spec.effort(level == "off" ? "minimal" : level) : claude_effort(level, model)
        { thinking: { type: "adaptive", display: "summarized" }, output_config: { effort: effort } }
      end

      # The budget of a model that takes one. The output limit counts the
      # thinking too, so the budget stays below it.
      def self.budget(level, max_tokens)
        budget = BUDGETS.fetch(level == "off" ? "minimal" : level)
        budget = max_tokens - MIN_ANSWER if max_tokens && max_tokens - MIN_ANSWER < budget
        return { thinking: { type: "disabled" } } if budget < BUDGETS.fetch("minimal")

        { thinking: { type: "enabled", budget_tokens: budget, display: "summarized" } }
      end
      private_class_method :budget

      # The effort an OpenAI model is asked for.
      def self.openai(level, model)
        case level
        when "off" then openai_off(model)
        when "minimal" then openai_minimal(model)
        when "xhigh", "max" then openai_above_high(level, model)
        else level
        end
      end

      def self.claude_effort(level, model)
        case level
        when "off", "minimal", "low" then "low"
        when "xhigh" then HAS_XHIGH.match?(model) ? "xhigh" : "max"
        else level
        end
      end
      private_class_method :claude_effort

      # Some models cannot stop reasoning; they get the least they take.
      def self.openai_off(model)
        return "minimal" if model.match?(/\Agpt-5(?:-|\z)/)

        model.match?(/\A(?:o\d|gpt-5\.\d-pro|gpt-6-astra|gpt-6\.1-sol|gpt-6\.[23]-(?:astra|sol))/) ? "low" : "none"
      end
      private_class_method :openai_off

      def self.openai_minimal(model) = model.match?(/\A(?:o\d|gpt-5\.|gpt-6)/) ? "low" : "minimal"
      private_class_method :openai_minimal

      def self.openai_above_high(level, model)
        return level if level == "max" && model.match?(/\A(?:gpt-5\.6|gpt-6)/)
        return "xhigh" if model.match?(/\A(?:gpt-5\.[2-9]|gpt-6)/)

        model.match?(/\A(?:o\d|gpt-)/) ? "high" : level
      end
      private_class_method :openai_above_high
    end
  end
end
