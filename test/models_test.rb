# frozen_string_literal: true

require "test_helper"
require "json"
require "tlruby"

# What the program knows of the models it can ask. The expected values are those
# of Pi's catalog sources (packages/ai/catalog at 9d2e941), not of the data
# files under test. The cases of output limits, thinking levels and cache write
# prices are Pi's (packages/ai/test/clamp-max-tokens.test.ts, max-thinking.test.ts
# and anthropic-cache-write-1h-cost.test.ts), MIT License, Copyright (c) 2026
# Earendil Inc. See NOTICE.
class ModelsTest < Minitest::Test
  Spent = Struct.new(:input, :output, :cache_read, :cache_write, :cache_write_1h, keyword_init: true)

  WINDOW = 1_048_576

  def catalog(providers = {}) = TLRuby::Models::Catalog.new(providers)

  def model(provider, id) = catalog.model(provider, id)

  def listed(provider, id) = model(provider, id).tap { assert_nil _1.note, "#{id} is not in the catalog" }

  def spent(input: 0, output: 0, cache_read: 0, cache_write: 0, cache_write_1h: nil)
    Spent.new(input:, output:, cache_read:, cache_write:, cache_write_1h:)
  end

  def custom(definition, **provider)
    entry = { "baseUrl" => "http://localhost:11434/v1", "api" => "openai-completions",
              "models" => [{ "id" => "local" }.merge(definition)] }.merge(provider.transform_keys(&:to_s))
    catalog({ "lab" => entry }).model("lab", "local")
  end

  def test_the_catalog_has_the_default_model_of_each_provider
    assert_equal "claude-opus-5-5", catalog.default_id("anthropic")
    assert_equal "gpt-6.2-sol", catalog.default_id("openai")
    %w[anthropic openai].each do |provider|
      assert_nil model(provider, catalog.default_id(provider)).note
    end
  end

  def test_the_record_of_claude_sonnet_5_6_is_pis
    found = listed("anthropic", "claude-sonnet-5-6")

    assert_equal "Claude Sonnet 5.6", found.name
    assert_equal "anthropic-messages", found.api
    assert_equal 1_000_000, found.context_window
    assert_equal 128_000, found.max_tokens
    assert_predicate found, :images?
    assert_predicate found, :adaptive_thinking?
    assert_equal %w[low medium high xhigh max], found.thinking_levels
    refute_predicate found, :can_stop_thinking?
    cost = found.cost_of(spent(input: 1_000_000, output: 1_000_000, cache_read: 1_000_000, cache_write: 1_000_000))
    assert_equal({ input: 2.0, output: 10.0, cacheRead: 0.1, cacheWrite: 2.5, total: 14.6 },
                 cost.transform_values { |value| value.round(6) })
  end

  def test_the_openai_models_with_a_long_context_price_keep_their_full_context_window
    found = listed("openai", "gpt-5.4")

    assert_equal "openai-responses", found.api
    assert_equal 1_050_000, found.context_window
    assert_equal 128_000, found.max_tokens
    assert_equal "none", found.effort("off")
    assert_equal %w[off low medium high xhigh], found.thinking_levels

    astra = listed("openai", "gpt-6.3-astra")
    assert_equal 1_050_000, astra.context_window
  end

  def test_every_record_has_what_callers_ask_for
    all = catalog.all

    assert_operator all.size, :>, 40
    assert_equal all.size, all.map(&:reference).uniq.size
    all.each do |found|
      assert_includes %w[anthropic openai], found.provider
      assert_includes %w[anthropic-messages openai-responses], found.api, found.reference
      assert_operator found.context_window, :>, 0, found.reference
      assert_operator found.max_tokens, :>, 0, found.reference
      assert_includes found.input, "text", found.reference
      refute_empty found.thinking_levels, found.reference
      refute_nil found.cost_of(spent(input: 1)), found.reference
      assert_nil found.note
    end
  end

  def test_a_model_is_found_by_its_id_and_by_provider_and_id
    assert_equal ["anthropic/claude-opus-5-5"], catalog.resolve("Claude-Opus-5-5").map(&:reference)
    assert_equal ["openai/gpt-6.2-sol"], catalog.resolve("OpenAI/GPT-6.2-Sol").map(&:reference)
    assert_empty catalog.resolve("anthropic/gpt-6.2-sol")
    assert_empty catalog.resolve("nothing-like-it")
  end

  def test_an_id_two_providers_serve_is_settled_by_the_one_that_can_be_used
    twice = { "lab" => { "baseUrl" => "http://x", "api" => "openai-responses",
                         "models" => [{ "id" => "gpt-6.2-sol" }] } }
    both = catalog(twice)

    assert_equal %w[openai/gpt-6.2-sol lab/gpt-6.2-sol], both.resolve("gpt-6.2-sol").map(&:reference)
    assert_equal ["lab/gpt-6.2-sol"], both.resolve("gpt-6.2-sol") { |provider| provider == "lab" }.map(&:reference)
    assert_equal ["openai/gpt-6.2-sol"], both.resolve("openai/gpt-6.2-sol").map(&:reference)
  end

  def test_an_id_newer_than_the_catalog_gets_safe_defaults_and_a_note
    newer = model("anthropic", "claude-opus-9")

    assert_equal "claude-opus-9", newer.id
    assert_equal "anthropic-messages", newer.api
    assert_equal 64_000, newer.max_tokens
    assert_predicate newer, :images?
    assert_predicate newer, :adaptive_thinking?
    assert_equal model("anthropic", "claude-opus-5-5").thinking_levels, newer.thinking_levels
    assert_nil newer.cost_of(spent(input: 10, output: 10))
    assert_equal "tlruby knows nothing of anthropic/claude-opus-9: it takes it to think and read images as " \
                 "claude-opus-5-5 does, asks for at most 64000 tokens, and does not know its context window or " \
                 "its price. ~/.tlruby/agent/models.json can describe it.", newer.note
    assert_equal 128_000, model("openai", "gpt-9").max_tokens
  end

  def test_the_context_window_of_a_model_nothing_is_known_of_is_not_guessed
    assert_nil model("anthropic", "claude-opus-9").context_window
    assert_nil model("openai", "gpt-9").context_window
    assert_equal 64_000, model("anthropic", "claude-opus-9").output_limit(input_tokens: 900_000)
  end

  def test_an_unknown_provider_has_no_model
    assert_nil model("nowhere", "claude-opus-5-5")
    assert_empty catalog.models("nowhere")
  end

  def test_a_note_holds_no_control_characters
    refute_match(/[[:cntrl:]]/, model("anthropic", "claude-\e[31mred\nline").note)
  end

  def test_only_the_models_of_providers_with_a_key_can_be_used
    asked = []
    found = catalog.available do |provider|
      asked << provider
      provider == "openai"
    end

    assert_equal %w[anthropic openai], asked
    assert_equal ["openai"], found.map(&:provider).uniq
    assert_equal catalog.models("openai").size, found.size
  end

  def test_the_list_is_empty_when_no_provider_has_a_key
    assert_empty(catalog.available { false })
  end

  def test_a_key_command_is_not_run_to_learn_that_there_is_a_key
    Dir.mktmpdir do |folder|
      marker = File.join(folder, "ran")
      secret = TLRuby::Config::Secret.new({}, folder:, seconds: 5)

      assert TLRuby::Models.key?(["!touch #{marker}"], secret)
      refute_path_exists marker
    end
  end

  def test_a_key_is_there_only_when_what_it_names_is
    secret = TLRuby::Config::Secret.new({ "SET" => "value" }, folder: nil, seconds: 5)

    assert TLRuby::Models.key?([nil, "literal"], secret)
    assert TLRuby::Models.key?(["$SET"], secret)
    assert TLRuby::Models.key?(["$UNSET_FIRST", "${SET}"], secret)
    refute TLRuby::Models.key?(["$UNSET"], secret)
    refute TLRuby::Models.key?([nil, ""], secret)
    refute TLRuby::Models.key?([], secret)
  end

  def test_a_reasoning_model_without_a_map_has_no_xhigh_or_max
    found = custom({ "reasoning" => true })

    assert_equal %w[off minimal low medium high], found.thinking_levels
    assert_equal "high", found.clamp_thinking("max")
  end

  def test_xhigh_and_max_are_offered_when_the_map_names_them
    found = custom({ "reasoning" => true, "thinkingLevelMap" => { "xhigh" => "xhigh", "max" => "max" } })

    assert_equal %w[off minimal low medium high xhigh max], found.thinking_levels
    assert_equal "max", found.clamp_thinking("max")
  end

  def test_a_level_that_is_not_there_becomes_the_next_one_up
    found = custom({ "reasoning" => true, "thinkingLevelMap" => { "xhigh" => nil, "max" => "max" } })

    assert_equal %w[off minimal low medium high max], found.thinking_levels
    assert_equal "max", found.clamp_thinking("xhigh")
    assert_equal "low", listed("anthropic", "claude-sonnet-5-6").clamp_thinking("off")
    assert_equal "low", listed("anthropic", "claude-sonnet-5-6").clamp_thinking("minimal")
    assert_equal "low", listed("anthropic", "claude-sonnet-5-6").clamp_thinking("no such level")
  end

  def test_a_model_that_does_not_reason_only_has_off
    found = listed("openai", "gpt-4o")

    assert_equal ["off"], found.thinking_levels
    assert_equal "off", found.clamp_thinking("high")
    assert_nil found.effort("high")
    assert_nil found.effort("off")
  end

  def test_the_effort_is_what_the_server_is_asked_for
    assert_equal "max", listed("anthropic", "claude-opus-4-6").effort("xhigh")
    assert_equal "low", listed("anthropic", "claude-opus-4-6").effort("minimal")
    assert_equal "medium", listed("anthropic", "claude-opus-4-6").effort("medium")
    assert_nil listed("anthropic", "claude-opus-4-6").effort("off")
    assert_predicate listed("anthropic", "claude-opus-4-6"), :can_stop_thinking?
    assert_nil listed("openai", "gpt-6.2-sol").effort("off")
    assert_equal "low", listed("openai", "gpt-6.2-sol").effort("minimal")
    assert_equal "max", listed("openai", "gpt-6.2-sol").effort("max")
    assert_equal "none", custom({ "reasoning" => true }).effort("off")
    assert_equal "minimal", custom({ "reasoning" => true }).effort("minimal")
  end

  def test_an_answer_may_be_as_long_as_the_model_allows_and_no_longer
    found = listed("anthropic", "claude-opus-4-5")

    assert_equal 64_000, found.output_limit
    assert_equal 1_000, found.output_limit(1_000)
    assert_equal 64_000, found.output_limit(500_000)
  end

  def room(max_tokens, window, input)
    custom({ "contextWindow" => window, "maxTokens" => max_tokens }).output_limit(input_tokens: input)
  end

  def test_the_output_limit_leaves_room_for_the_input_in_the_window
    assert_equal WINDOW - 220_815 - 33_123, room(943_718, WINDOW, 220_815)
    assert_equal WINDOW - 10_000 - 4_096, room(WINDOW, WINDOW, 10_000)
    assert_equal 64_000, room(64_000, WINDOW, 100_000)
    assert_equal 32_768, room(943_718, WINDOW, 912_000)
    assert_equal WINDOW - 1_030_000 - 4_096, room(943_718, WINDOW, 1_030_000)
    assert_equal 1, room(943_718, WINDOW, 1_050_000)
  end

  def test_a_small_window_limits_the_answer_to_what_is_left_of_it
    assert_equal 32_768 - 20_000 - 4_096, room(32_768, 32_768, 20_000)
    assert_equal 32_768, custom({ "contextWindow" => 32_768 }).context_window
  end

  def test_an_hour_long_cache_write_costs_twice_the_input_price
    found = listed("anthropic", "claude-opus-4-8")

    split = found.cost_of(spent(input: 100, output: 5, cache_write: 1_000_000, cache_write_1h: 400_000))
    assert_in_delta 7.75, split.fetch(:cacheWrite), 1e-10
    assert_in_delta 6.25, found.cost_of(spent(cache_write: 1_000_000)).fetch(:cacheWrite), 1e-10
    all = found.cost_of(spent(cache_write: 6_535, cache_write_1h: 6_535))
    assert_in_delta 6_535 * 5 * 2 / 1e6, all.fetch(:cacheWrite), 1e-12
  end

  def test_a_request_with_more_input_than_a_tier_is_priced_by_that_tier
    found = listed("openai", "gpt-5.4")

    at = found.cost_of(spent(input: 2_000, cache_read: 270_000, output: 1_000_000))
    over = found.cost_of(spent(input: 2_000, cache_read: 270_001, output: 1_000_000))

    assert_in_delta 15.0, at.fetch(:output), 1e-10
    assert_in_delta 22.5, over.fetch(:output), 1e-10
    assert_in_delta 0.01, over.fetch(:input), 1e-10
    assert_in_delta over.values_at(:input, :output, :cacheRead, :cacheWrite).sum, over.fetch(:total), 1e-10
  end

  def test_the_script_writes_the_chat_models_of_the_two_ways_of_asking
    Dir.mktmpdir do |folder|
      pi = fake_pi(folder)
      out = File.join(folder, "out")
      script = File.expand_path("../script/models", __dir__)

      assert system(RbConfig.ruby, script, pi, "abc1234", out, out: File::NULL), "script/models failed"

      written = JSON.parse(File.read(File.join(out, "openai.json")))
      assert_equal({ "package" => "@earendil-works/pi-ai", "version" => "9.9.9",
                     "generatedAt" => "2030-01-01T00:00:00Z", "commit" => "abc1234" }, written.fetch("source"))
      assert_equal [{ "id" => "a-model", "name" => "A", "api" => "openai-responses", "contextWindow" => 10,
                      "maxTokens" => 5, "input" => ["text"], "reasoning" => false,
                      "cost" => { "input" => 1, "output" => 2, "cacheRead" => 0, "cacheWrite" => 0 } }],
                   written.fetch("models")
    end
  end

  # A pi-ai package with one chat model to keep and one of another API.
  def fake_pi(folder)
    pi = File.join(folder, "pi-ai")
    data = File.join(pi, "dist/providers/data")
    FileUtils.mkdir_p(data)
    File.write(File.join(pi, "package.json"), JSON.generate(name: "@earendil-works/pi-ai", version: "9.9.9"))
    File.write(File.join(data, ".manifest.json"), JSON.generate(generatedAt: "2030-01-01T00:00:00Z"))
    kept = { id: "a-model", name: "A", api: "openai-responses", provider: "openai", baseUrl: "u",
             contextWindow: 10, maxTokens: 5, input: ["text"], reasoning: false, compat: { supportsStrictMode: true },
             cost: { input: 1, output: 2, cacheRead: 0, cacheWrite: 0 }, type: "chat" }
    other = kept.merge(id: "judge", api: "openai-decisions", type: "classifier")
    File.write(File.join(data, "openai.json"), JSON.generate("openai-responses" => { "chat:a-model" => kept },
                                                            "openai-decisions" => { "classifier:judge" => other }))
    File.write(File.join(data, "anthropic.json"), JSON.generate("anthropic-messages" => { "chat:a-model" => kept
      .merge(api: "anthropic-messages") }))
    pi
  end

  def test_the_built_gem_carries_the_catalog_data
    files = Gem::Specification.load(File.expand_path("../tlruby.gemspec", __dir__)).files

    assert_includes files, "lib/tlruby/models/anthropic.json"
    assert_includes files, "lib/tlruby/models/openai.json"
  end

  def test_custom_and_model_preserve_attachment_tool_call_reasoning_and_modalities
    custom = TLRuby::Models::Custom.new({
      "p" => {
        "api" => "openai-completions",
        "baseUrl" => "https://example.com/v1",
        "models" => [{
          "id" => "m-full",
          "reasoning" => true,
          "attachment" => true,
          "toolCall" => false,
          "input" => %w[text image audio video pdf],
          "contextWindow" => 100_000,
          "maxTokens" => 32_000,
          "cost" => { "input" => 1, "output" => 2, "cacheRead" => 0.1, "cacheWrite" => 0.2 }
        }]
      }
    }, {})
    defs = custom.apply("p", [])
    model = TLRuby::Models::Model.new("p", defs.first)

    assert model.reasoning?
    assert model.attachment?
    refute model.tool_call?
    assert model.images?
    assert model.audio?
    assert model.pdf?
    assert_equal %w[text image audio video pdf], model.input
  end
end
