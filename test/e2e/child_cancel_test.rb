# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"

class ChildCancelE2ETest < Minitest::Test
  def test_parent_abort_cancels_waiters_streams_and_child_process_groups
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 1, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new
      child_pid = nil

      t1 = children.submit(
        assignment: "running stream and subprocess",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c1",
        runner: lambda do |t|
          child_pid = ::Kernel.spawn("sleep", "30", pgroup: true, out: File::NULL, err: File::NULL)
          entered << true
          sleep 0.02 until t.cancelled?
          Process.kill("KILL", -child_pid) rescue nil
          Process.waitpid(child_pid) rescue nil
          TLRuby::Agent::Children::Outcome.new(state: :stopped, text: "stopped", reason: "parent aborted")
        end
      )
      t2 = children.submit(
        assignment: "queued waiter",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 1,
        caller_id: "c2",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "never") }
      )

      entered.pop
      children.cancel_generation(1, reason: "parent aborted")

      assert_equal :stopped, children.await(t1).state
      assert_equal :stopped, children.await(t2).state
      assert_equal 0, budget.active_children
      assert_raises(Errno::ESRCH) { Process.kill(0, child_pid) }
    end
  end

  def test_stale_child_events_never_reopen_or_report_to_another_run
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      children.cancel_generation(1, reason: "switched session")

      assert_raises(TLRuby::Agent::Children::Closed) do
        children.submit(
          assignment: "stale gen 1",
          parent_session_id: "sess-1",
          generation: 1,
          turn: 1,
          call_ordinal: 0,
          caller_id: "stale",
          runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "stale") }
        )
      end

      fresh = children.submit(
        assignment: "fresh gen 2",
        parent_session_id: "sess-2",
        generation: 2,
        turn: 1,
        call_ordinal: 0,
        caller_id: "fresh",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "gen-2-ok") }
      )
      assert_equal "gen-2-ok", children.await(fresh).text
    end
  end

  def test_cancel_keeps_four_separate_histories_without_starting_queued_work
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new
      queued_ran = false

      tickets = Array.new(6) do |i|
        children.submit(
          assignment: "job #{i}",
          parent_session_id: "sess-4",
          generation: 1,
          turn: 1,
          call_ordinal: i,
          caller_id: "j#{i}",
          runner: lambda do |t|
            if i >= 4
              queued_ran = true
              return TLRuby::Agent::Children::Outcome.new(state: :completed, text: "bad")
            end
            entered << i
            sleep 0.02 until t.cancelled?
            TLRuby::Agent::Children::Outcome.new(state: :interrupted, text: "interrupted-#{i}", reason: "cancelled")
          end
        )
      end

      4.times { entered.pop }
      children.cancel_generation(1, reason: "cancelled")
      outcomes = children.await_all(tickets)

      refute queued_ran
      assert_equal 4, outcomes.first(4).count { |o| o.state == :interrupted }
      assert_equal 2, outcomes.last(2).count { |o| o.state == :stopped }
      assert_equal 0, budget.active_children
      assert_equal 4, tickets.first(4).map(&:session_id).uniq.size
    end
  end

  def test_child_command_handoff_preserves_cancellation_ownership
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 2)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new
      gate = Thread::Queue.new

      t1 = children.submit(
        assignment: "child A with handoff",
        parent_session_id: "sess-h",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "a",
        runner: lambda do |t|
          entered << :a
          sleep 0.02 until t.cancelled?
          TLRuby::Agent::Children::Outcome.new(state: :stopped, text: "reaped-a", reason: "stopped")
        end
      )
      t2 = children.submit(
        assignment: "sibling B untouched",
        parent_session_id: "sess-h",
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
      assert children.stop(t1.id, reason: "targeted stop")
      gate << :go
      assert_equal :stopped, children.await(t1).state
      assert_equal :completed, children.await(t2).state
    end
  end
end
