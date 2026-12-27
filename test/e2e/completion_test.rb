# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/agent/goal"

class CompletionE2ETest < Minitest::Test
  def test_independent_child_verifier_is_read_only_and_distinct_from_worker
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      verifier_ticket = nil

      goal = TLRuby::Agent::Goal.new(
        id: "goal-verify",
        objective: "verify independently",
        budget: budget,
        children: children,
        checkpoint_path: File.join(dir, "goal-verify.jsonl"),
        worker: ->(_iter, _fb) { TLRuby::Agent::Goal::StepResult.new(summary: "I claim done", tokens: 100) },
        verifier: TLRuby::Agent::Goal.child_verifier(
          children: children,
          parent_session_id: "sess-1",
          generation: 1,
          model: "openai/gpt-4.1",
          runner: lambda do |ticket|
            verifier_ticket = ticket
            TLRuby::Agent::Children::Outcome.new(state: :completed, text: "PASS: verified independently", tokens: 80)
          end
        )
      )

      outcome = goal.run
      assert_equal :done, outcome.state
      assert verifier_ticket.read_only
      assert_equal "openai/gpt-4.1", verifier_ticket.effective_model
      assert_equal 180, budget.spent_tokens
    end
  end
end
