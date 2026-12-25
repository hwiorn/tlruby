# frozen_string_literal: true

require "test_helper"
require "support/homes"
require "tlruby"
require "tlruby/cli/onboarding"

# REQ-PROFILE-2 and REQ-PI-1: what is asked before a conversation.
class OnboardingTest < Minitest::Test
  include Homes

  # Answers the questions in turn and keeps what was asked.
  class Answers
    attr_reader :headings, :offered

    def initialize(answers)
      @answers = answers
      @headings = []
      @offered = []
    end

    def yes?(heading) = answer(heading, nil)

    def choose(heading, choices) = answer(heading, choices.map(&:first))

    def several(heading, choices)
      marked = choices.select { it[2] }.map { it[1] }
      given = answer(heading, choices)
      given == :as_marked ? marked : given
    end

    def all_answered? = @answers.empty?

    private

    def answer(heading, choices)
      raise "asked once too often: #{heading}" if @answers.empty?

      @headings << heading
      @offered << choices
      @answers.shift
    end
  end

  def onboarding(*answers, screen: true)
    @answers = Answers.new(answers)
    asker = ->(_folder, &block) { block.call(@answers) } if screen
    TLRuby::CLI::Onboarding.new(home: @home, cwd: @cwd, env: {}, asker: asker)
  end

  def profile(name = nil) = TLRuby::Profile.select(home: @home, env: {}, option: name, cwd: @cwd)

  def folder(name) = File.join(@home, ".tlruby", "profiles", name)

  def default_folder = File.join(@home, ".tlruby", "agent")

  def a_pi_folder
    put(".pi/agent/settings.json", { "defaultModel" => "pi-model" })
    put(".pi/agent/auth.json", { "anthropic" => { "type" => "api_key", "key" => "sk-pi" } }, mode: 0o600)
  end

  def refused(&) = assert_raises(TLRuby::Profile::Refused, &).message

  def test_without_a_screen_a_missing_profile_is_refused_and_not_made
    message = refused { onboarding(screen: false).prepare(profile("work")) }

    assert_includes message, "only when it can ask"
    refute_path_exists folder("work")
  end

  def test_a_missing_profile_is_asked_about_and_made_empty
    lines = onboarding(true, :empty).prepare(profile("work"))

    assert_empty lines
    assert_empty Dir.children(folder("work"))
    assert_includes @answers.headings.first, 'There is no profile "work".'
    assert_includes @answers.headings.first, "Create it?"
    assert_predicate @answers, :all_answered?
  end

  def test_declining_makes_nothing
    message = refused { onboarding(false).prepare(profile("work")) }

    assert_equal "Profile work was not made.", message
    refute_path_exists folder("work")
  end

  def test_cancelling_the_start_or_the_parts_makes_nothing
    put(".tlruby/agent/settings.json", { "defaultModel" => "mine" })

    refused { onboarding(true, nil).prepare(profile("work")) }
    refused { onboarding(true, :default, nil).prepare(profile("work")) }

    refute_path_exists folder("work")
  end

  def test_the_sources_offered_are_the_ones_that_are_there
    onboarding(true, :empty).prepare(profile("work"))

    assert_equal ["nothing in it"], @answers.offered.last

    a_pi_folder
    put(".tlruby/agent/settings.json", {})
    onboarding(true, :empty).prepare(profile("play"))

    assert_equal ["nothing in it", "what the default profile has", "what Pi has"], @answers.offered.last
  end

  def test_a_new_profile_takes_the_marked_parts_from_the_default_profile
    put(".tlruby/agent/settings.json", { "defaultModel" => "mine" })
    put(".tlruby/agent/auth.json", { "anthropic" => { "type" => "api_key", "key" => "sk-mine" } }, mode: 0o600)

    lines = onboarding(true, :default, :as_marked).prepare(profile("work"))

    assert_equal({ "defaultModel" => "mine" }, json(".tlruby/profiles/work/settings.json"))
    refute_path_exists File.join(folder("work"), "auth.json")
    assert_includes lines.join("\n"), "settings.json"
    assert_equal [["settings", :settings, true], ["keys", :keys, false]], @answers.offered.last
  end

  def test_the_first_run_asks_once_and_imports_what_is_marked
    a_pi_folder

    lines = onboarding(true, %i[settings keys]).prepare(profile)

    assert_equal "pi-model", json(".tlruby/agent/settings.json")["defaultModel"]
    assert_equal "sk-pi", json(".tlruby/agent/auth.json").dig("anthropic", "key")
    assert_includes @answers.headings.first, "Import from Pi's folder ~/.pi/agent?"
    refute_includes lines.join, "sk-pi"
    assert_empty onboarding.prepare(profile)
  end

  def test_a_no_at_the_first_run_is_remembered
    a_pi_folder

    assert_empty onboarding(false).prepare(profile)
    assert_empty onboarding.prepare(profile)
    refute_path_exists File.join(default_folder, "settings.json")
  end

  def test_the_first_run_offers_sessions_apart_and_none_by_default
    a_pi_folder
    name = TLRuby::Profile.session_folder_name(@cwd)
    put(".pi/agent/sessions/#{name}/2026-12-01T10-00-00-000Z_s1.jsonl",
        "#{JSON.generate({ type: "session", version: 3, id: "s1", timestamp: "2026-12-01T10:00:00.000Z",
                           cwd: @cwd })}\n")

    onboarding(true, :as_marked, :none).prepare(profile)

    refute_path_exists File.join(default_folder, "sessions")
    assert_equal ["none", "this folder (1)", "all (1)"], @answers.offered.last
  end

  def test_nothing_is_asked_without_a_screen_or_for_a_named_profile
    a_pi_folder
    put(".tlruby/profiles/work/settings.json", {})

    assert_empty onboarding(screen: false).prepare(profile)
    assert_empty onboarding.prepare(profile("work"))
    refute_path_exists File.join(default_folder, "pi-import-asked")
  end

  def test_the_import_command_needs_a_terminal_and_a_pi_folder
    without_folder = assert_raises(TLRuby::FolderImport::Refused) { onboarding.import(profile) }

    assert_equal "There is no Pi folder to import from.", without_folder.message

    a_pi_folder
    without_screen = assert_raises(TLRuby::FolderImport::Refused) { onboarding(screen: false).import(profile) }

    assert_equal "--import-pi asks what to take, so it needs a terminal.", without_screen.message
  end

  def test_the_import_command_reports_and_stops_the_first_run_question
    a_pi_folder

    lines, complete = onboarding(%i[settings]).import(profile)

    assert complete
    assert_includes lines.join("\n"), "Imported: settings.json defaultModel"
    assert_empty onboarding.prepare(profile)
  end

  def test_cancelling_the_import_command_takes_nothing
    a_pi_folder

    lines, complete = onboarding(nil).import(profile)

    assert complete
    assert_equal ["Nothing was imported."], lines
    refute_path_exists File.join(default_folder, "settings.json")
  end

  def test_the_import_command_makes_a_missing_profile_from_pi
    a_pi_folder

    lines, complete = onboarding(true, %i[settings]).import(profile("work"))

    assert complete
    assert_equal "pi-model", json(".tlruby/profiles/work/settings.json")["defaultModel"]
    assert_includes lines.join("\n"), "settings.json"
  end

  def test_the_import_command_does_not_go_with_a_run_or_a_session
    ["-p", "--mode json", "--acp", "-c", "-r", "--session x", "--session-id x", "--fork x", "--name x", "hello",
     "@file"].each do |other|
      errors = TLRuby::CLI::Args.parse(["--import-pi", *other.split]).errors

      assert(errors.any? { it.start_with?("--import-pi cannot be combined with") }, "#{other}: #{errors}")
    end
    assert_empty TLRuby::CLI::Args.parse(%w[--import-pi --profile work]).errors
  end
end
