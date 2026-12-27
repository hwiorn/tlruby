# frozen_string_literal: true

require "tlruby/llm/sse"
require "tlruby/llm/message"
require "tlruby/llm/transform"
require "tlruby/llm/prefix_guard"
require "tlruby/usage"

module TLRubyBench
  module Suites
    def self.register_llm(runner)
      sse_stream = (1..1000).map do |i|
        "event: content_block_delta\n" \
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"token_#{i} 한글\"}}\n\n"
      end.join
      sse_chunks = sse_stream.b.scan(/.{1,73}/m)

      messages = []
      50.times do |i|
        messages << TLRuby::LLM::UserMessage.new(content: "Inspect file_#{i}.rb and optimize the hot loop.")
        msg = TLRuby::LLM::AssistantMessage.new(
          content: [
            TLRuby::LLM::Thinking.new("Checking allocation pattern in file_#{i}.rb", signature: "sig-#{i}"),
            TLRuby::LLM::Text.new("Reading file_#{i}.rb now."),
            TLRuby::LLM::ToolCall.new(id: "call_#{i}", name: "read", arguments: { "path" => "lib/file_#{i}.rb" })
          ],
          api: "anthropic-messages", provider: "anthropic", model: "claude-sonnet-4-5",
          stop_reason: "toolUse"
        )
        msg.usage.input = 4000 + i * 50
        msg.usage.output = 350
        msg.usage.cache_read = 3500
        msg.usage.cache_write = 500
        messages << msg
        messages << TLRuby::LLM::ToolResultMessage.new(
          tool_call_id: "call_#{i}", tool_name: "read",
          content: [TLRuby::LLM::Text.new("def work_#{i}\n  (1..100).sum\nend\n" * 10)]
        )
      end

      pg_payload = {
        "system" => [{ "type" => "text", "text" => "You are TLRuby coding agent.\n" * 40, "cache_control" => { "type" => "ephemeral" } }],
        "tools" => (1..15).map { |i| { "name" => "tool_#{i}", "description" => "Tool #{i} spec", "input_schema" => { "type" => "object" } } },
        "messages" => (1..60).map { |i| { "role" => i.odd? ? "user" : "assistant", "content" => [{ "type" => "text", "text" => "turn #{i} payload body " * 8 }] } }
      }
      pg_usage = TLRuby::LLM::Usage.new
      pg_usage.input = 12_000
      pg_usage.cache_read = 11_500
      pg_usage.cache_write = 500
      pg_usage.output = 400

      usages = (1..500).map do |i|
        u = TLRuby::LLM::Usage.new
        u.input = 1000 + i
        u.output = 250
        u.cache_read = 8000
        u.cache_write = 200
        u.cost = { input: 0.003, output: 0.004, cacheRead: 0.002, cacheWrite: 0.001, total: 0.01 }
        u
      end

      runner.suite("llm") do |s|
        s.bench("sse_decode_1000_events_frag", iterations: 60, warmup: 10) do
          dec = TLRuby::LLM::SSEDecoder.new
          count = 0
          sse_chunks.each { |chunk| count += dec.push(chunk).size }
          count += dec.finish.size
          raise "unexpected sse count #{count}" unless count == 1000
        end

        s.bench("transform_history_150_same", iterations: 100, warmup: 10) do
          TLRuby::LLM::Transform.history(messages, provider: "anthropic", api: "anthropic-messages", model: "claude-sonnet-4-5")
        end

        s.bench("transform_history_150_cross", iterations: 100, warmup: 10) do
          TLRuby::LLM::Transform.history(messages, provider: "openai", api: "openai-responses", model: "gpt-5")
        end

        s.bench("prefix_guard_60m_15tools", iterations: 80, warmup: 10) do
          guard = TLRuby::LLM::PrefixGuard.new
          guard.sent(pg_payload)
          guard.answered(pg_usage)
          guard.sent(pg_payload)
          guard.answered(pg_usage)
        end

        s.bench("usage_tally_500_turns", iterations: 300, warmup: 20) do
          tally = TLRuby::Usage::Tally.new
          usages.each { |u| tally.add(u) }
          tally.to_h
        end
      end
    end
  end
end
