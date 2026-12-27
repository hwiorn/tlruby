# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "tlruby/session/store"
require "tlruby/llm/message"
require "tlruby/llm/transform"
require "tlruby/compaction/tokens"

module TLRubyBench
  module Suites
    def self.register_large_session(runner)
      bench_dir = Dir.mktmpdir("tlruby-bench-large-session")
      at_exit { FileUtils.rm_rf(bench_dir) }

      # Seed a 2,000-entry JSONL session on disk (~1.5 MB)
      seed = TLRuby::Session::Store.create(bench_dir, cwd: bench_dir, warnings: [])
      1000.times do |i|
        seed.append(
          { "type" => "message", "message" => { "role" => "user", "content" => "Turn #{i}: analyze large session file_#{i}.rb and verify invariants.", "timestamp" => 1_700_000_000_000 + i * 2 } },
          { "type" => "message", "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "Completed turn #{i} inspection with verified output. " * 8 }], "timestamp" => 1_700_000_000_001 + i * 2 } }
        )
      end
      seed_path = seed.path
      seed.close

      # 1,000-message conversation (333 turns x 3 messages + 1)
      large_messages = []
      333.times do |i|
        large_messages << TLRuby::LLM::UserMessage.new(content: "Inspect module_#{i}.rb and optimize memory usage.")
        msg = TLRuby::LLM::AssistantMessage.new(
          content: [
            TLRuby::LLM::Thinking.new("Evaluating module_#{i}.rb allocations", signature: "sig-#{i}"),
            TLRuby::LLM::Text.new("Checking module_#{i}.rb."),
            TLRuby::LLM::ToolCall.new(id: "tc_#{i}", name: "read", arguments: { "path" => "lib/mod_#{i}.rb" })
          ],
          api: "anthropic-messages", provider: "anthropic", model: "claude-sonnet-4-5",
          stop_reason: "toolUse"
        )
        msg.usage.input = 8000 + i * 20
        msg.usage.output = 300
        large_messages << msg
        large_messages << TLRuby::LLM::ToolResultMessage.new(
          tool_call_id: "tc_#{i}", tool_name: "read",
          content: [TLRuby::LLM::Text.new("def work_#{i}; #{i}; end\n" * 6)]
        )
      end
      large_messages << TLRuby::LLM::UserMessage.new(content: "Summarize all findings.")

      runner.suite("large_session") do |s|
        s.bench("store_append_1000_entries_mem", iterations: 15, warmup: 2, quick_iterations: 3) do
          st = TLRuby::Session::Store.memory(cwd: bench_dir)
          500.times do |i|
            st.append(
              { "type" => "message", "message" => { "role" => "user", "content" => "prompt #{i}", "timestamp" => i } },
              { "type" => "message", "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "reply #{i}" * 4 }], "timestamp" => i + 1 } }
            )
          end
        end

        s.bench("store_cold_open_2000_entries", iterations: 15, warmup: 2, quick_iterations: 3) do
          st = TLRuby::Session::Store.open(seed_path, cwd: bench_dir, warnings: [])
          st.close
        end

        s.bench("store_branch_2000_entries", iterations: 150, warmup: 10) do
          seed.branch
        end

        s.bench("transform_history_1000_msgs", iterations: 30, warmup: 5, quick_iterations: 6) do
          TLRuby::LLM::Transform.history(large_messages, provider: "openai", api: "openai-responses", model: "gpt-5")
        end

        s.bench("compaction_tokens_1000_msgs", iterations: 30, warmup: 5, quick_iterations: 6) do
          TLRuby::Compaction::Tokens.sum(large_messages)
        end
      end
    end
  end
end
