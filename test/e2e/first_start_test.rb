# frozen_string_literal: true

require "test_helper"
require "json"
require "support/session_files"
require "support/tui_session"

# The first start of tlruby: without a key, with a key of another provider than
# the default one, and with a model name of a provider it does not know.
class FirstStartTest < Minitest::Test
  include TUISession
  include SessionFiles

  NO_KEY = "No API key for anthropic yet."
  GUIDE = File.expand_path("../../docs/guide/first-start.md", __dir__)

  # A home and a project of this test's own, and the server. No key is in the
  # environment unless +env+ brings one.
  def with_world(*replies, env: {})
    ScreenFolder.make do |base|
      home = File.join(base, "home")
      project = File.join(base, "project")
      FileUtils.mkdir_p([home, project, File.join(project, ".git")])
      FakeLLM.run(*(replies.empty? ? [says("ok")] : replies)) do |url, server|
        settings = { "TERM" => "xterm-256color", "VISUAL" => nil, "EDITOR" => nil, "ANTHROPIC_API_KEY" => nil }
        yield World.new(home, project, url, server, FakeLLM.environment(url, home, settings.merge(env)))
      end
    end
  end

  World = Struct.new(:home, :project, :url, :server, :env) do
    def write(name, content, mode: 0o600)
      path = File.join(home, ".tlruby", "agent", name)
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      File.write(path, content.is_a?(String) ? content : JSON.generate(content), perm: mode)
      File.chmod(mode, path)
      path
    end

    # A provider of the user's own that talks to the test's server.
    def provider(id, key) = { baseUrl: url, api: "openai-completions", apiKey: key, models: [{ id: id }] }
  end

  def screen_of(world, *args)
    PTYScreen.run([FakeLLM::EXE, *args], env: world.env, chdir: world.project) do |screen|
      ready(screen)
      yield screen
    end
  end

  # What the screen says, with the lines it was cut into joined again.
  def flat(screen) = screen.text.gsub(/\s+/, " ")

  def told(screen, text) = screen.wait_until("#{text.inspect} was not said") { flat(screen).include?(text) }

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def answer(*pieces) = FakeLLM.completion(FakeLLM.completion_text(*pieces))

  # --- no key

  def test_without_a_key_the_screen_opens_and_says_how_to_give_one
    with_world do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)

        ["ANTHROPIC_API_KEY", "auth.json", "models.json", "docs/guide/first-start.md"].each do |way|
          told(screen, way)
        end
        quit(screen)
      end
      assert_empty world.server.requests
    end
  end

  def test_a_message_without_a_key_stays_in_the_box_and_nothing_is_recorded
    with_world do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        ask(screen, "hello without a key")

        # The notice may be drawn a frame before the box has its text back.
        screen.wait_until("the hint was not said again, or the box did not keep the message") do
          flat(screen).scan(NO_KEY).size == 2 && screen.input_lines == ["hello without a key"]
        end
        quit(screen)
      end
      assert_empty world.server.requests
      session_files(world.home).each { |file| refute_includes File.read(file), "hello without a key" }
    end
  end

  def test_what_needs_no_model_works_without_a_key
    with_world do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        ask(screen, "!echo shell-still-works")
        screen.wait_for(/^ *shell-still-works/)
        ask(screen, "/model")
        told(screen, "No model to choose.")
        screen.type("\x10")
        screen.wait_until("ctrl+p said nothing") { flat(screen).scan("No model to choose.").size == 2 }
        ask(screen, "/resume")
        screen.wait_for("Resume session", "no list of sessions")
        screen.key(:esc)
        screen.wait_gone("Resume session")
        ask(screen, "/theme")
        screen.wait_for("For a light background", "no list of themes")
        screen.key(:esc)
        screen.wait_gone("For a light background")
        ask(screen, "/skills")
        screen.wait_for("characters in every prompt", "the window of skills did not open")
        screen.key(:esc)
        screen.wait_gone("characters in every prompt")
        screen.type("?")
        screen.wait_for("undo", "no list of keys")
        close_window(screen)
        ask(screen, "/quit")
        assert_equal 0, left(screen)
      end
      assert_empty world.server.requests
    end
  end

  def test_compact_without_a_key_says_so_and_asks_nothing
    with_world do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        ask(screen, "/compact")

        screen.wait_until("the hint was not said again") { flat(screen).scan(NO_KEY).size == 2 }
        quit(screen)
      end
      assert_empty world.server.requests
    end
  end

  def test_a_message_of_the_command_line_without_a_key_goes_into_the_box
    with_world do |world|
      screen_of(world, "said on the command line") do |screen|
        told(screen, NO_KEY)
        input_shows(screen, "said on the command line")
        quit(screen)
      end
      assert_empty world.server.requests
    end
  end

  def test_a_key_saved_while_it_runs_is_found_when_the_message_is_sent
    with_world do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        ask(screen, "hi late")
        screen.wait_until("the message did not stay") { screen.input_lines == ["hi late"] }
        world.write("auth.json", { anthropic: { type: "api_key", key: "sk-saved-late" } })
        screen.key(:enter)

        answered(screen, "ok")
        quit(screen)
      end
      assert_equal "sk-saved-late", world.server.requests.first.headers["x-api-key"]
    end
  end

  def test_a_folded_paste_sent_without_a_key_stays_folded_and_goes_out_whole_later
    text = (1..11).map { |number| "line #{number}" }.join("\n")
    with_world do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        screen.type("see \e[200~#{text}\e[201~")
        screen.wait_until("the paste was not folded") { screen.input_lines == ["see [paste #1 +11 lines]"] }
        screen.key(:enter)
        screen.wait_until("the hint was not said again") { flat(screen).scan(NO_KEY).size == 2 }
        screen.wait_until("the message did not stay") { screen.input_lines == ["see [paste #1 +11 lines]"] }
        world.write("auth.json", { anthropic: { type: "api_key", key: "sk-after-paste" } })
        screen.key(:enter)

        answered(screen, "ok")
        quit(screen)
      end
      said = world.server.requests.first.json.fetch("messages").last.fetch("content")
      assert_equal "see #{text}", said.filter_map { |block| block["text"] }.join
    end
  end

  def test_a_broken_file_of_keys_is_said_and_the_message_stays
    with_world do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        world.write("auth.json", "{")
        ask(screen, "hi broken")

        told(screen, "not valid JSON")
        screen.wait_until("the message did not stay") { screen.input_lines == ["hi broken"] }
        world.write("auth.json", { anthropic: { type: "api_key", key: "sk-mended" } })
        screen.key(:enter)
        answered(screen, "ok")
        quit(screen)
      end
      assert_equal "sk-mended", world.server.requests.first.headers["x-api-key"]
    end
  end

  def test_a_key_command_that_gave_nothing_is_run_again_with_each_message_until_it_gives_a_key
    with_world do |world|
      runs = File.join(world.home, "runs")
      command = ->(then_do) { { anthropic: { type: "api_key", key: "!echo run >> '#{runs}'; #{then_do}" } } }
      world.write("auth.json", command.call("true"))
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        ask(screen, "locked")
        screen.wait_until("the hint was not said again") { flat(screen).scan(NO_KEY).size == 2 }
        screen.key(:enter)
        screen.wait_until("the hint was not said a third time") { flat(screen).scan(NO_KEY).size == 3 }

        assert_equal 3, File.readlines(runs).size, "once at the start and once for each message sent"
        world.write("auth.json", command.call("echo sk-unlocked"))
        screen.key(:enter)
        answered(screen, "ok")
        ask(screen, "again")
        screen.wait_until("no second answer") { world.server.requests.size == 2 }
        assert_equal 4, File.readlines(runs).size, "a key that was had is kept"
        quit(screen)
      end
      assert_equal "sk-unlocked", world.server.requests.first.headers["x-api-key"]
    end
  end

  def test_model_lists_the_models_of_a_key_saved_while_it_runs
    with_world do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        world.write("models.json", { providers: { mine: world.provider("small", "sk-mine") } })
        ask(screen, "/model")

        screen.wait_for("Select model", "no list of models")
        screen.wait_for(/small\s+mine/, "the new model is not listed")
        screen.key(:esc)
        screen.wait_gone("Select model")
        quit(screen)
      end
      assert_empty world.server.requests
    end
  end

  # --- a key of another provider than the default one

  def test_the_one_provider_with_a_key_is_used_when_no_model_was_chosen
    with_world(answer("mine-answers")) do |world|
      world.write("models.json", { providers: { mine: world.provider("small", "sk-mine") } })
      screen_of(world) do |screen|
        told(screen, "anthropic has no API key, so mine/small is used.")
        refute_includes flat(screen), NO_KEY
        ask(screen, "hi")
        answered(screen, "mine-answers")
        quit(screen)
      end
      request = world.server.requests.first
      assert_equal ["Bearer sk-mine", "small"], [request.headers["authorization"], request.json["model"]]
    end
  end

  def test_a_provider_added_while_it_runs_takes_the_message
    with_world(answer("added-answers")) do |world|
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        ask(screen, "hi")
        screen.wait_until("the message did not stay") { screen.input_lines == ["hi"] }
        world.write("models.json", { providers: { mine: world.provider("small", "sk-added") } })
        screen.key(:enter)

        told(screen, "anthropic has no API key, so mine/small is used.")
        answered(screen, "added-answers")
        quit(screen)
      end
      assert_equal "Bearer sk-added", world.server.requests.first.headers["authorization"]
    end
  end

  def test_several_providers_with_a_key_are_asked_about_with_the_list_of_models
    with_world(answer("chosen-answers")) do |world|
      world.write("models.json", { providers: { mine: world.provider("small", "sk-mine"),
                                                yours: world.provider("large", "sk-yours") } })
      screen_of(world, "from the command line") do |screen|
        screen.wait_for("Select model", "no list of models")
        told(screen, "Choose a model of a provider that has one.")
        assert_empty world.server.requests
        screen.key(:enter)

        answered(screen, "chosen-answers")
        quit(screen)
      end
      request = world.server.requests.first
      assert_equal ["Bearer sk-mine", "small"], [request.headers["authorization"], request.json["model"]]
    end
  end

  def test_the_list_of_models_left_with_esc_keeps_the_message
    with_world do |world|
      world.write("models.json", { providers: { mine: world.provider("small", "sk-mine"),
                                                yours: world.provider("large", "sk-yours") } })
      screen_of(world, "kept words") do |screen|
        screen.wait_for("Select model", "no list of models")
        screen.key(:esc)
        screen.wait_gone("Select model")

        input_shows(screen, "kept words")
        told(screen, NO_KEY)
        quit(screen)
      end
      assert_empty world.server.requests
    end
  end

  def test_a_model_chosen_in_the_settings_is_not_replaced
    with_world do |world|
      world.write("settings.json", { defaultProvider: "anthropic" })
      world.write("models.json", { providers: { mine: world.provider("small", "sk-mine") } })
      screen_of(world) do |screen|
        told(screen, NO_KEY)
        ask(screen, "hi")
        screen.wait_until("the message did not stay") { screen.input_lines == ["hi"] }
        refute_includes flat(screen), "is used"
        quit(screen)
      end
      assert_empty world.server.requests
    end
  end

  def test_going_on_with_a_session_without_a_key_warns_of_nothing_it_cannot_use
    with_world(env: { "ANTHROPIC_API_KEY" => "test-key" }) do |world|
      out, err, status = FakeLLM.tlruby(world.url, "-p", "first", home: world.home, chdir: world.project)
      assert_equal ["ok\n", 0], [out, status.exitstatus], err
      world.env.delete("ANTHROPIC_API_KEY")
      world.env["ANTHROPIC_API_KEY"] = nil
      screen_of(world, "--continue") do |screen|
        told(screen, NO_KEY)
        refute_includes flat(screen), "cannot use"
        quit(screen)
      end
    end
  end

  # --- print, JSON mode and names of no known provider

  def cli(world, *args)
    out, err, status = FakeLLM.tlruby(world.url, *args, home: world.home, chdir: world.project,
                                                        env: { "ANTHROPIC_API_KEY" => nil })
    [out, err, status.exitstatus]
  end

  def test_print_and_json_mode_end_with_the_error_they_ended_with
    with_world do |world|
      world.write("models.json", { providers: { mine: world.provider("small", "sk-mine") } })

      [["-p"], ["--mode", "json"]].each do |mode|
        out, err, status = cli(world, *mode, "hi")

        assert_equal ["", 1], [out, status]
        assert err.start_with?("No API key for provider: anthropic. Set ANTHROPIC_API_KEY"), err
      end
      assert_empty world.server.requests
    end
  end

  def test_a_provider_that_is_not_known_is_named_with_those_that_are_and_how_to_add_one
    with_world do |world|
      world.write("models.json", { providers: { mine: world.provider("small", "sk-mine") } })

      _, err, status = cli(world, "-p", "hi", "--model", "openrouter/openai/gpt-5.4-mini")

      assert_equal 1, status
      ["Unknown provider \"openrouter\"", "anthropic, openai and mine", "~/.tlruby/agent/models.json",
       "docs/guide/models.md", "--provider"].each { |part| assert_includes err, part }
      refute_includes err, "Cannot tell"
    end
  end

  def test_a_name_without_a_provider_is_still_asked_to_name_one
    with_world do |world|
      _, err, status = cli(world, "-p", "hi", "--model", "llama3")

      assert_equal 1, status
      assert_includes err, "Cannot tell which provider serves \"llama3\""
    end
  end

  # --- the guide

  def test_the_guide_of_the_first_start_is_linked_and_its_example_works
    assert_includes File.read(File.expand_path("../../README.md", __dir__)), "](docs/guide/first-start.md"
    examples = File.read(GUIDE).scan(/^```json\n(.*?)^```/m).map { |found| JSON.parse(found.first) }
    models = examples.find { |example| example.key?("providers") }
    settings = examples.find { |example| example.key?("defaultProvider") }
    provider = models.fetch("providers").fetch(settings.fetch("defaultProvider"))
    assert provider.fetch("apiKey").start_with?("!"), "the example does not ask a password store"

    with_world(answer("guide-answers")) do |world|
      provider.merge!("baseUrl" => world.url, "apiKey" => "!echo sk-from-the-store")
      world.write("models.json", models)
      world.write("settings.json", settings)

      out, err, status = cli(world, "-p", "hi")

      assert_equal ["guide-answers\n", 0], [out, status], err
      request = world.server.requests.first
      assert_equal ["Bearer sk-from-the-store", settings.fetch("defaultModel")],
                   [request.headers["authorization"], request.json["model"]]
    end
  end
end
