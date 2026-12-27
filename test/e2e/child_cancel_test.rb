# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"

class ChildCancelE2ETest < Minitest::Test
  def test_parent_cancel_stops_admission_and_cancels_queued_and_active_children
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 1, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new

      t1 = children.submit(
        assignment: "active job",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c1",
        runner: lambda do |t|
          entered << true
          sleep 0.02 until t.cancelled?
          TLRuby::Agent::Children::Outcome.new(state: :stopped, text: "stopped", reason: "parent cancelled")
        end
      )
      t2 = children.submit(
        assignment: "queued job",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 1,
        caller_id: "c2",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "should-not-run") }
      )

      entered.pop
      children.cancel_generation(1, reason: "parent cancelled")

      assert_raises(TLRuby::Agent::Children::Closed) do
        children.submit(
          assignment: "late job",
          parent_session_id: "sess-1",
          generation: 1,
          turn: 1,
          call_ordinal: 2,
          caller_id: "c3",
          runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "no") }
        )
      end

      o1 = children.await(t1)
      o2 = children.await(t2)
      assert_equal :stopped, o1.state
      assert_equal :stopped, o2.state
      assert_equal 0, budget.active_children
    end
  end

  def test_stopping_one_child_affects_only_its_subtree
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 2)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new
      gate = Thread::Queue.new

      t1 = children.submit(
        assignment: "branch A",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "a",
        runner: lambda do |t|
          entered << :a
          sleep 0.02 until t.cancelled?
          TLRuby::Agent::Children::Outcome.new(state: :stopped, text: "stopped-a", reason: "user stopped")
        end
      )
      t2 = children.submit(
        assignment: "branch B",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 1,
        caller_id: "b",
        runner: lambda do |_t|
          entered << :b
          gate.pop
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "ok-b")
        end
      )

      2.times { entered.pop }
      children.stop(t1.id, reason: "user stopped")
      gate << :go

      assert_equal :stopped, children.await(t1).state
      assert_equal :completed, children.await(t2).state
    end
  end
end
