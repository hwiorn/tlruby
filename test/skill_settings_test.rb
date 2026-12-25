# frozen_string_literal: true

require "test_helper"
require "tlruby/skill_settings"

class SkillSettingsTest < Minitest::Test
  def read(mine = {}, theirs = {}, home: "/home/u", env: {})
    TLRuby::SkillSettings.read(mine, theirs, home: home, cwd: "/work/repo", env: env,
                                             agent_dir: (home && "#{home}/.tlruby/agent"))
  end

  def test_without_settings_nothing_is_listed_and_claude_is_off
    found = read

    assert_empty found.user_paths + found.project_paths + found.notes
    refute_predicate found, :claude?
    assert_equal "/home/u/.claude/skills", found.claude_folder
  end

  def test_paths_are_relative_to_the_folder_of_their_settings_file
    found = read({ "skills" => ["a", "~", "~/b", "/c", "~other/d", "../e"] }, { "skills" => ["f", "../g"] })

    assert_equal ["/home/u/.tlruby/agent/a", "/home/u", "/home/u/b", "/c", "/home/u/.tlruby/agent/~other/d",
                  "/home/u/.tlruby/e"], found.user_paths
    assert_equal ["/work/repo/.tlruby/f", "/work/repo/g"], found.project_paths
  end

  def test_without_a_home_folder_paths_that_need_it_are_named
    found = read({ "skills" => ["a", "~/b", "/c"], "claudeSkills" => true }, home: nil)

    assert_equal ["/c"], found.user_paths
    assert_nil found.claude_folder
    assert_equal [["a", "needs a home folder"], ["~/b", "needs a home folder"]],
                 found.notes.map { |note| [note.path, note.reason] }
  end

  def test_a_project_cannot_turn_on_the_users_claude_skills
    found = read({}, { "claudeSkills" => true })

    refute_predicate found, :claude?
    assert_equal [["/work/repo/.tlruby/settings.json", "claudeSkills cannot be set by a project; it is ignored"]],
                 found.notes.map { |note| [note.path, note.reason] }
  end

  def test_what_is_wrong_with_a_setting_is_said
    problem = TLRuby::SkillSettings.method(:problem)

    assert_nil problem.call({})
    assert_nil problem.call({ "skills" => [], "claudeSkills" => false })
    assert_nil problem.call({ "skills" => nil, "claudeSkills" => nil })
    ["a", { "customDirectories" => [] }, [1], [""], ["  "], ["a\0"]].each do |value|
      assert_equal "skills must be a list of paths", problem.call({ "skills" => value }), value.inspect
    end
    assert_equal "claudeSkills must be true or false", problem.call({ "claudeSkills" => "yes" })
    assert_equal "skillOverrides must be an object", problem.call({ "skillOverrides" => ["a"] })
  end
end
