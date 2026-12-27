# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"

class ChildResumeE2ETest < Minitest::Test
  def test_reopening_reuses_completed_result_and_reports_interrupted_without_replaying
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_tokens: 5000)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      t1 = children.submit(
        assignment: "analyze logs",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c1",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "done-logs", changed_paths: ["log.md"], tokens: 400) }
      )
      children.await(t1)

      # Simulate a second child that crashed mid-command (journal left in running state)
      crashed_id = "sess-1-g1-t1-c1"
      children.journal_entry(
        ticket_id: crashed_id,
        parent_session_id: "sess-1",
        generation: 1,
        assignment: "run deploy check",
        state: :running,
        effective_model: "anthropic/claude-sonnet-4-5",
        changed_paths: [],
        tokens: 200,
        in_flight_command: "bin/check"
      )

      reopened = TLRuby::Agent::Children.inspect_recovery(root_dir: dir, parent_session_id: "sess-1", generation: 1)
      assert_equal 1, reopened.completed.size
      assert_equal "done-logs", reopened.completed.first.text
      assert_equal 1, reopened.unfinished.size
      assert_equal crashed_id, reopened.unfinished.first.ticket_id
      assert_equal 600, reopened.cumulative_tokens
      assert reopened.unfinished.first.uncertain_command?
      assert_match(/unknown|uncertain|interrupted/i, reopened.unfinished.first.recovery_notice)
    end
  end

  def test_untrusted_or_symlinked_child_journals_are_rejected
    Dir.mktmpdir do |dir|
      outside = File.join(dir, "outside.jsonl")
      File.write(outside, "{}\n")
      child_dir = File.join(dir, "children")
      Dir.mkdir(child_dir)
      File.symlink(outside, File.join(child_dir, "evil.jsonl"))

      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir, ticket_id: "evil")
      end
      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir, ticket_id: "../escape")
      end
    end
  end
end
