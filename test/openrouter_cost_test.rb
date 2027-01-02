# frozen_string_literal: true

require "test_helper"
require "delegate"
require "stringio"
require "support/fake_llm"
require "tlruby"
require "tlruby/agent/loop"
require "tlruby/llm/openai_completions"
require "tlruby/llm/openai_responses"
require "tlruby/session/store"

# OpenRouter says in each response what it charged for it
# (openrouter.ai/docs/guides/guides/usage-accounting): usage.cost, in credits,
# whose base currency is the US dollar.
class OpenRouterCostTest < Minitest::Test
  LLM = TLRuby::LLM
  OPENROUTER = "https://openrouter.ai/api/v1"
  # A model tlruby knows no price of.
  UNKNOWN = "vendor/unknown-model"
  LISTED = { "cost" => { "input" => 1_000_000, "output" => 1_000_000, "cacheRead" => 0, "cacheWrite" => 0 } }.freeze

  # Sends what was addressed elsewhere to the fake server, and keeps the bodies.
  class Redirect < TLRuby::LLM::HTTP
    attr_reader :bodies

    def initialize(url)
      super()
      @url = url
      @bodies = []
    end

    def post(uri, headers, body, **, &)
      @bodies << body
      super(URI.join(@url, uri.path), headers, body, **, &)
    end
  end

  def completion(usage)
    counts = { prompt_tokens: 12, completion_tokens: 5 }.merge(usage)
    FakeLLM.completion([FakeLLM.chunk({ content: "ok" }), FakeLLM.chunk({}, finish: "stop", usage: counts)])
  end

  def responded(usage)
    item = { type: "message", id: "m1", role: "assistant", content: [{ type: "output_text", text: "ok" }] }
    FakeLLM.response([{ type: "response.output_item.added", output_index: 0, item: item.merge(content: []) },
                      { type: "response.output_item.done", output_index: 0, item: item }],
                     final: FakeLLM.response_end(usage: usage))
  end

  def with_client(*replies, base_url: OPENROUTER, client: LLM::OpenAICompletions)
    FakeLLM.run(*replies) do |url, _|
      Sync do
        http = Redirect.new(url)
        begin
          yield client.new(api_key: "test-key", http: http, base_url: base_url, provider: "router"), http
        ensure
          http.close
        end
      end
    end
  end

  def request = LLM::Request.new(model: UNKNOWN, messages: [LLM::UserMessage.new(content: "hi")])

  def answered(reply, **options)
    message = with_client(reply, **options) { |client, _| client.stream(request) { nil } }

    assert_equal "stop", message.stop_reason, message.error_message
    message
  end

  def billed(usage, **options) = answered(completion(usage), **options).usage.billed

  def test_the_cost_openrouter_tells_is_read_in_both_of_its_protocols
    assert_in_delta 0.95, billed({ cost: 0.95 })
    said = answered(responded({ cost: 0.25, is_byok: false }), client: LLM::OpenAIResponses)

    assert_in_delta 0.25, said.usage.billed
    assert_in_delta 0.0, billed({ cost: 0 })
  end

  # With the user's own key, the account is charged a fee and the upstream
  # provider charges the rest to that key.
  def test_with_the_users_own_key_the_upstream_charge_comes_on_top
    own = { cost: 0.01, is_byok: true }

    assert_in_delta 0.21, billed(own.merge(cost_details: { upstream_inference_cost: 0.2 }))
    split = { upstream_inference_cost: nil, upstream_inference_prompt_cost: 0.1,
              upstream_inference_completions_cost: 0.2 }

    assert_in_delta 0.31, billed(own.merge(cost_details: split))
    halves = { upstream_inference_input_cost: 0.3, upstream_inference_output_cost: 0.4 }

    assert_in_delta 0.71, billed(own.merge(cost_details: halves))
    [nil, "a lot", {}, { upstream_inference_cost: -1 }, { upstream_inference_cost: "0.2" }].each do |details|
      assert_nil billed(own.merge(cost_details: details)), details.inspect
    end
  end

  def test_a_cost_that_cannot_be_one_is_ignored
    [nil, -0.5, "0.95", true, [1], { total: 1 }, 1e12, 10**400].each do |odd|
      assert_nil billed({ cost: odd }), odd.inspect
    end
    message = answered(completion({ cost: -1 }))

    assert_equal [12, 5], [message.usage.input, message.usage.output], "the counts were lost with the cost"
    assert_nil billed({})
  end

  # Billing proxies such as LiteLLM tell their charge in the same field.
  def test_a_cost_told_by_any_server_is_taken
    %w[https://openrouter.ai/api/v1 https://eu.openrouter.ai/api/v1 https://OpenRouter.ai/api/v1].each do |url|
      assert_in_delta 0.5, billed({ cost: 0.5 }, base_url: url), 0.001, url
    end
    %w[https://api.example.com/v1 https://openrouter.ai.example.com/v1 https://notopenrouter.ai/v1
       https://example.com/openrouter.ai/v1].each do |url|
      assert_in_delta 0.5, billed({ cost: 0.5 }, base_url: url), 0.001, url
    end
  end

  def test_no_request_differs_for_the_cost
    bodies = [OPENROUTER, "https://api.example.com/api/v1"].map do |url|
      with_client(completion({ cost: 0.5 }), base_url: url) do |client, http|
        client.stream(request) { nil }
        http.bodies.first
      end
    end

    assert_equal bodies.first, bodies.last
    refute_includes JSON.parse(bodies.first).keys, "usage"
  end

  def usage(billed: nil, input: 0, output: 0)
    said = LLM::Usage.new
    said.input = input
    said.output = output
    said.billed = billed
    said
  end

  def spec
    definition = { "id" => UNKNOWN, "name" => UNKNOWN, "api" => "openai-completions", "maxTokens" => 1000,
                   "input" => ["text"], "reasoning" => false }
    TLRuby::Models::Model.new("router", definition.merge(LISTED))
  end

  def test_what_was_charged_stands_over_the_listed_price
    said = usage(billed: 0.5, input: 1, output: 2)
    said.price(spec)

    assert_equal({ input: 1.0, output: 2.0, cacheRead: 0.0, cacheWrite: 0.0, total: 0.5, totalFromProvider: true },
                 said.cost)
    listed = usage(input: 1, output: 2)
    listed.price(spec)

    assert_in_delta 3.0, listed.cost[:total]
    refute listed.cost.key?(:totalFromProvider)
  end

  def test_what_was_charged_makes_an_unknown_price_known
    said = usage(billed: 0.5, input: 1)
    said.price(nil)

    assert_equal [0.5, true], said.cost.values_at(:total, :totalFromProvider)
    unsaid = usage(input: 1)
    unsaid.price(nil)

    assert_nil unsaid.cost
  end

  # A summary may take several requests. A sum is what was charged only when
  # that is known of every request that counted anything.
  def test_the_charges_of_several_requests_add_up
    sum = LLM::Usage.new
    [usage(billed: 0.25, input: 1), usage, usage(billed: 0.5, output: 2)].each { |one| sum.add(one) }

    assert_equal [1, 2, 0.75], [sum.input, sum.output, sum.billed]
    sum.add(usage(input: 4))

    assert_equal [5, nil], [sum.input, sum.billed]
    sum.add(usage(billed: 1.0, input: 1))

    assert_nil sum.billed
  end

  def agent(client, store, **options)
    kernel = TLRuby::Kernel.new
    kernel.load(TLRuby::Tools::Pipeline::Plugin.new)
    TLRuby::Agent::Loop.new(client: client, pipeline: kernel.service("tools"), model: UNKNOWN, **options)
  end

  # What /usage, the status area and a session opened again all count from.
  def totals(store)
    TLRuby::Usage.of_entries(store.entries)
  end

  def ran(reply, path)
    store = TLRuby::Session::Store.open(path, cwd: File.dirname(path), warnings: StringIO.new)
    with_client(reply) do |client, _|
      loop = agent(client, store)
      loop.run([LLM::UserMessage.new(content: "hi")]) do |event|
        store.record(event.message) if event.type == "message_end"
      end
      loop.spent
    end
  ensure
    store.close
  end

  def test_a_session_shows_what_was_charged_also_when_opened_again
    Dir.mktmpdir("tlruby-cost") do |dir|
      { 0.95 => "paid.jsonl", 0 => "free.jsonl" }.each do |cost, name|
        path = File.join(dir, name)
        spent = ran(completion({ cost: cost }), path)
        store = TLRuby::Session::Store.open(path, cwd: dir, warnings: StringIO.new)
        begin
          [spent, totals(store)].each do |tally|
            assert_equal [true, false], [tally.priced?, tally.unpriced?], name
            assert_in_delta cost, tally.cost
          end
        ensure
          store.close
        end
      end
    end
  end

  # Charges a quarter for each answer of the client it stands for.
  class Charging < SimpleDelegator
    def stream(request, &)
      __getobj__.stream(request, &).tap { |answer| answer.usage.billed = 0.25 }
    end
  end

  def test_a_summary_is_recorded_with_what_was_charged_for_it
    store = TLRuby::Session::Store.memory(cwd: "/work")
    3.times do |number|
      store.record(LLM::UserMessage.new(content: "request #{number} #{"word " * 300}"))
      answer = LLM::AssistantMessage.new(model: UNKNOWN, content: [LLM::Text.new("done " * 300)])
      store.record(answer)
    end
    with_client(completion({})) do |client, _|
      charging = Charging.new(client)
      settings = TLRuby::Compaction::Settings.new(keep_recent_tokens: 500)
      compactor = TLRuby::Agent::Compactor.new(session: store, settings: settings)
      loop = agent(charging, store, messages: store.messages, compactor: compactor)

      result = loop.compact

      assert_equal :compacted, result.status, result.error
    end
    cost = store.entries.reverse_each.find { |entry| entry["type"] == "compaction" }.dig("usage", "cost")

    assert_equal [0.25, true], cost.values_at("total", "totalFromProvider")
  end
end
