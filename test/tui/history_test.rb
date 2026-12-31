# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/tui/history"

class HistoryNormalizationTest < Minitest::Test
  def user_entry(id, text)
    { "type" => "message", "id" => id, "message" => { "role" => "user", "content" => text } }
  end

  def test_load_skips_goal_iterations_and_restores_goal_and_loop_commands
    history = TLRuby::TUI::History.new
    history.load([
      user_entry("1", "Execute this goal autonomously until verified (max 20 iterations): Ship feature\nMaintain a todo list."),
      user_entry("2", "Continue goal (goal-20261231, iteration 1/20): Ship feature\nCheck your todo list."),
      user_entry("3", "Resume goal (goal-20261231, completed 2 iterations, last reason: paused): Ship feature."),
      user_entry("4", "Recurring loop (every 5min, 300s, max 10 iterations): Check CI\nAfter completing this check..."),
      user_entry("5", "Bounded loop (3 iterations max): Verify build\nTrack progress with todo."),
      user_entry("6", "normal question")
    ])

    assert_equal [
      "normal question",
      "/loop 3 Verify build",
      "/loop 5min 10 Check CI",
      "/goal 20 Ship feature"
    ], history.entries
  end

  def test_add_collapses_expanded_skill_blocks_and_skips_continue_goal
    history = TLRuby::TUI::History.new
    skill = TLRuby::SkillCall.block("grill-me", "/tmp/skills/grill-me/SKILL.md", "Long body\n" * 20)
    history.add("#{skill}\n\nreview my plan")
    history.add("Continue goal (goal-1, iteration 2/5): do stuff")

    assert_equal ["/grill-me review my plan"], history.entries
  end
end
