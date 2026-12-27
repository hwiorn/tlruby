# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"

class ChildLimitsE2ETest < Minitest::Test
  def test_six_submissions_give_four_active_and_two_queued_by_default
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      gate = Thread::Queue.new
      started = Thread::Queue.new
      peak = 0
      active = 0
      mu = Mutex.new

      tickets = Array.new(6) do |i|
        children.submit(
          assignment: "job #{i}",
          parent_session_id: "sess-1",
          generation: 1,
          turn: 1,
          call_ordinal: i,
          caller_id: "c#{i}",
          runner: lambda do |_t|
            mu.synchronize do
              active += 1
              peak = active if active > peak
            end
            started << i
            gate.pop
            mu.synchronize { active -= 1 }
            TLRuby::Agent::Children::Outcome.new(state: :completed, text: "done-#{i}")
          end
        )
      end

      4.times { started.pop }
      sleep 0.04
      assert_equal 4, budget.active_children
      assert_equal 2, children.queued_count
      assert_equal 6, budget.submissions

      6.times { gate << :go }
      results = children.await_all(tickets)
      assert_equal 4, peak
      assert_equal 0, budget.active_children
      assert_equal 6, results.count(&:success?)
    end
  end

  def test_depth_limit_and_ancestor_slot_yield_prevent_deadlock
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 1, max_depth: 2)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      parent_ticket = children.submit(
        assignment: "level 1",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "l1",
        runner: lambda do |t1|
          nested = children.submit(
            assignment: "level 2",
            parent_session_id: t1.session_id,
            parent_ticket: t1,
            generation: 1,
            turn: 1,
            call_ordinal: 0,
            caller_id: "l2",
            runner: lambda do |t2|
              assert_raises(TLRuby::Agent::Budget::LimitExceeded) do
                children.submit(
                  assignment: "level 3 forbidden",
                  parent_session_id: t2.session_id,
                  parent_ticket: t2,
                  generation: 1,
                  turn: 1,
                  call_ordinal: 0,
                  caller_id: "l3",
                  runner: ->(_t3) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "no") }
                )
              end
              TLRuby::Agent::Children::Outcome.new(state: :completed, text: "level-2-ok")
            end
          )
          out = children.await(nested, yielding_ticket: t1)
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "got:#{out.text}")
        end
      )

      result = children.await(parent_ticket)
      assert_equal :completed, result.state
      assert_equal "got:level-2-ok", result.text
    end
  end

  def test_family_token_budget_caps_output_reconciles_actual_and_stops_at_cap
    budget = TLRuby::Agent::Budget.new(max_tokens: 1000)
    res = budget.reserve_tokens(input: 400, requested_output: 800)
    assert_equal 600, res.output_cap
    assert_equal 1000, budget.reserved_tokens

    # Reconcile with smaller actual usage releases unused reservation
    budget.reconcile_tokens(res, actual_input: 350, actual_output: 250)
    assert_equal 600, budget.spent_tokens
    assert_equal 0, budget.reserved_tokens
    assert_equal 400, budget.remaining_tokens

    # Cannot exceed remaining tokens
    res2 = budget.reserve_tokens(input: 300, requested_output: 500)
    assert_equal 100, res2.output_cap
    budget.reconcile_tokens(res2, actual_input: 300, actual_output: 100)
    assert budget.limit_met?

    assert_raises(TLRuby::Agent::Budget::LimitExceeded) do
      budget.reserve_tokens(input: 10, requested_output: 10)
    end
  end

  def test_global_writer_lease_allows_only_read_only_children_while_held
    budget = TLRuby::Agent::Budget.new
    budget.with_writer("ptc-1") do
      assert budget.writer_held?
      assert_raises(TLRuby::Agent::Budget::WriterConflict) do
        budget.with_writer("child-2") { nil }
      end
    end
    refute budget.writer_held?
  end
end
