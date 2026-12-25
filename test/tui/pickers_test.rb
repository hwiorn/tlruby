# frozen_string_literal: true

require "test_helper"
require "stringio"
require "support/fake_llm"
require "tlruby"
require "tlruby/agent/loop"
require "tlruby/session/store"

# The windows that choose a session, a model or a branch, and what choosing in
# them does.
class PickersTest < Minitest::Test
  LAB = { "lab" => { "baseUrl" => "http://localhost:1/v1", "api" => "openai-completions",
                     "models" => [{ "id" => "local", "maxTokens" => 1234 }] } }.freeze

  def completion(text)
    FakeLLM.completion([FakeLLM.chunk({ role: "assistant" }), FakeLLM.chunk({ content: text }),
                        FakeLLM.chunk(finish: "stop")])
  end

  # An agent with the bash tool that asks the fake server at +url+.
  def with_agent(url)
    Dir.mktmpdir("tlruby-picker") do |dir|
      kernel = TLRuby::CLI.boot({ "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url },
                                warnings: StringIO.new, tools: %w[bash], cwd: dir)
      spec = TLRuby::Models::Catalog.new.model("anthropic", "claude-opus-5-5")
      agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"),
                                      model: spec.id, spec: spec)
      yield agent, kernel, TLRuby::Session::Store.memory(cwd: dir)
    ensure
      kernel&.plugins&.reverse_each { |name| kernel.unload(name) }
    end
  end

  # ledger: REQ-TUI-12 "실행 중에 모델 변경"
  def test_a_run_takes_the_model_chosen_while_it_goes_on
    FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(["t1", "bash", { command: "true" }]))) do |url, server|
      FakeLLM.run(completion("done")) do |other_url, other|
        with_agent(url) do |agent, kernel, session|
          lab = TLRuby::Models::Catalog.new(LAB).model("lab", "local")
          agent.run([TLRuby::LLM::UserMessage.new(content: "go")]) do |event|
            session.record(event.message) if event.message && event.type == "message_end"
            next unless event.type == "tool_execution_start"

            client = kernel.service("llm_clients").build(provider: "lab", api: lab.api, key: "other-key",
                                                         base_url: "#{other_url}/v1")
            agent.change(client: client, model: lab.id, thinking: nil, spec: lab)
            session.change_model(provider: "lab", model: lab.id, thinking: nil)
          end

          assert_equal 1, server.requests.size
          sent = other.requests.fetch(0)
          assert_equal ["local", 1234, "Bearer other-key"],
                       [sent.json["model"], sent.json["max_completion_tokens"], sent.headers["authorization"]]
          assert_equal %w[lab local], session.model
        end
      end
    end
  end

  def test_a_change_of_model_records_the_level_only_when_it_changes
    session = TLRuby::Session::Store.memory(cwd: Dir.pwd)
    session.start(provider: "anthropic", model: "claude-opus-5-5", thinking: "high")
    session.change_model(provider: "anthropic", model: "claude-sonnet-5-6", thinking: "high")
    session.change_model(provider: "lab", model: "local", thinking: nil)
    types = session.entries.map { |entry| entry.values_at("type", "modelId", "thinkingLevel").compact }

    assert_equal [["model_change", "claude-opus-5-5"], %w[thinking_level_change high],
                  ["model_change", "claude-sonnet-5-6"], %w[model_change local], %w[thinking_level_change off]], types
  end
end
