# frozen_string_literal: true

# Pi's context overflow detection (packages/ai/src/utils/overflow.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  module LLM
    # Recognises a conversation the model's context window cannot take.
    module Overflow
      PATTERN = Regexp.union(
        /prompt (?:is )?too long/i, # Anthropic and z.ai
        /prompt exceeds max length/i, # z.ai CN
        /(?<![a-z0-9_])request_too_large(?![a-z0-9_])/i, # Anthropic's request size code
        /decoded body exceeds \d+ bytes/i, # OpenCode Go, as HTTP 400
        /input is too long for requested model/i, # Amazon Bedrock
        /exceeds the context window/i, # OpenAI, both protocols
        /exceeds (?:the )?(?:model'?s )?maximum context length(?: of [\d,]+ tokens?|\s*\([\d,]+\))/i, # LiteLLM
        /context window exceeded/i, # LiteLLM's check before the call
        /input token count.*exceeds the maximum/i, # Google
        /maximum prompt length is \d+/i, # xAI
        /reduce the length of the messages/i, # Groq
        /maximum context length is \d+ tokens/i, # OpenRouter
        /exceeds (?:the )?maximum allowed input length of [\d,]+ tokens?/i, # OpenRouter, Poolside
        /input \(\d+ tokens\) is longer than the model'?s context length \(\d+ tokens\)/i, # Together
        /exceeds the limit of \d+/i, # GitHub Copilot
        /exceeds the available context size/i, # llama.cpp
        /greater than the context length/i, # LM Studio
        /context window exceeds limit/i, # MiniMax
        /exceeded model token limit/i, # Kimi
        /too large for model with \d+ maximum context length/i, # Mistral
        /prompt has [\d,]+ tokens?, but the configured context size is [\d,]+ tokens?/i, # DS4
        /model_context_window_exceeded/i, # z.ai's finish_reason as text
        /prompt too long; exceeded (?:max )?context length/i, # Ollama
        /range of input length should be/i, # DashScope
        /context[_ ]length[_ ]exceeded/i,
        /too many tokens/i,
        /token limit exceeded/i,
        # HTTP 413, as the status and not as a number the body mentions.
        /^(?:[\w -]+ API error \(413\):|413(?:\s|:|$))/i
      )

      # Throttling that reads like an overflow.
      NOT_OVERFLOW = Regexp.union(
        /^(Throttling error|Service unavailable):/i, # AWS Bedrock
        /rate limit/i,
        /too many requests/i
      )

      # +context_window+ is the model's, needed to see the providers that say
      # nothing and take, or cut, an input that does not fit.
      def self.context_overflow?(message, context_window: nil)
        text = message.error_message
        return !NOT_OVERFLOW.match?(text) && PATTERN.match?(text) if message.stop_reason == "error" && text

        context_window&.positive? ? over_window?(message, context_window) : false
      end

      def self.over_window?(message, window)
        usage = message.usage
        # A guess of tlruby's own proves nothing about the server.
        return false if usage.estimated

        sent = usage.input + usage.cache_read
        case message.stop_reason
        when "stop" then sent > window
        # The input was cut to fit, and there is no room left to answer.
        when "length" then usage.output.zero? && sent >= window * 0.99
        else false
        end
      end

      private_class_method :over_window?
    end
  end
end
