# frozen_string_literal: true

require "test_helper"
require "json"
require "support/tui_session"

# The skills that come with tlruby in the real program: called by name, listed
# and switched off in /skills, and nothing of them in a prompt before that.
class BuiltinSkillsEndToEndTest < Minitest::Test
  include TUISession

  def with_folders
    Dir.mktmpdir("tlruby-shipped") do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      FileUtils.mkdir_p([home, File.join(project, ".git")])
      yield home, project
    end
  end

  def lay(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def system_of(request) = JSON.generate(request.json.fetch("system"))

  def sent(request) = request.json.fetch("messages").last.fetch("content").first.fetch("text")

  def quit(screen)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  # ledger: REQ-SKILL-7 reach
  def test_the_shipped_skills_are_run_listed_and_switched_off
    with_folders do |home, project|
      with_screen(says("one-done"), says("two-done"), home: home, project: project, cols: 120) do |screen, server|
        ready(screen)
        ask(screen, "/review src/app.rb")
        answered(screen, "one-done")

        assert_match(%r{\A<skill name="review" location="[^"]+/lib/tlruby/skills/review/SKILL\.md">},
                     sent(server.requests.last))
        assert sent(server.requests.last).end_with?("</skill>\n\nsrc/app.rb")
        refute_includes system_of(server.requests.last), "<name>"

        ask(screen, "/skills")
        screen.wait_for("Skills: 0, 3 built-in,", "the window does not count the built-in skills")
        screen.wait_for(/→ built-in\s+commit\b.*user-only/, "the skill is not marked as built-in")
        screen.type(" ")
        screen.wait_for(/→ built-in\s+commit\b.*\boff\b/, "the skill was not switched off")
        screen.key(:esc)
        screen.wait_gone("characters in every prompt")
        ask(screen, "/commit")
        screen.wait_for("skill commit is off", "an off skill was run")
        ask(screen, "/skill:init the tests")
        answered(screen, "two-done")

        assert_equal 2, server.requests.size
        assert_match(%r{\A<skill name="init" location="[^"]+/lib/tlruby/skills/init/SKILL\.md">},
                     sent(server.requests.last))
        assert sent(server.requests.last).end_with?("</skill>\n\nthe tests")
        assert_equal({ "commit" => "off" },
                     JSON.parse(File.read(File.join(home, ".tlruby/agent/settings.json"))).fetch("skillOverrides"))
        quit(screen)
      end
    end
  end

  # ledger: REQ-SKILL-7 reach
  def test_the_users_skill_and_template_of_a_shipped_name_come_first_without_a_warning
    with_folders do |home, project|
      lay(File.join(home, ".tlruby/agent/skills/commit/SKILL.md"), "---\ndescription: Mine.\n---\nMy own commit.\n")
      lay(File.join(home, ".tlruby/agent/prompts/review.md"), "My own review.\n")
      replies = [says("one-done"), says("two-done"), says("three-done")]
      with_screen(*replies, home: home, project: project) do |screen, server|
        ready(screen)
        ask(screen, "/commit")
        answered(screen, "one-done")
        ask(screen, "/review")
        answered(screen, "two-done")
        ask(screen, "/skill:review")
        answered(screen, "three-done")

        said = server.requests.map { |request| sent(request) }
        assert_includes said.fetch(0), "My own commit."
        assert_equal "My own review.", said.fetch(1).chomp
        assert_match(%r{\A<skill name="review" location="[^"]+/lib/tlruby/skills/review/SKILL\.md">}, said.fetch(2))
        refute_includes screen.output, "Warning"
        refute_includes screen.output, "collision"
        quit(screen)
      end
    end
  end
end
