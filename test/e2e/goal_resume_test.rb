# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/agent/goal"

class GoalResumeE2ETest < Minitest::Test
  def test_reopen_shows_spend_requires_confirmation_and_fails_closed_on_torn_checkpoint
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "goal-res.jsonl")
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      paused_signal = Struct.new(:aborted?).new(false)

      g1 = TLRuby::Agent::Goal.new(
        id: "goal-res",
        objective: "finish migration",
        budget: budget,
        children: children,
        checkpoint_path: cp,
        worker: lambda do |iter, _fb|
          paused_signal = Struct.new(:aborted?).new(true) if iter == 1
          TLRuby::Agent::Goal::StepResult.new(summary: "did part 1", tokens: 250)
        end,
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "part 2 left", tokens: 50) }
      )
      out1 = g1.run(signal: -> { paused_signal.aborted? })
      assert_equal :paused, out1.state

      # Reopening without confirmation must NOT send requests or execute worker
      summary = TLRuby::Agent::Goal.inspect_checkpoint(cp)
      assert_equal 300, summary.spent_tokens
      assert_equal 1, summary.completed_iterations
      assert_equal :paused, summary.state

      ran = false
      g2 = TLRuby::Agent::Goal.new(
        id: "goal-res",
        objective: "finish migration",
        budget: TLRuby::Agent::Budget.new(max_tokens: 5000),
        children: children,
        checkpoint_path: cp,
        worker: lambda do |_i, _fb|
          ran = true
          TLRuby::Agent::Goal::StepResult.new(summary: "part 2", tokens: 100)
        end,
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "ok", tokens: 50) }
      )
      refused = g2.resume(confirmed: false)
      assert_equal :confirmation_required, refused.state
      refute ran

      resumed = g2.resume(confirmed: true)
      assert_equal :done, resumed.state
      assert ran
      assert_equal 450, g2.budget.spent_tokens

      # Torn JSONL must fail closed
      File.write(cp, "{\"broken\": \n")
      assert_raises(TLRuby::Agent::Goal::CorruptCheckpoint) do
        TLRuby::Agent::Goal.inspect_checkpoint(cp)
      end
    end
  end
end
