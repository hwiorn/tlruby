# frozen_string_literal: true

require "tlruby/llm/message"
require "tlruby/compaction/tokens"

module TLRubyBench
  module Suites
    def self.register_compaction(runner)
      ascii_doc = ("def optimize_pipeline(input, limit: 100)\n  input.map { |x| x.to_s.strip }\nend\n") * 600
      korean_doc = ("성능 벤치마크에서 한글 토큰 추정 속도와 메모리 할당량을 함께 측정합니다. TLRuby Compaction::Tokens 테스트.\n") * 400

      messages = (1..150).map do |i|
        if i.odd?
          TLRuby::LLM::UserMessage.new(content: "Turn #{i}: analyze performance bottleneck in module_#{i}.rb — 한글 설명 포함")
        else
          TLRuby::LLM::AssistantMessage.new(
            content: [TLRuby::LLM::Text.new("Found hotspot in module_#{i}.rb with O(n^2) allocation.\n" * 4)],
            api: "anthropic-messages", provider: "anthropic", model: "claude-sonnet-4-5",
            stop_reason: "stop"
          )
        end
      end

      runner.suite("compaction") do |s|
        s.bench("tokens_of_text_ascii_48kb", iterations: 200, warmup: 20) do
          TLRuby::Compaction::Tokens.of_text(ascii_doc)
        end

        s.bench("tokens_of_text_korean_50kb", iterations: 100, warmup: 10) do
          TLRuby::Compaction::Tokens.of_text(korean_doc)
        end

        s.bench("tokens_sum_150_messages", iterations: 100, warmup: 10) do
          TLRuby::Compaction::Tokens.sum(messages)
        end
      end
    end
  end
end
