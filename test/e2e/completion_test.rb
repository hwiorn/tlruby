# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/agent/goal"

class CompletionE2ETest < Minitest::Test
  def test_verify_command_failure_cannot_be_overridden_by_a_passing_hook
    verdict = TLRuby::Agent::Goal.evaluate_completion(
      command_passed: false,
      hooks: [-> { :pass }]
    )
    refute verdict.passed
    assert_match(/command failed/i, verdict.reason)
  end

  def test_completion_hooks_can_pass_but_any_failure_or_block_wins
    ok = TLRuby::Agent::Goal.evaluate_completion(hooks: [-> { :abstain }, -> { :pass }])
    assert ok.passed

    vetoed1 = TLRuby::Agent::Goal.evaluate_completion(hooks: [-> { :pass }, -> { :block }])
    refute vetoed1.passed
    vetoed2 = TLRuby::Agent::Goal.evaluate_completion(hooks: [-> { :fail }, -> { :pass }])
    refute vetoed2.passed
  end

  def test_abstaining_hooks_require_a_separate_read_only_verifier
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      seen_ticket = nil
      child_v = TLRuby::Agent::Goal.child_verifier(
        children: children, parent_session_id: "sess-c", generation: 1, model: "openai/gpt-4.1",
        runner: lambda do |t|
          seen_ticket = t
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "PASS: independent check", tokens: 60)
        end
      )
      verdict = TLRuby::Agent::Goal.evaluate_completion(
        hooks: [-> { :abstain }],
        verifier: -> { child_v.call(1, TLRuby::Agent::Goal::StepResult.new(summary: "worker claims done")) }
      )
      assert verdict.passed
      assert seen_ticket.read_only
      assert_equal "openai/gpt-4.1", seen_ticket.effective_model
    end
  end

  def test_unavailable_completion_evidence_never_becomes_success
    refute TLRuby::Agent::Goal.evaluate_completion(hooks: [-> { raise "hook crashed" }]).passed
    refute TLRuby::Agent::Goal.evaluate_completion(hooks: [-> { :bogus }]).passed
    refute TLRuby::Agent::Goal.evaluate_completion(hooks: [-> { :abstain }], verifier: nil).passed
  end

  def test_completion_uses_only_authorized_checks_and_never_backgrounds_them
    verdict = TLRuby::Agent::Goal.evaluate_completion(
      command_passed: false,
      hooks: [-> { :pass }],
      verifier: -> { TLRuby::Agent::Goal::Verification.new(passed: true, reason: "ignored") }
    )
    refute verdict.passed
  end
end
