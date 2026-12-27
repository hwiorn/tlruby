# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"

class ChildResumeE2ETest < Minitest::Test
  def test_confirm_resume_continues_only_the_unfinished_child_dialogues
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      done = children.submit(
        assignment: "completed task",
        parent_session_id: "sess-r",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "already-done", changed_paths: ["a.rb"], tokens: 200) }
      )
      children.await(done)

      children.journal_entry(
        ticket_id: "sess-r-g1-t1-c1",
        parent_session_id: "sess-r",
        generation: 1,
        assignment: "unfinished task",
        state: :interrupted,
        effective_model: "anthropic/claude-sonnet-4-5",
        changed_paths: ["b.rb"],
        tokens: 150,
        reason: "killed"
      )

      report = TLRuby::Agent::Children.inspect_recovery(root_dir: dir, parent_session_id: "sess-r", generation: 1)
      assert_equal 1, report.completed.size
      assert_equal 1, report.unfinished.size
      assert_equal 350, report.cumulative_tokens
      assert_equal ["a.rb"], report.completed.first.changed_paths
      assert_equal "unfinished task", report.unfinished.first.assignment
    end
  end

  def test_untrusted_or_unavailable_child_sessions_are_not_opened_for_execution
    Dir.mktmpdir do |dir|
      outside = File.join(dir, "outside.jsonl")
      File.write(outside, "{}\n")
      child_dir = File.join(dir, "children")
      Dir.mkdir(child_dir)
      File.symlink(outside, File.join(child_dir, "evil.jsonl"))
      File.write(File.join(child_dir, "corrupt.jsonl"), "{\"partial\":\n")

      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir, ticket_id: "evil")
      end
      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir, ticket_id: "../escape")
      end
      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir, ticket_id: "corrupt")
      end
      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir, ticket_id: "missing")
      end
    end
  end

  def test_interrupted_child_command_is_reported_unknown_and_never_replayed
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      children.journal_entry(
        ticket_id: "sess-u-g1-t1-c0",
        parent_session_id: "sess-u",
        generation: 1,
        assignment: "run migration",
        state: :running,
        effective_model: "anthropic/claude-sonnet-4-5",
        tokens: 100,
        in_flight_command: "bin/migrate"
      )

      2.times do
        report = TLRuby::Agent::Children.inspect_recovery(root_dir: dir, parent_session_id: "sess-u", generation: 1)
        item = report.unfinished.first
        assert item.uncertain_command?
        assert_match(/unknown|uncertain/i, item.recovery_notice)
        assert_includes item.recovery_notice, "bin/migrate"
      end
    end
  end

  def test_reopening_reuses_the_committed_child_result_once
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      t = children.submit(
        assignment: "committed work",
        parent_session_id: "sess-c",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "final-committed", tokens: 320) }
      )
      children.await(t)

      report = TLRuby::Agent::Children.inspect_recovery(root_dir: dir, parent_session_id: "sess-c", generation: 1)
      assert_equal 1, report.completed.size
      assert_empty report.unfinished
      assert_equal "final-committed", report.completed.first.text
      assert_equal 320, report.cumulative_tokens
    end
  end

  def test_child_retry_and_limit_waits_gate_the_whole_family
    now = 100.0
    budget = TLRuby::Agent::Budget.new(clock: -> { now })
    budget.pause_family_until(100.05)
    assert budget.family_waiting?
    now = 100.06
    refute budget.family_waiting?
    budget.wait_for_family_reset
    refute budget.family_waiting?
  end
end
