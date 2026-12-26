# frozen_string_literal: true

require "test_helper"
require "json"
require "stringio"
require "support/fake_llm"
require "support/tui_session"
require "tlruby"
require "tlruby/cli/choice"
require "tlruby/session/entry"
require "tlruby/tui/status_line"
require "tlruby/usage"

# The `models` and `modelOverrides` of models.json and the providers a user
# adds there. The cases are Pi's (packages/coding-agent/test/
# model-registry.test.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil
# Inc. See NOTICE.
class ModelsCustomTest < Minitest::Test
  PROXY = "https://my-proxy.example.com/v1"

  def catalog(providers = {}) = TLRuby::Models::Catalog.new(providers)

  def provider(models, **fields)
    { "baseUrl" => "http://localhost:11434/v1", "apiKey" => "ollama", "api" => "openai-completions",
      "models" => models }.merge(fields.transform_keys(&:to_s)).compact
  end

  def invalid(providers)
    assert_raises(TLRuby::Models::Invalid) { catalog(providers) }.message
  end

  def test_a_base_url_alone_keeps_every_model_and_moves_only_that_provider
    moved = catalog({ "anthropic" => { "baseUrl" => PROXY } })

    assert_equal catalog.models("anthropic").map(&:id), moved.models("anthropic").map(&:id)
    assert_equal [PROXY], moved.models("anthropic").map(&:base_url).uniq
    assert_equal [nil], moved.models("openai").map(&:base_url).uniq
    assert_empty moved.notices
  end

  def test_a_new_provider_speaks_each_of_the_three_ways
    %w[anthropic-messages openai-responses openai-completions].each do |api|
      found = catalog({ "lab" => provider([{ "id" => "m" }], api: api) })

      assert_equal api, found.model("lab", "m").api
      assert_equal %w[anthropic openai lab], found.providers
      assert_empty found.notices
    end
  end

  def test_a_new_model_takes_pis_defaults_for_what_is_not_said
    found = catalog({ "ollama" => provider([{ "id" => "qwen2.5-coder:7b" }]) }).model("ollama", "qwen2.5-coder:7b")

    assert_equal "qwen2.5-coder:7b", found.name
    assert_equal 128_000, found.context_window
    assert_equal 16_384, found.max_tokens
    assert_equal ["text"], found.input
    refute_predicate found, :images?
    assert_equal ["off"], found.thinking_levels
    assert_equal "http://localhost:11434/v1", found.base_url
    assert_nil found.note
    spent = Struct.new(:input, :output, :cache_read, :cache_write, :cache_write_1h).new(10, 10, 0, 0, nil)
    assert_nil found.cost_of(spent)
  end

  def test_a_new_model_needs_a_base_url_and_a_way_of_asking
    assert_equal 'providers.lab: "baseUrl" is required when defining custom models',
                 invalid({ "lab" => provider([{ "id" => "m" }], baseUrl: nil) })
    assert_equal 'providers.lab.models[0]: "api" is not set, at the provider or the model',
                 invalid({ "lab" => provider([{ "id" => "m" }], api: nil) })
  end

  def test_the_way_of_asking_and_the_address_may_be_the_models_own
    models = [{ "id" => "a", "api" => "anthropic-messages", "baseUrl" => "http://a" },
              { "id" => "b", "api" => "openai-responses", "baseUrl" => "http://b" }]
    found = catalog({ "lab" => { "models" => models } })

    assert_equal(%w[anthropic-messages openai-responses], found.models("lab").map(&:api))
    assert_equal(%w[http://a http://b], found.models("lab").map(&:base_url))
  end

  def test_a_new_model_of_a_built_in_provider_takes_its_way_of_asking
    found = catalog({ "openai" => { "models" => [{ "id" => "my-model" }] } })

    assert_equal "openai-responses", found.model("openai", "my-model").api
    assert_nil found.model("openai", "my-model").base_url
    assert_equal catalog.models("openai").size + 1, found.models("openai").size
  end

  def test_a_model_with_the_id_of_a_built_in_one_replaces_it_whole
    found = catalog({ "anthropic" => { "models" => [{ "id" => "claude-opus-5-5", "name" => "Mine" }] } })
    mine = found.model("anthropic", "claude-opus-5-5")

    assert_equal "Mine", mine.name
    assert_equal 128_000, mine.context_window
    assert_equal catalog.models("anthropic").size, found.models("anthropic").size
  end

  def test_a_models_base_url_goes_before_the_providers
    models = [{ "id" => "a" }, { "id" => "b", "baseUrl" => "http://b" }]
    found = catalog({ "anthropic" => { "baseUrl" => PROXY, "models" => models } })

    assert_equal PROXY, found.model("anthropic", "a").base_url
    assert_equal "http://b", found.model("anthropic", "b").base_url
    assert_equal PROXY, found.model("anthropic", "claude-opus-5-5").base_url
  end

  def test_the_compat_of_a_provider_reaches_all_its_models_and_a_models_own_goes_before_it
    models = [{ "id" => "a" }, { "id" => "b", "compat" => { "supportsStrictMode" => false } }]
    compat = { "supportsStrictMode" => true, "supportsDeveloperRole" => false }
    found = catalog({ "openai" => { "compat" => compat, "models" => models } })

    assert_equal compat, found.model("openai", "a").compat
    assert_equal compat.merge("supportsStrictMode" => false), found.model("openai", "b").compat
    assert_equal false, found.model("openai", "gpt-6.2-sol").compat.fetch("supportsDeveloperRole")
  end

  def test_an_override_changes_one_built_in_model_field_by_field
    override = { "name" => "Cheap", "contextWindow" => 1_050_000, "cost" => { "input" => 99 },
                 "thinkingLevelMap" => { "off" => nil } }
    found = catalog({ "openai" => { "modelOverrides" => { "gpt-5.4" => override } } })
    changed = found.model("openai", "gpt-5.4")
    spent = Struct.new(:input, :output, :cache_read, :cache_write, :cache_write_1h).new(1_000, 1_000_000, 0, 0, nil)

    assert_equal "Cheap", changed.name
    assert_equal 1_050_000, changed.context_window
    assert_equal 128_000, changed.max_tokens
    assert_equal %w[low medium high xhigh], changed.thinking_levels
    assert_in_delta 0.099, changed.cost_of(spent).fetch(:input), 1e-10
    assert_in_delta 15.0, changed.cost_of(spent).fetch(:output), 1e-10
    assert_equal catalog.model("openai", "gpt-5.5").name, found.model("openai", "gpt-5.5").name
  end

  def test_an_override_of_an_id_that_is_not_there_is_passed_over
    found = catalog({ "openai" => { "modelOverrides" => { "no-such" => { "name" => "x" } } } })

    assert_equal catalog.models("openai").map(&:id), found.models("openai").map(&:id)
  end

  def test_an_override_reaches_a_model_the_file_adds
    entry = provider([{ "id" => "m" }], modelOverrides: { "m" => { "maxTokens" => 7, "input" => %w[text image] } })
    found = catalog({ "lab" => entry }).model("lab", "m")

    assert_equal 7, found.max_tokens
    assert_predicate found, :images?
  end

  def test_the_api_of_a_built_in_provider_in_the_file_reaches_its_models
    found = catalog({ "openai" => { "api" => "openai-completions" } })

    assert_equal ["openai-completions"], found.models("openai").map(&:api).uniq
  end

  def test_an_id_with_slashes_is_read_after_the_longest_provider_name
    entry = provider([{ "id" => "anthropic/claude-opus-5-5" }])
    found = catalog({ "open" => entry, "open/router" => entry })

    assert_equal ["open/router", "anthropic/claude-opus-5-5"], found.split("Open/Router/anthropic/claude-opus-5-5")
    assert_equal ["open/router/anthropic/claude-opus-5-5"],
                 found.resolve("open/router/anthropic/claude-opus-5-5").map(&:reference)
    assert_nil found.split("anthropic/")
    assert_nil found.split("claude-opus-5-5")
  end

  def test_a_model_without_cost_has_no_price_and_one_of_zeros_is_free
    zeros = { "input" => 0, "output" => 0, "cacheRead" => 0, "cacheWrite" => 0 }
    found = catalog({ "lab" => provider([{ "id" => "unsaid" }, { "id" => "zeros", "cost" => zeros }]) })
    usage = TLRuby::LLM::Usage.new
    usage.input = 10

    assert_nil found.model("lab", "unsaid").cost_of(usage)
    assert_equal 0, found.model("lab", "zeros").cost_of(usage).fetch(:total)
  end

  # A file records 0 for a price that was not known too, as Pi's files do.
  def test_a_recorded_zero_counts_as_a_price_only_where_the_reply_was_free
    free, unpriced = %w[free unpriced].map do |model|
      entry = { "type" => "message", "message" => { "role" => "assistant", "provider" => "lab", "model" => model,
                                                    "usage" => { "input" => 10, "cost" => { "total" => 0 } } } }
      TLRuby::Usage.of_entries([entry]) { |provider, id, _usage| [provider, id] == %w[lab free] }
    end

    assert_equal [true, false, 10], [free.priced?, free.unpriced?, free.input]
    assert_equal [false, true, 10], [unpriced.priced?, unpriced.unpriced?, unpriced.input]
  end

  def test_an_id_a_new_provider_does_not_list_gets_safe_defaults_and_a_note
    found = catalog({ "lab" => provider([{ "id" => "big", "reasoning" => true, "contextWindow" => 1_000_000 }]) })
    other = found.model("lab", "other")

    assert_equal "openai-completions", other.api
    assert_equal "http://localhost:11434/v1", other.base_url
    assert_nil other.context_window
    assert_equal 16_384, other.max_tokens
    assert_equal ["off"], other.thinking_levels
    assert_equal "tlruby knows nothing of lab/other: it takes it to read text only and not to think, asks for at " \
                 "most 16384 tokens, and does not know its context window or its price. " \
                 "~/.tlruby/agent/models.json can describe it.", other.note
  end

  def test_a_new_provider_without_models_can_still_be_asked
    found = catalog({ "lab" => { "baseUrl" => "http://x", "api" => "anthropic-messages" } })

    assert_empty found.models("lab")
    assert_equal "anthropic-messages", found.model("lab", "m").api
    assert_nil found.default_id("lab")
  end

  def test_a_way_of_asking_tlruby_does_not_speak_leaves_the_model_out_with_a_warning
    found = catalog({ "google" => provider([{ "id" => "g" }], api: "google-generative-ai") })

    assert_nil found.model("google", "g")
    assert_equal %w[anthropic openai], found.providers
    assert_equal ["providers.google.models[0]: tlruby does not speak google-generative-ai, so the model is left out",
                  "providers.google has no model tlruby can ask and lacks a baseUrl or an api tlruby speaks, " \
                  "so it is left out"],
                 found.notices
  end

  def test_an_image_or_classifier_model_is_left_out_with_a_warning
    found = catalog({ "lab" => provider([{ "id" => "a" }, { "id" => "b", "type" => "image" }]) })

    assert_equal ["a"], found.models("lab").map(&:id)
    assert_equal ["providers.lab.models[1]: tlruby only asks chat models, so the model is left out"], found.notices
  end

  def test_a_field_that_is_not_read_yet_is_named_in_a_warning
    override = { "gpt-5.4" => { "samplingParams" => {} } }
    found = catalog({ "openai" => { "models" => [{ "id" => "a", "headers" => {} }], "modelOverrides" => override } })

    assert_equal ["providers.openai.modelOverrides.gpt-5.4.samplingParams is not supported yet, so it is ignored",
                  "providers.openai.models[0].headers is not supported yet, so it is ignored"], found.notices
  end

  def test_a_wrong_value_names_the_field_it_is_in
    {
      { "lab" => 3 } => "providers.lab must be a JSON object",
      { "lab" => provider("x") } => "providers.lab.models must be a list",
      { "lab" => provider([3]) } => "providers.lab.models[0] must be a JSON object",
      { "lab" => provider([{}]) } => "providers.lab.models[0].id must be a non-empty string",
      { "lab" => provider([{ "id" => "a\nb" }]) } => "providers.lab.models[0].id must not hold control characters",
      { "lab" => provider([{ "id" => "a", "contextWindow" => 0 }]) } =>
        "providers.lab.models[0].contextWindow must be a positive whole number",
      { "lab" => provider([{ "id" => "a", "maxTokens" => "1" }]) } =>
        "providers.lab.models[0].maxTokens must be a positive whole number",
      { "lab" => provider([{ "id" => "a", "input" => ["audio"] }]) } =>
        "providers.lab.models[0].input must be a list of text and image",
      { "lab" => provider([{ "id" => "a", "reasoning" => "yes" }]) } =>
        "providers.lab.models[0].reasoning must be true or false",
      { "lab" => provider([{ "id" => "a", "thinkingLevelMap" => { "low" => 1 } }]) } =>
        "providers.lab.models[0].thinkingLevelMap.low must be a string or null",
      { "lab" => provider([{ "id" => "a", "cost" => { "input" => 1 } }]) } =>
        "providers.lab.models[0].cost.output must be a number",
      { "openai" => { "modelOverrides" => { "gpt-5.4" => { "cost" => { "tiers" => [{}] } } } } } =>
        "providers.openai.modelOverrides.gpt-5.4.cost.tiers[0].inputTokensAbove must be a number",
      { "openai" => { "modelOverrides" => [] } } => "providers.openai.modelOverrides must be a JSON object",
      { "openai" => { "compat" => true } } => "providers.openai.compat must be a JSON object",
      { "openai" => { "baseUrl" => "" } } => "providers.openai.baseUrl must be a non-empty string"
    }.each do |providers, message|
      assert_equal message, invalid(providers)
    end
  end

  def test_the_catalog_does_not_change_what_it_was_given_or_what_it_answers
    entry = { "compat" => { "a" => 1 }, "modelOverrides" => { "gpt-5.4" => { "name" => "x" } } }
    before = Marshal.load(Marshal.dump(entry))
    found = catalog({ "openai" => entry })

    assert_equal before, entry
    assert_predicate found.model("openai", "gpt-5.4").compat, :frozen?
    assert_predicate found.model("openai", "gpt-5.4").input, :frozen?
    assert_predicate found.model("openai", "gpt-5.4").thinking_levels, :frozen?
  end

  # --- the catalog as the program uses it ---

  def agent_dir(home) = File.join(home, ".tlruby", "agent").tap { FileUtils.mkdir_p(_1, mode: 0o700) }

  def with_models_json(models, env = {})
    Dir.mktmpdir("tlruby-models") do |home|
      File.write(File.join(agent_dir(home), "models.json"), JSON.generate(models), perm: 0o600)
      yield home, -> { TLRuby::Config.load(home: home, cwd: home, env: env, project: false) }
    end
  end

  def lab(url = "http://localhost:1/v1", **entry)
    { "providers" => { "lab" => { "baseUrl" => url, "api" => "openai-completions", "apiKey" => "lab-key",
                                  "models" => [{ "id" => "local" }] }.merge(entry.transform_keys(&:to_s)) } }
  end

  def test_the_settings_load_the_catalog_of_models_json
    with_models_json(lab) do |_home, load|
      config = load.call
      found = config.catalog.model("lab", "local")

      assert_nil found.note
      assert config.key?("lab")
      connection = config.connection("lab", model: found)
      assert_equal ["openai-completions", "http://localhost:1/v1", "lab-key"],
                   [connection.api, connection.base_url, connection.key]
      refute_predicate connection, :official?
    end
  end

  def test_a_model_of_an_added_provider_is_asked_over_its_own_protocol
    models = lab(models: [{ "id" => "local" }, { "id" => "newer", "api" => "openai-responses" }])
    with_models_json(models) do |_home, load|
      config = load.call

      assert_equal "openai-responses", config.connection("lab", model: config.catalog.model("lab", "newer")).api
    end
  end

  def test_asking_whether_there_is_a_key_runs_no_command
    with_models_json(lab(apiKey: "!touch ran; echo key")) do |home, load|
      assert load.call.key?("lab")
      refute_path_exists File.join(home, "ran")
    end
  end

  def test_a_models_json_that_cannot_be_used_stops_the_run_and_names_its_path
    with_models_json(lab(models: [{ "name" => "no id" }])) do |home, load|
      error = assert_raises(TLRuby::Config::Invalid) { load.call }

      assert_includes error.message, File.join(home, ".tlruby", "agent", "models.json")
      assert_includes error.message, "providers.lab"
    end
  end

  def test_a_built_in_provider_keeps_to_its_own_protocols
    with_models_json({ "providers" => { "anthropic" => { "api" => "openai-responses" } } }) do |_home, load|
      error = assert_raises(TLRuby::Config::Invalid) { load.call }

      assert_match(/anthropic\.api must be anthropic-messages/, error.message)
    end
  end

  # Runs the command against the fake server, from a folder of its own, and
  # yields the body it sent and what it said.
  def asked(*args, models: nil)
    FakeLLM.run(text: "ok") do |url, server|
      with_models_json(models || { "providers" => {} }) do |home, _load|
        _out, err, status = FakeLLM.tlruby(url, *args, home: home, chdir: home)

        assert_equal 0, status.exitstatus, err
        yield server.requests.fetch(0).json, err
      end
    end
  end

  def completion(*pieces)
    FakeLLM.completion([FakeLLM.chunk({ role: "assistant" }), *pieces.map { FakeLLM.chunk({ content: _1 }) },
                        FakeLLM.chunk(finish: "stop")])
  end

  def test_a_provider_of_models_json_is_asked_at_its_address_with_its_key
    FakeLLM.run(completion("네")) do |url, server|
      with_models_json(lab("#{url}/v1")) do |home, _load|
        out, err, status = FakeLLM.tlruby(url, "-p", "hi", "--model", "lab/local", home: home, chdir: home)

        assert_equal ["네\n", 0], [out, status.exitstatus], err
        request = server.requests.fetch(0)
        assert_equal ["local", "Bearer lab-key"], [request.json["model"], request.headers["authorization"]]
        session = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].fetch(0)
        assert_includes File.read(session), '"provider":"lab"'
      end
    end
  end

  def test_a_model_name_of_two_providers_is_refused
    models = lab(models: [{ "id" => "claude-opus-5-5" }])
    with_models_json(models) do |home, _load|
      _out, err, status = FakeLLM.tlruby("http://127.0.0.1:1", "-p", "hi", "--model", "claude-opus-5-5",
                                         home: home, chdir: home)

      assert_equal 1, status.exitstatus
      assert_match(%r{names a model of several providers: anthropic/claude-opus-5-5, lab/claude-opus-5-5}, err)
    end
  end

  def test_an_unlisted_model_is_named_as_such_and_keeps_the_rules_of_its_name
    asked("-p", "hi", "--model", "claude-sonnet-4-5", "--thinking", "low") do |sent, err|
      assert_includes err, "tlruby knows nothing of anthropic/claude-sonnet-4-5"
      assert_equal "enabled", sent.dig("thinking", "type")
    end
  end

  def test_the_request_asks_for_no_more_than_the_model_gives
    asked("-p", "hi") do |sent, _err|
      expected = TLRuby::Models::Catalog.new.model("anthropic", "claude-opus-5-5").max_tokens
      assert_equal expected, sent["max_tokens"]
    end
  end

  def test_a_token_budget_stays_below_the_output_limit
    models = { "providers" => { "anthropic" => { "models" => [{ "id" => "small", "reasoning" => true,
                                                                "maxTokens" => 4000 }] } } }
    asked("-p", "hi", "--model", "anthropic/small", "--thinking", "high", models: models) do |sent, _err|
      assert_equal 4000, sent["max_tokens"]
      assert_operator sent.dig("thinking", "budget_tokens"), :<, sent["max_tokens"]
    end
  end

  def test_the_cost_of_a_reply_is_kept_with_it
    FakeLLM.run(text: "ok") do |url, _server|
      Dir.mktmpdir("tlruby-cost") do |home|
        _out, err, status = FakeLLM.tlruby(url, "-p", "hi", home: home, chdir: home)

        assert_equal 0, status.exitstatus, err
        session = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].fetch(0)
        usage = File.foreach(session).map { JSON.parse(_1) }.filter_map { _1.dig("message", "usage") }.fetch(0)
        price = TLRuby::Models::Catalog.new.model("anthropic", "claude-opus-5-5")
        spent = Struct.new(:input, :output, :cache_read, :cache_write, :cache_write_1h).new(12, 5, 0, 0, nil)
        assert_in_delta price.cost_of(spent)[:total], usage.dig("cost", "total"), 1e-12
        assert_operator usage.dig("cost", "total"), :>, 0
      end
    end
  end

  def test_the_status_line_shows_what_the_replies_cost_also_those_of_a_session_file
    usage = TLRuby::LLM::Usage.new
    usage.input = 10
    usage.cost = { input: 0.1, output: 0.0234, cacheRead: 0, cacheWrite: 0, total: 0.1234 }
    status = TLRuby::TUI::StatusLine.new(cwd: "/tmp/project", model: "claude-opus-5-5", thinking: "high")
    status.add(usage)
    reply = TLRuby::LLM::AssistantMessage.new(model: "claude-opus-5-5", content: [TLRuby::LLM::Text.new("ok")],
                                              stop_reason: "stop")
    reply.usage.cost = usage.cost
    entry = JSON.parse(JSON.generate({ "type" => "message", "id" => "a", "message" => reply.to_h }))
    restored = TLRuby::Session::Entry.context([entry]).first.fetch(0)
    status.add(restored.usage)

    assert_includes status.line(80).spans.map(&:content).join, "$0.247"
    assert_in_delta 0.1234, TLRuby::Usage.of_entries([entry]).cost, 1e-12
  end

  def test_every_compat_field_that_is_not_applied_is_named
    compat = { "forceAdaptiveThinking" => true, "supportsStrictMode" => true }
    found = catalog({ "openai" => { "compat" => compat,
                                    "models" => [{ "id" => "a", "compat" => { "supportsDeveloperRole" => false } }],
                                    "modelOverrides" => { "gpt-5.4" => { "compat" => { "maxTokensField" => "x" } } } } })
    said = found.notices.join("\n")

    %w[providers.openai.compat.supportsStrictMode providers.openai.models[0].compat.supportsDeveloperRole
       providers.openai.modelOverrides.gpt-5.4.compat.maxTokensField].each do |field|
      assert_includes said, "#{field} is not supported yet, so it is ignored"
    end
    refute_includes said, "forceAdaptiveThinking"
    assert_equal 3, found.notices.size
  end

  def test_an_api_key_of_the_command_line_is_for_the_provider_the_run_started_with
    with_models_json(lab) do |home, load|
      args = TLRuby::CLI::Args.parse(["--api-key", "from-the-line", "--model", "claude-opus-5-5"])
      choice = TLRuby::CLI::Choice.new(args, config: load.call, cwd: home, tools: [], warnings: StringIO.new)

      choice.model(nil)

      assert_equal "from-the-line", choice.connection("anthropic").key
      assert_equal "lab-key", choice.connection("lab").key
    end
  end
end

# A key that a command gives, as a locked password store does not.
class KeyCommandScreenTest < Minitest::Test
  include TUISession

  # Runs the screen with a key command that logs each time it is asked and
  # gives the key once the file "key" is there.
  def with_key_command(*args, replies: [], command: "echo run >> runs; cat key")
    Dir.mktmpdir("tlruby-key-command") do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      auth = File.join(home, ".tlruby", "agent", "auth.json")
      FileUtils.mkdir_p(File.dirname(auth), mode: 0o700)
      File.write(auth, JSON.generate("anthropic" => { "type" => "api_key", "key" => "!#{command}" }), perm: 0o600)
      with_screen(*replies, args: args, env: { "ANTHROPIC_API_KEY" => nil }, home: home, project: project,
                            rows: 40, cols: 120) do |screen, server|
        ready(screen)
        yield screen, server, home
      end
    end
  end

  def runs(home) = File.exist?(File.join(home, "runs")) ? File.readlines(File.join(home, "runs")).size : 0

  def asked(screen, home, times)
    screen.wait_until("the key command was not asked #{times} times") { runs(home) >= times }
    assert_equal times, runs(home)
  end

  def unlock(home) = File.write(File.join(home, "key"), "from-the-store\n")

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def test_a_key_command_that_failed_is_asked_again_with_the_next_message_and_never_by_itself
    with_key_command(replies: [says("first-answer"), says("second-answer")]) do |screen, server, home|
      asked(screen, home, 1)
      ask(screen, "hello")
      asked(screen, home, 2)
      input_shows(screen, "hello")
      sleep 0.5
      assert_equal 2, runs(home), "the key command was run with no message sent"
      assert_empty server.requests

      unlock(home)
      screen.key(:enter)
      answered(screen, "first-answer")
      ask(screen, "more")
      answered(screen, "second-answer")

      assert_equal 3, runs(home), "a key that was had is kept"
      assert_equal(%w[from-the-store] * 2, server.requests.map { |request| request.headers["x-api-key"] })
      quit(screen)
    end
  end

  def test_a_message_given_at_the_start_asks_the_key_command_once
    with_key_command("hello") do |screen, _server, home|
      input_shows(screen, "hello")
      assert_equal 1, runs(home)
      screen.key(:enter)
      asked(screen, home, 2)
      quit(screen)
    end
  end

  # The first Enter takes the suggested model, the second sends the line.
  def choose(screen)
    ask(screen, "/model claude-opus-5-5")
    input_shows(screen, "anthropic/claude-opus-5-5")
    screen.key(:enter)
  end

  def test_choosing_the_model_again_asks_the_key_command_again
    with_key_command(replies: [says("chosen-answer")]) do |screen, server, home|
      choose(screen)
      asked(screen, home, 2)
      unlock(home)
      choose(screen)
      asked(screen, home, 3)
      ask(screen, "hello")
      answered(screen, "chosen-answer")

      assert_equal 3, runs(home)
      assert_equal "from-the-store", server.requests.last.headers["x-api-key"]
      quit(screen)
    end
  end
end
