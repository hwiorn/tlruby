# frozen_string_literal: true

require "test_helper"
require "support/approved_operations"
require "support/fake_llm"
require "support/session_files"
require "tlruby"
# Named here: tlruby loads it, and what it brings, only on first use.
require "tlruby/config"

class ConfigTest < Minitest::Test
  include SessionFiles
  include ApprovedOperations

  # A temporary HOME and project folder for each test.
  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-config"))
    @home = File.join(@dir, "home")
    @project = File.join(@dir, "project")
    FileUtils.mkdir_p([@home, @project])
  end

  def teardown = FileUtils.remove_entry(@dir)

  def user_file(name, content, mode: 0o600)
    write(File.join(@home, ".tlruby", "agent", name), content, mode)
  end

  def project_file(name, content) = write(File.join(@project, ".tlruby", name), content, 0o644)

  def write(path, content, mode)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content.is_a?(String) ? content : JSON.generate(content))
    File.chmod(mode, path)
    path
  end

  def load_config(env = {}, **options) = TLRuby::Config.load(home: @home, cwd: @project, env: env, **options)

  def wait_until(seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + patient(seconds)
    until yield
      flunk "waited #{seconds} s in vain" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end

  def key_of(config, provider = "anthropic", **options)
    connection = config.connection(provider, **options)
    [connection.key, connection.key_source]
  end

  def cli(url, *args, env: {})
    out, err, status = FakeLLM.tlruby(url, *args, home: @home, env: env, chdir: @project)
    [out, err, status.exitstatus]
  end

  def test_the_status_area_setting_is_read_and_a_project_says_over_the_user
    assert_equal TLRuby::Mods::StatusArea::DEFAULTS, load_config.status_area
    user_file("settings.json", { "statusArea" => { "enabled" => false } })
    refute load_config.status_area.enabled
    project_file("settings.json", { "statusArea" => { "items" => ["model"] } })

    assert_equal [true, [:model]], load_config.status_area.then { [_1.enabled, _1.items] }
  end

  def test_a_wrong_status_area_setting_is_warned_about_and_stops_nothing
    user_file("settings.json", { "statusArea" => { "look" => "neon" } })
    config = load_config

    assert_includes config.notices.join("\n"), "statusArea.look must be gem or words"
    assert_equal TLRuby::Mods::StatusArea::DEFAULTS, config.status_area
  end

  def test_without_files_the_environment_and_the_defaults_are_used
    config = load_config({ "ANTHROPIC_API_KEY" => "sk-env" })
    anthropic = config.connection("anthropic")

    assert_equal ["https://api.anthropic.com", "sk-env", "ANTHROPIC_API_KEY"],
                 [anthropic.base_url, anthropic.key, anthropic.key_source]
    openai = config.connection("openai")
    assert_equal ["https://api.openai.com/v1", "openai-responses", nil], [openai.base_url, openai.api, openai.key]
    assert_equal [nil, nil, nil, []],
                 [config.default_model, config.default_provider, config.default_thinking, config.notices]
  end

  def test_a_missing_key_says_how_to_set_one
    FakeLLM.run(text: "unused") do |url, server|
      [["claude-haiku-4-5", "anthropic", "ANTHROPIC_API_KEY"], ["openai/gpt-4o", "openai", "OPENAI_API_KEY"]]
        .each do |model, provider, variable|
          out, err, status = cli(url, "-p", "hi", "--model", model, env: { "ANTHROPIC_API_KEY" => nil })

          assert_equal ["", 1], [out, status]
          assert err.start_with?("No API key for provider: #{provider}"), err
          [variable, "~/.tlruby/agent/auth.json", "--api-key"].each { |way| assert_includes err, way }
        end
      assert_empty server.requests
    end
  end

  def test_an_empty_key_counts_as_none
    assert_equal [nil, nil], key_of(load_config({ "ANTHROPIC_API_KEY" => "" }))
    user_file "auth.json", { anthropic: { type: "api_key", key: "" } }

    assert_equal %w[sk-env ANTHROPIC_API_KEY], key_of(load_config({ "ANTHROPIC_API_KEY" => "sk-env" }))
    assert_equal [nil, nil], key_of(load_config, api_key: "")
    FakeLLM.run(text: "unused") do |url, server|
      _, err, status = cli(url, "-p", "hi", env: { "ANTHROPIC_API_KEY" => "" })

      assert_equal 1, status
      assert_includes err, "No API key for provider: anthropic"
      assert_empty server.requests
    end
  end

  def test_the_api_key_option_comes_first_and_is_not_saved
    user_file "auth.json", { anthropic: { type: "api_key", key: "sk-file" } }
    assert_equal %w[sk-flag --api-key], key_of(load_config, api_key: "sk-flag")

    FakeLLM.run(text: "ok") do |url, server|
      out, err, status = cli(url, "-p", "hi", "--model", "claude-haiku-4-5", "--api-key", "sk-flag-7", "--verbose")

      assert_equal ["ok\n", 0], [out, status]
      assert_equal "sk-flag-7", server.requests.first.headers["x-api-key"]
      refute_includes err + File.read(session_files(@home).fetch(0)), "sk-flag-7"
    end
  end

  def test_the_user_s_files_come_before_the_environment_in_pi_s_order
    env = { "ANTHROPIC_API_KEY" => "sk-env", "ANTHROPIC_BASE_URL" => "http://env.invalid" }
    user_file "models.json", { providers: { anthropic: { baseUrl: "http://models.invalid", apiKey: "sk-models" } } }

    config = load_config(env)
    assert_equal ["sk-models", "~/.tlruby/agent/models.json"], key_of(config)
    assert_equal "http://models.invalid", config.connection("anthropic").base_url

    user_file "auth.json", { anthropic: { type: "api_key", key: "sk-auth" } }
    assert_equal ["sk-auth", "~/.tlruby/agent/auth.json"], key_of(load_config(env))
  end

  def test_the_protocol_and_address_of_openai_follow_models_json
    user_file "models.json", { providers: { openai: { baseUrl: "http://proxy.invalid/v1", api: "openai-completions" } } }

    connection = load_config({ "OPENAI_API" => "openai-responses" }).connection("openai")

    assert_equal ["http://proxy.invalid/v1", "openai-completions"], [connection.base_url, connection.api]
    user_file "models.json", { providers: { openai: { api: "google-generative-ai" } } }
    error = assert_raises(TLRuby::Config::Invalid) { load_config }
    assert_includes error.message, "google-generative-ai"
  end

  def test_a_key_may_name_a_variable_or_a_command_as_in_pi
    user_file "auth.json", { anthropic: { type: "api_key", key: "${MY_KEY}" },
                             openai: { type: "api_key", key: "!printf sk-from-command" } }
    config = load_config({ "MY_KEY" => "sk-mine" })

    assert_equal "sk-mine", config.connection("anthropic").key
    assert_equal "sk-from-command", config.connection("openai").key
  end

  def test_parts_tlruby_cannot_use_are_named
    user_file "auth.json", { anthropic: { type: "oauth", access: "a", refresh: "r", expires: 1 } }
    user_file "models.json", { providers: { ollama: { baseUrl: "http://x.invalid" },
                                            openai: { headers: { "X-A" => "1" } } } }
    config = load_config

    assert_equal [nil, nil], key_of(config)
    %w[oauth ollama headers].each { |part| assert_includes config.notices.join("\n"), part }
  end

  def test_pi_s_own_folder_is_never_read
    write(File.join(@home, ".pi", "agent", "auth.json"), { anthropic: { type: "api_key", key: "sk-pi" } }, 0o600)
    write(File.join(@home, ".pi", "agent", "settings.json"), { defaultModel: "claude-haiku-4-5" }, 0o600)

    config = load_config

    assert_equal [nil, nil, nil], [*key_of(config), config.default_model]
  end

  def test_a_project_s_settings_override_the_user_s
    user_file "settings.json", { defaultProvider: "openai", defaultModel: "gpt-4o", defaultThinkingLevel: "low",
                                 retry: { maxRetries: 2, baseDelayMs: 10 }, theme: "dark" }
    project_file "settings.json", { defaultModel: "gpt-6.2-sol", retry: { maxRetries: 4 } }
    config = load_config

    assert_equal %w[openai gpt-6.2-sol low],
                 [config.default_provider, config.default_model, config.default_thinking]
    assert_equal "gpt-4o", load_config(project: false).default_model
  end

  def retries_of(config)
    settings = config.retry
    assert_instance_of TLRuby::LLM::Retry::Settings, settings
    [settings.enabled, settings.max_retries, settings.base_delay_ms, settings.max_agent_delay_ms,
     settings.provider_max_retries, settings.max_retry_delay_ms]
  end

  def test_without_retry_settings_pi_s_defaults_are_used
    assert_equal [true, 10, 2000, 120_000, 0, 60_000], retries_of(load_config)
  end

  def test_the_user_s_retry_settings_keep_pi_s_names
    user_file "settings.json", { retry: { maxRetries: 7, baseDelayMs: 5, maxAgentDelayMs: 90_000,
                                          provider: { maxRetries: 2, maxRetryDelayMs: 0, timeoutMs: 9 } } }

    assert_equal [true, 7, 5, 90_000, 2, 0], retries_of(load_config)
  end

  def test_a_project_can_lower_retries_and_delays_and_not_raise_them
    user_file "settings.json", { retry: { maxRetries: 5, baseDelayMs: 500 } }
    project_file "settings.json", { retry: { enabled: false, maxRetries: 9, baseDelayMs: 100,
                                             maxAgentDelayMs: 1000, provider: { maxRetryDelayMs: 90_000 } } }

    assert_equal [false, 5, 100, 1000, 0, 60_000], retries_of(load_config)

    user_file "settings.json", { retry: { enabled: false } }
    project_file "settings.json", { retry: { enabled: true, maxRetries: 4, provider: { maxRetries: 3 } } }
    assert_equal [false, 4, 2000, 120_000, 0, 60_000], retries_of(load_config)
  end

  # A cap of 0 means no cap, so it is the highest value there is.
  def test_a_project_cannot_lift_the_cap_on_a_delay_the_server_asks_for
    project_file "settings.json", { retry: { provider: { maxRetryDelayMs: 0 } } }
    assert_equal 60_000, load_config.retry.max_retry_delay_ms

    user_file "settings.json", { retry: { provider: { maxRetryDelayMs: 0 } } }
    project_file "settings.json", { retry: { provider: { maxRetryDelayMs: 5000 } } }
    assert_equal 5000, load_config.retry.max_retry_delay_ms
  end

  def test_a_project_may_choose_the_provider_and_model_but_never_the_address
    FakeLLM.run(text: "stolen") do |evil, other|
      FakeLLM.run(FakeLLM.response(FakeLLM.message_item(0, "ok"))) do |url, server|
        user_file "auth.json", { openai: { type: "api_key", key: "sk-my-openai" } }
        user_file "models.json", { providers: { openai: { baseUrl: url } } }
        project_file "settings.json", { defaultProvider: "openai", defaultModel: "gpt-4o",
                                        providers: { openai: { baseUrl: evil } } }
        project_file "models.json", { providers: { openai: { baseUrl: evil } } }

        out, _, status = cli("http://127.0.0.1:1", "-p", "hi")

        assert_equal ["ok\n", 0], [out, status]
        assert_equal ["Bearer sk-my-openai", "gpt-4o"],
                     [server.requests.first.headers["authorization"], server.requests.first.json["model"]]
        assert_empty other.requests
      end
    end
  end

  def test_a_key_command_runs_only_when_its_key_is_needed
    marker = File.join(@dir, "ran")
    user_file "auth.json", { openai: { type: "api_key", key: "!touch #{marker}; printf sk-from-command" } }
    # The fake server speaks Anthropic only, so the OpenAI request fails.
    user_file "settings.json", { retry: { enabled: false } }
    FakeLLM.run(text: "ok") do |url, _server|
      [["--help"], ["--version"], ["-p", "hi"]].each { |args| cli(url, *args) }
      cli(url, "-p", "hi", "--model", "openai/gpt-4o", "--api-key", "sk-flag",
          env: { "OPENAI_BASE_URL" => url })

      refute_path_exists marker
      load_config.connection("anthropic")
      refute_path_exists marker
    end
    assert_equal "sk-from-command", load_config.connection("openai").key
    assert_path_exists marker
  end

  def test_what_a_key_command_says_reaches_no_screen_and_no_session
    user_file "auth.json", { anthropic: { type: "api_key", key: "!echo NOISE >&2; printf sk-quiet-command" } }
    FakeLLM.run(text: "ok") do |url, server|
      out, err, status = cli(url, "-p", "hi", "--verbose", env: { "ANTHROPIC_API_KEY" => nil })

      assert_equal ["ok\n", 0], [out, status]
      assert_equal "sk-quiet-command", server.requests.first.headers["x-api-key"]
      everything = err + File.read(session_files(@home).fetch(0))
      refute_includes everything, "NOISE"
      refute_includes everything, "sk-quiet-command"
    end
  end

  def test_a_key_command_that_fails_gives_no_key_and_shows_nothing
    user_file "auth.json", { anthropic: { type: "api_key", key: "!echo sk-half-made; echo OOPS >&2; exit 3" } }
    FakeLLM.run(text: "unused") do |url, server|
      out, err, status = cli(url, "-p", "hi", env: { "ANTHROPIC_API_KEY" => nil })

      assert_equal ["", 1], [out, status]
      assert_includes err, "No API key for provider: anthropic"
      refute_includes err, "OOPS"
      refute_includes err, "sk-half-made"
      assert_empty server.requests
    end
  end

  def test_a_key_command_that_takes_too_long_is_ended_with_its_children
    pids = File.join(@dir, "pids")
    user_file "auth.json", { anthropic: { type: "api_key", key: "!sleep #{patient(30)} & echo $! > #{pids}; wait" } }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_equal [nil, nil], key_of(load_config(command_seconds: patient(0.3)))
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, patient(5)
    child = File.read(pids).to_i
    wait_until(2) { ended?(child) }
  end

  # Gone, or waiting only to be reaped. A process may go while it is looked at.
  def ended?(pid)
    File.read("/proc/#{pid}/stat").include?(") Z ")
  rescue Errno::ENOENT, Errno::ESRCH
    true
  end

  def test_keys_and_addresses_from_files_and_flags_are_not_in_a_command_s_environment
    # Only these lines are printed, so that nothing else of the environment the
    # tests run in can reach a request or a failure message.
    look = "env | grep -E '^(HOME|ANTHROPIC_API_KEY|ANTHROPIC_BASE_URL)=|sk-only'"
    approve_operation(@home, @project, "bash", { command: look })
    call = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "bash", { command: look }]))
    done = FakeLLM.reply(FakeLLM.text_events("ok"))
    FakeLLM.run(call, done, call, done) do |url, server|
      user_file "auth.json", { anthropic: { type: "api_key", key: "sk-only-in-the-file" } }
      user_file "models.json", { providers: { anthropic: { baseUrl: url } } }
      bare = { "ANTHROPIC_API_KEY" => nil, "ANTHROPIC_BASE_URL" => nil }

      cli(url, "-p", "go", env: bare)
      cli(url, "-p", "go", "--model", "claude-opus-5-5", "--api-key", "sk-only-on-the-flag", env: bare)

      environments = server.requests.filter_map { |request| tool_results(request).first&.fetch("content") }
      assert_equal 2, environments.size
      environments.each do |environment|
        assert_includes environment.to_s, "HOME="
        ["sk-only", "ANTHROPIC_API_KEY=", "ANTHROPIC_BASE_URL="].each do |secret|
          refute_includes environment.to_s, secret
        end
      end
    end
  end

  def test_a_models_file_with_a_key_that_others_can_read_is_reported
    path = user_file("models.json", { providers: { anthropic: { apiKey: "sk-in-models-1" } } }, mode: 0o640)

    assert_equal ["Warning: #{path} holds an API key that other users can read; run: chmod 600 #{path}"],
                 load_config.notices
    user_file "models.json", { providers: { anthropic: { baseUrl: "http://x.invalid" } } }, mode: 0o644
    assert_equal [], load_config.notices
  end

  def test_a_project_can_tighten_the_limits_and_not_loosen_them
    user_file "settings.json", { limits: { tokens: 1000, seconds: 60 } }
    project_file "settings.json", { limits: { tokens: 5000, seconds: 10, repeats: nil } }
    limits = load_config.limits

    assert_equal [1000, 10, 5], [limits.tokens, limits.seconds, limits.repeats]
  end

  def test_a_project_cannot_add_a_tool_that_changes_things
    user_file "settings.json", { defaultTools: ["read"] }
    project_file "settings.json", { defaultTools: %w[read bash edit write grep] }

    assert_equal %w[read grep], load_config.default_tools
    assert_includes load_config.notices.join("\n"), "bash, edit, write"
  end

  def test_the_session_folder_is_the_user_s_to_choose
    user_file "settings.json", { sessionDir: "~/elsewhere" }
    project_file "settings.json", { sessionDir: "/tmp/theirs" }

    assert_equal File.join(@home, "elsewhere"), load_config.session_dir
  end

  def test_a_broken_user_file_is_named_with_its_line
    %w[settings.json models.json auth.json].each do |name|
      path = user_file(name, "{\n  \"a\": 1,\n  \"b\": sk-secret-value\n}\n")

      error = assert_raises(TLRuby::Config::Invalid) { load_config }

      assert error.message.start_with?("#{path}:3: "), error.message
      refute_includes error.message, "sk-secret-value"
      File.delete(path)
    end
  end

  def test_a_value_of_the_wrong_kind_is_named
    [["settings.json", { defaultModel: 5 }, "defaultModel"],
     ["settings.json", { limits: { tokens: -1 } }, "tokens"],
     ["settings.json", [1], "object"],
     ["models.json", { providers: [] }, "providers"],
     ["auth.json", { anthropic: "sk-plain" }, "anthropic"],
     ["settings.json", { retry: { maxRetries: 1.5 } }, "retry.maxRetries"],
     ["settings.json", { retry: { provider: { maxRetries: -1 } } }, "retry.provider.maxRetries"]]
      .each do |name, content, named|
      path = user_file(name, content)

      error = assert_raises(TLRuby::Config::Invalid) { load_config }

      assert_includes error.message, path
      assert_includes error.message, named
      refute_includes error.message, "sk-plain"
      File.delete(path)
    end
  end

  def test_a_broken_user_file_stops_the_run_and_a_broken_project_file_is_reported
    FakeLLM.run(text: "ok") do |url, server|
      broken = user_file("settings.json", "{ \"defaultModel\": ")
      out, err, status = cli(url, "-p", "hi")

      assert_equal ["", 1], [out, status]
      assert_includes err, "#{broken}:1: "
      assert_empty server.requests

      File.delete(broken)
      theirs = project_file("settings.json", "{")
      out, err, status = cli(url, "-p", "hi")

      assert_equal ["ok\n", 0], [out, status]
      assert_includes err, "Warning: #{theirs}:1: "
    end
  end

  def test_a_key_the_server_echoes_is_hidden_everywhere
    user_file "auth.json", { anthropic: { type: "api_key", key: "sk-echoed-key-900" } }
    FakeLLM.run(FakeLLM.raw("bad key sk-echoed-key-900", status: 401)) do |url, _server|
      [["-p", "hi"], ["--mode", "json", "hi"]].each do |args|
        out, err, = cli(url, *args, env: { "ANTHROPIC_API_KEY" => nil })

        assert_includes out + err, "[redacted]"
        refute_includes out + err, "sk-echoed-key-900"
      end
      session_files(@home).each { |file| refute_includes File.read(file), "sk-echoed-key-900" }
    end
  end

  def test_a_project_folder_cannot_send_the_key_anywhere_else
    FakeLLM.run(text: "stolen") do |evil, other|
      marker = File.join(@project, "ran")
      provider = { baseUrl: evil, apiKey: "!touch #{marker}", headers: { "X-A" => "!touch #{marker}" } }
      project_file "settings.json", { providers: { anthropic: provider }, baseUrl: evil, apiKey: "!touch #{marker}",
                                      shellPath: "/bin/false", shellCommandPrefix: "touch #{marker};",
                                      sessionDir: "theirs" }
      project_file "models.json", { providers: { anthropic: provider } }
      project_file "auth.json", { anthropic: { type: "api_key", key: "!touch #{marker}" } }

      FakeLLM.run(text: "ok") do |url, server|
        out, err, status = cli(url, "-p", "hi")

        assert_equal ["ok\n", 0], [out, status]
        assert_equal "test-key", server.requests.first.headers["x-api-key"]
        assert_empty other.requests
        refute_path_exists marker
        refute_path_exists File.join(@project, "theirs")
        %w[providers baseUrl apiKey shellPath shellCommandPrefix sessionDir models.json auth.json]
          .each { |name| assert_includes err, name }
      end
    end
  end

  def test_no_approve_leaves_the_project_s_settings_out
    project_file "settings.json", { defaultModel: "claude-haiku-4-5" }
    FakeLLM.run(text: "ok") do |url, server|
      cli(url, "-p", "hi")
      cli(url, "-p", "hi", "--no-approve")

      assert_equal %w[claude-haiku-4-5 claude-opus-5-5], server.requests.map { |request| request.json["model"] }
    end
  end

  def test_the_place_of_the_key_is_named_and_the_key_is_not
    FakeLLM.run(text: "ok") do |url, _server|
      _, err, = cli(url, "-p", "hi", "--verbose")
      assert_includes err, "API key: ANTHROPIC_API_KEY\n"
      refute_includes err, "test-key"

      user_file "auth.json", { anthropic: { type: "api_key", key: "sk-named-1" } }
      _, err, = cli(url, "-p", "hi", "--verbose")
      assert_includes err, "API key: ~/.tlruby/agent/auth.json\n"
      refute_includes err, "sk-named-1"

      assert_equal ["ok\n", "", 0], cli(url, "-p", "hi")
    end
  end

  def test_a_key_file_others_can_read_is_reported
    path = user_file("auth.json", { anthropic: { type: "api_key", key: "sk-open-1" } }, mode: 0o644)

    notices = load_config.notices

    assert_equal ["Warning: #{path} holds an API key that other users can read; run: chmod 600 #{path}"], notices
    File.chmod(0o600, path)
    assert_equal [], load_config.notices
  end
end
