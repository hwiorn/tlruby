# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/agent/goal"

class GoalResumeE2ETest < Minitest::Test
  def test_reopening_a_goal_waits_for_confirmation_and_shows_remaining_work
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "g1.jsonl")
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      paused = false
      g1 = TLRuby::Agent::Goal.new(
        id: "g1", objective: "finish task", budget: budget, children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { paused = true; TLRuby::Agent::Goal::StepResult.new(summary: "part 1", tokens: 200) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "part 2 pending", tokens: 50) }
      )
      assert_equal :paused, g1.run(signal: -> { paused }).state

      summary = TLRuby::Agent::Goal.inspect_checkpoint(cp)
      assert_equal 250, summary.spent_tokens
      assert_equal "part 2 pending", summary.last_reason

      ran = false
      g2 = TLRuby::Agent::Goal.new(
        id: "g1", objective: "finish task", budget: TLRuby::Agent::Budget.new(max_tokens: 5000),
        children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { ran = true; TLRuby::Agent::Goal::StepResult.new(summary: "part 2", tokens: 100) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "done", tokens: 50) }
      )
      assert_equal :confirmation_required, g2.resume(confirmed: false).state
      refute ran
      assert_equal :done, g2.resume(confirmed: true).state
      assert ran
      assert_equal 400, g2.budget.spent_tokens
    end
  end

  def test_headless_open_needs_explicit_loop_resume_authority
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "g2.jsonl")
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      paused = false
      TLRuby::Agent::Goal.new(
        id: "g2", objective: "headless", budget: budget, children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { paused = true; TLRuby::Agent::Goal::StepResult.new(summary: "p1", tokens: 50) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "left", tokens: 10) }
      ).run(signal: -> { paused })

      g2 = TLRuby::Agent::Goal.new(
        id: "g2", objective: "headless", budget: TLRuby::Agent::Budget.new(max_tokens: 5000),
        children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { TLRuby::Agent::Goal::StepResult.new(summary: "p2", tokens: 50) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "ok", tokens: 10) }
      )
      assert_equal :confirmation_required, g2.resume.state
      assert_equal :done, g2.resume(unattended: true).state
    end
  end

  def test_only_a_runnable_goal_can_continue_after_a_summary
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "g3.jsonl")
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      TLRuby::Agent::Goal.new(
        id: "g3", objective: "already done", budget: budget, children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { TLRuby::Agent::Goal::StepResult.new(summary: "done", tokens: 50) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "verified", tokens: 10) }
      ).run

      ran = false
      g2 = TLRuby::Agent::Goal.new(
        id: "g3", objective: "already done", budget: TLRuby::Agent::Budget.new(max_tokens: 5000),
        children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { ran = true; TLRuby::Agent::Goal::StepResult.new(summary: "extra") },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "ok") }
      )
      assert_equal :done, g2.resume(confirmed: true).state
      refute ran
    end
  end

  def test_goal_recovery_never_repeats_in_flight_commands_or_verified_work
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      children.journal_entry(
        ticket_id: "sess-gr-g1-t1-c0", parent_session_id: "sess-gr", generation: 1,
        assignment: "deploy", state: :running, effective_model: "anthropic/claude-sonnet-4-5",
        tokens: 80, in_flight_command: "bin/deploy"
      )
      report = TLRuby::Agent::Children.inspect_recovery(root_dir: dir, parent_session_id: "sess-gr", generation: 1)
      assert report.unfinished.first.uncertain_command?
      assert_includes report.unfinished.first.recovery_notice, "will not be replayed"
    end
  end

  def test_goal_replay_is_branch_local_and_rechecks_policy_and_limits
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "g5.jsonl")
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      paused = false
      TLRuby::Agent::Goal.new(
        id: "g5", objective: "stricter", budget: budget, children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { paused = true; TLRuby::Agent::Goal::StepResult.new(summary: "p1", tokens: 400) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "left", tokens: 100) }
      ).run(signal: -> { paused })

      ran = false
      stricter = TLRuby::Agent::Goal.new(
        id: "g5", objective: "stricter", budget: TLRuby::Agent::Budget.new(max_tokens: 300),
        children: children, checkpoint_path: cp,
        worker: ->(_i, _f) { ran = true; TLRuby::Agent::Goal::StepResult.new(summary: "no") },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "ok") }
      )
      assert_equal :limit, stricter.resume(confirmed: true).state
      refute ran
    end
  end

  def test_bad_goal_checkpoints_or_failed_resume_writes_cannot_restart_work
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "corrupt.jsonl")
      File.write(cp, "{\"id\":\"x\", \"broken\":\n")
      assert_raises(TLRuby::Agent::Goal::CorruptCheckpoint) do
        TLRuby::Agent::Goal.inspect_checkpoint(cp)
      end
      assert_raises(TLRuby::Agent::Goal::CorruptCheckpoint) do
        TLRuby::Agent::Goal.inspect_checkpoint(File.join(dir, "missing.jsonl"))
      end
    end
  end
  def test_resuming_goal_with_existing_budget_spend_adds_only_the_delta
    Dir.mktmpdir do |dir|
      cp = File.join(dir, "goal-delta.jsonl")
      b1 = TLRuby::Agent::Budget.new(max_tokens: 500)
      c1 = TLRuby::Agent::Children.new(budget: b1, root_dir: dir)
      g1 = TLRuby::Agent::Goal.new(
        id: "g-delta",
        objective: "delta check",
        checkpoint_path: cp,
        budget: b1,
        children: c1,
        max_iterations: 1,
        worker: ->(_i, _fb) { TLRuby::Agent::Goal::StepResult.new(summary: "step1", tokens: 100) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: false, reason: "retry", tokens: 0) }
      )
      assert_equal :limit, g1.run.state

      b2 = TLRuby::Agent::Budget.new(max_tokens: 500)
      b2.add_spent_tokens(40)
      c2 = TLRuby::Agent::Children.new(budget: b2, root_dir: dir)
      g2 = TLRuby::Agent::Goal.new(
        id: "g-delta",
        objective: "delta check",
        checkpoint_path: cp,
        budget: b2,
        children: c2,
        max_iterations: 2,
        worker: ->(_i, _fb) { TLRuby::Agent::Goal::StepResult.new(summary: "step2", tokens: 20) },
        verifier: ->(_i, _s) { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "done", tokens: 0) }
      )
      out = g2.resume(confirmed: true)
      assert_equal :done, out.state
      assert_equal 120, b2.spent_tokens
    end
  end
end
