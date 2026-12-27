# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/agent/goal"

class GoalE2ETest < Minitest::Test
  def test_goal_retries_with_the_failed_condition_until_verified
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      seen_feedback = []
      cp = File.join(dir, "goal-1.jsonl")

      goal = TLRuby::Agent::Goal.new(
        id: "goal-1", objective: "pass tests", budget: budget, children: children, checkpoint_path: cp,
        worker: lambda do |iter, fb|
          seen_feedback << fb
          TLRuby::Agent::Goal::StepResult.new(summary: "iter #{iter}", tokens: 100)
        end,
        verifier: lambda do |iter, _s|
          if iter == 1
            TLRuby::Agent::Goal::Verification.new(passed: false, reason: "assertion failed in foo_test", tokens: 40)
          else
            TLRuby::Agent::Goal::Verification.new(passed: true, reason: "all tests passed", tokens: 40)
          end
        end
      )

      out = goal.run
      assert_equal :done, out.state
      assert_equal 2, out.iterations
      assert_equal [nil, "assertion failed in foo_test"], seen_feedback
      assert_equal :done, TLRuby::Agent::Goal.inspect_checkpoint(cp).state
    end
  end

  def test_goal_checks_turn_token_and_time_limits_before_further_work
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_tokens: 200)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      assert_raises(ArgumentError) do
        TLRuby::Agent::Goal.new(
          id: "bad", objective: "x", budget: budget, children: children,
          checkpoint_path: File.join(dir, "bad.jsonl"), max_iterations: 0,
          worker: ->(_i, _f) { TLRuby::Agent::Goal::StepResult.new(summary: "x") },
          verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "ok") }
        )
      end

      calls = 0
      goal = TLRuby::Agent::Goal.new(
        id: "lim", objective: "bounded", budget: budget, children: children,
        checkpoint_path: File.join(dir, "lim.jsonl"), max_iterations: 5,
        worker: ->(_i, _f) { calls += 1; TLRuby::Agent::Goal::StepResult.new(summary: "w", tokens: 150) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "nope", tokens: 50) }
      )
      out = goal.run
      assert_equal :limit, out.state
      assert_equal 1, calls
    end
  end

  def test_goal_preserves_queued_input_and_unfinished_work_across_compaction
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "compact.jsonl")
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      paused = false
      goal = TLRuby::Agent::Goal.new(
        id: "g-compact", objective: "survive compaction", budget: budget, children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { paused = true; TLRuby::Agent::Goal::StepResult.new(summary: "step 1", tokens: 120) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "remaining work", tokens: 30) }
      )
      out = goal.run(signal: -> { paused })
      assert_equal :paused, out.state
      snap = TLRuby::Agent::Goal.inspect_checkpoint(cp)
      assert_equal "g-compact", snap.id
      assert_equal "remaining work", snap.last_reason
      assert_equal 150, snap.spent_tokens
    end
  end

  def test_summary_keeps_the_active_goal_even_when_the_provider_omits_it
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "summary.jsonl")
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      g = TLRuby::Agent::Goal.new(
        id: "g-keep", objective: "structured goal", budget: budget, children: children, checkpoint_path: cp,
        max_iterations: 1,
        worker: ->(_i, _f) { TLRuby::Agent::Goal::StepResult.new(summary: "summary omitted goal", tokens: 80) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "not verified", tokens: 20) }
      )
      g.run
      snap = TLRuby::Agent::Goal.inspect_checkpoint(cp)
      assert_equal "g-keep", snap.id
      refute_equal :done, snap.state
    end
  end

  def test_goal_does_not_finish_or_continue_after_a_failed_verdict_write
    Dir.mktmpdir do |dir|
      bad_cp = File.join(dir, "as-dir")
      Dir.mkdir(bad_cp)
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      g = TLRuby::Agent::Goal.new(
        id: "g-err", objective: "fail write", budget: budget, children: children, checkpoint_path: bad_cp,
        worker: ->(_i, _f) { TLRuby::Agent::Goal::StepResult.new(summary: "done", tokens: 10) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "ok", tokens: 10) }
      )
      assert_raises(Errno::EISDIR) { g.run }
    end
  end

  def test_goal_never_overrides_a_stop_refusal_or_question
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "stop.jsonl")
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      ran = false
      g = TLRuby::Agent::Goal.new(
        id: "g-stop", objective: "respect esc", budget: budget, children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { ran = true; TLRuby::Agent::Goal::StepResult.new(summary: "should not run") },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "ok") }
      )
      out = g.run(signal: -> { true })
      assert_equal :paused, out.state
      refute ran
    end
  end
end
