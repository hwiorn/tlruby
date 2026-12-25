# frozen_string_literal: true

require "test_helper"
require "json"
require "support/acp_app"
require "support/fake_llm"
require "tlruby/project_trust"

# --no-skills and --no-prompt-templates in print, JSON and ACP mode, as Pi has
# them: nothing of that kind is found, listed in the settings or not, so nothing
# is in the system prompt and no name of one stands for anything.
class ResourceSwitchesTest < Minitest::Test
  # A skill in every folder tlruby looks into, by the name of the folder.
  SKILLS = { "own" => "home/.tlruby/agent/skills", "shared" => "home/.agents/skills",
             "claude" => "home/.claude/skills", "listed" => "home/.tlruby/agent/more",
             "theirs" => "project/.tlruby/skills", "named" => "project/.agents/skills" }.freeze
  NOTICE = "this folder is not trusted"
  # claudeSkills reads the folder this names, which must not be that of whoever
  # runs the tests.
  ENVIRONMENT = { "CLAUDE_CONFIG_DIR" => nil }.freeze

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-switches"))
    @home = File.join(@dir, "home")
    @cwd = File.join(@dir, "project")
    FileUtils.mkdir_p([@home, File.join(@cwd, ".git")])
    SKILLS.each do |name, folder|
      lay("#{folder}/#{name}/SKILL.md", "---\ndescription: Does #{name}.\n---\nSteps of #{name}.\n")
    end
    lay("home/.tlruby/agent/prompts/mine.md", "My template.\n")
    lay("project/.tlruby/prompts/review.md", "Review the project.\n")
    lay("home/.tlruby/agent/settings.json", JSON.generate(skills: ["more"], claudeSkills: true))
  end

  def teardown = FileUtils.remove_entry(@dir)

  def lay(path, content)
    target = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end

  def trust = TLRuby::ProjectTrust.new(home: @home, agent_dir: File.join(@home, ".tlruby/agent")).save(@cwd, true)

  # The stderr and the requests of a run with +args+.
  def run_with(*args)
    FakeLLM.run(*Array.new(4) { FakeLLM.reply(FakeLLM.text_events("ok")) }) do |url, server|
      _out, err, status = FakeLLM.tlruby(url, *args, env: ENVIRONMENT, home: @home, chdir: @cwd)
      assert_equal 0, status.exitstatus, err
      return [FakeLLM.but_unlisted(err), server.requests]
    end
  end

  def system_of(requests) = JSON.generate(requests.first.json.fetch("system"))

  def sent(request) = request.json.fetch("messages").last.fetch("content").first.fetch("text")

  def offered(requests) = SKILLS.keys.select { system_of(requests).include?("<name>#{it}</name>") }

  def test_without_the_switches_every_skill_and_template_is_there
    trust

    _err, requests = run_with("-p", "/review", "/mine")

    assert_equal SKILLS.keys, offered(requests)
    assert_equal ["Review the project.\n", "My template.\n"], requests.map { sent(it) }
  end

  def test_no_skills_offers_none_and_sends_a_skills_name_as_typed
    trust
    %w[--no-skills -ns].each do |switch|
      typed = ["/skill:own now", "/skill:theirs"]

      err, requests = run_with("-p", switch, *typed, "/review")

      assert_equal "", err, switch
      assert_empty offered(requests), switch
      assert_equal [*typed, "Review the project.\n"], requests.map { sent(it) }, switch
    end
  end

  def test_no_prompt_templates_sends_a_templates_name_as_typed_and_keeps_the_skills
    trust
    %w[--no-prompt-templates -np].each do |switch|
      err, requests = run_with("-p", switch, "/review", "/mine", "/skill:own now")

      assert_equal "", err, switch
      assert_equal SKILLS.keys, offered(requests), switch
      assert_equal ["/review", "/mine"], requests.first(2).map { sent(it) }, switch
      assert_includes sent(requests.last), "Steps of own.", switch
    end
  end

  def test_json_mode_takes_the_switches_too
    trust

    _err, requests = run_with("--mode", "json", "-ns", "-np", "/skill:own", "/review")

    assert_empty offered(requests)
    assert_equal ["/skill:own", "/review"], requests.map { sent(it) }
  end

  def test_an_editors_session_takes_the_switches_too
    trust
    FakeLLM.run(*Array.new(2) { FakeLLM.reply(FakeLLM.text_events("ok")) }) do |url, server|
      app = ACPApp.new(url, @home, env: ENVIRONMENT, args: ["--acp", "-ns", "-np"])
      begin
        app.initialize!
        session = app.new_session(@cwd)
        app.response_to(app.prompt(session, "/skill:own"))
        app.response_to(app.prompt(session, "/review"))

        assert_empty offered(server.requests)
        assert_equal ["/skill:own", "/review"], server.requests.map { sent(it) }
      ensure
        app.close
        assert_empty app.violations
      end
    end
  end

  def test_a_project_of_which_nothing_would_be_used_is_not_spoken_of
    err, = run_with("-p", "-ns", "-np", "hi")

    refute_includes err, NOTICE

    FileUtils.rm_rf(File.join(@cwd, ".tlruby/prompts"))
    err, = run_with("-p", "-ns", "hi")

    refute_includes err, NOTICE
  end

  def test_a_project_with_something_of_the_other_kind_is_still_not_trusted_unasked
    %w[-ns -np].each do |switch|
      err, requests = run_with("-p", switch, "/review")

      assert_equal 1, err.scan(NOTICE).size, err
      refute_includes system_of(requests), "<name>theirs</name>"
      assert_equal "/review", sent(requests.first)
    end
  end
end
