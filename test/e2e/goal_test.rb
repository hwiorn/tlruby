# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/agent/goal"

class GoalE2ETest < Minitest::Test
  def test_goal_repeats_until_independently_verified_and_respects_budget
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      attempts = 0

      goal = TLRuby::Agent::Goal.new(
        id: "goal-1",
        objective: "make tests pass",
        budget: budget,
        children: children,
        checkpoint_path: File.join(dir, "goal-1.jsonl"),
        worker: lambda do |iter, _feedback|
          attempts += 1
          TLRuby::Agent::Goal::StepResult.new(summary: "attempt #{iter}", tokens: 100)
        end,
        verifier: lambda do |iter, _step|
          if iter < 3
            TLRuby::Agent::Goal::Verification.new(passed: false, reason: "still failing at #{iter}", tokens: 50)
          else
            TLRuby::Agent::Goal::Verification.new(passed: true, reason: "all tests green", tokens: 50)
          end
        end
      )

      outcome = goal.run
      assert_equal :done, outcome.state
      assert_equal 3, attempts
      assert_equal 450, budget.spent_tokens
    end
  end
end
