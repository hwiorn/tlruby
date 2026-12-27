# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/agent/goal"

class DynamicLoopE2ETest < Minitest::Test
  def test_programmatic_dynamic_loop_feeds_feedback_and_stops_on_limit
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_tokens: 350)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      seen_feedback = []

      goal = TLRuby::Agent::Goal.new(
        id: "goal-dyn",
        objective: "converge",
        budget: budget,
        children: children,
        checkpoint_path: File.join(dir, "goal-dyn.jsonl"),
        max_iterations: 10,
        worker: lambda do |iter, feedback|
          seen_feedback << feedback
          TLRuby::Agent::Goal::StepResult.new(summary: "step #{iter}", tokens: 120)
        end,
        verifier: ->(iter, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "err-#{iter}", tokens: 60) }
      )

      outcome = goal.run
      assert_equal :limit, outcome.state
      assert_equal [nil, "err-1"], seen_feedback
      assert_operator budget.spent_tokens, :>=, 350
    end
  end
end
