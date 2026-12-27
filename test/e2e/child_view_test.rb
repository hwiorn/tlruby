# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/tui/child_ruby"

class ChildViewE2ETest < Minitest::Test
  def test_child_list_retains_finished_rows_supports_selection_steer_and_scoped_stop
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new
      steered = Thread::Queue.new

      t1 = children.submit(
        assignment: "check parser",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c1",
        requested_model: "anthropic/claude-sonnet-4-5",
        requested_thinking: "medium",
        runner: lambda do |t|
          entered << :t1
          msg = t.pop_steer(timeout: 2.0)
          steered << msg
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "steered:#{msg}")
        end
      )
      t2 = children.submit(
        assignment: "check formatter",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 1,
        caller_id: "c2",
        runner: lambda do |t|
          entered << :t2
          sleep 0.02 until t.cancelled?
          TLRuby::Agent::Children::Outcome.new(state: :stopped, text: "halted", reason: "stopped from Alt+A")
        end
      )

      2.times { entered.pop }
      rows = children.rows
      assert_equal 2, rows.size
      assert_equal %w[running running], rows.map { |r| r.state.to_s }
      assert_includes rows.first.summary_line, "check parser"
      assert_includes rows.first.summary_line, "claude-sonnet-4-5"

      assert children.steer(t1.id, "focus on edge cases")
      assert_equal "focus on edge cases", steered.pop
      children.stop(t2.id, reason: "stopped from Alt+A")

      children.await_all([t1, t2])
      final_rows = children.rows
      assert_equal 2, final_rows.size
      assert_equal :completed, final_rows[0].state
      assert_equal :stopped, final_rows[1].state
      assert_equal "stopped from Alt+A", final_rows[1].reason
    end
  end
end
