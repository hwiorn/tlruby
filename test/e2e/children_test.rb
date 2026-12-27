# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/tools/subagent"
require_relative "../support/fake_llm"
require_relative "../support/approved_operations"

class ChildrenE2ETest < Minitest::Test
  include ApprovedOperations

  def test_six_children_run_four_at_a_time_and_return_in_call_order
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      gate = Thread::Queue.new
      started = Thread::Queue.new

      tickets = Array.new(6) do |i|
        children.submit(
          assignment: "research topic #{i}",
          parent_session_id: "sess-1",
          generation: 1,
          turn: 1,
          call_ordinal: i,
          caller_id: "c#{i}",
          runner: lambda do |_t|
            started << i
            gate.pop
            sleep(0.01 * (5 - i))
            TLRuby::Agent::Children::Outcome.new(state: :completed, text: "answer-#{i}")
          end
        )
      end

      4.times { started.pop }
      sleep 0.03
      assert_equal 4, budget.active_children
      assert_equal 2, children.queued_count

      6.times { gate << :go }
      results = children.await_all(tickets)
      assert_equal (0..5).map { |i| "answer-#{i}" }, results.map(&:text)
      assert_equal tickets.map(&:id), results.map(&:ticket_id)

      # Also verify real print CLI sends the subagent tool and returns all six results
      calls = Array.new(6) { |i| ["sub-#{i}", "subagent", { assignment: "cli topic #{i}" }] }
      calls.each { |_id, name, arguments| approve_operation(dir, dir, name, arguments) }
      child_replies = Array.new(6) { |i| FakeLLM.reply(FakeLLM.text_events("real-child-answer-#{i}")) }
      FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(*calls)), *child_replies, FakeLLM.reply(FakeLLM.text_events("all six done"))) do |url, server|
        out, err, status = FakeLLM.tlruby(url, "-p", "run six", home: dir, chdir: dir)
        assert_equal 0, status.exitstatus, err
        assert_equal "all six done\n", out
        assert_equal 8, server.requests.size
        final_req = server.requests.last.json.to_json
        assert_includes final_req, "real-child-answer-"
      end
    end
  end

  def test_bad_assignments_do_not_create_children
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      ["", "   ", "x" * 40_000].each do |bad|
        assert_raises(TLRuby::Agent::Children::InvalidAssignment) do
          children.submit(
            assignment: bad,
            parent_session_id: "sess-1",
            generation: 1,
            turn: 1,
            call_ordinal: 0,
            caller_id: "bad",
            runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "never") }
          )
        end
      end
      assert_equal 0, budget.submissions
      assert_empty children.rows
    end
  end

  def test_child_results_belong_to_one_parent_turn
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      t1 = children.submit(
        assignment: "turn 1 work",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "same-provider-id",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "turn-1") }
      )
      t2 = children.submit(
        assignment: "turn 2 work",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 2,
        call_ordinal: 0,
        caller_id: "same-provider-id",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "turn-2") }
      )

      refute_equal t1.id, t2.id
      refute_equal t1.session_id, t2.session_id
      assert_equal "turn-1", children.await(t1).text
      assert_equal "turn-2", children.await(t2).text
    end
  end

  def test_a_failed_child_frees_a_slot_and_returns_its_reason
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 1, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      failing = children.submit(
        assignment: "broken child",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        runner: lambda do |_t|
          TLRuby::Agent::Children::Outcome.new(
            state: :failed,
            text: "failed with sk-ant-api03-SECRET1234567890",
            reason: "upstream timeout"
          )
        end
      )
      sibling = children.submit(
        assignment: "healthy sibling",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 1,
        caller_id: "c1",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "sibling-ok") }
      )

      o_fail = children.await(failing)
      o_ok = children.await(sibling)
      refute o_fail.success?
      assert_equal :failed, o_fail.state
      assert_equal "upstream timeout", o_fail.reason
      refute_includes o_fail.text, "SECRET1234567890"
      assert o_ok.success?
      assert_equal "sibling-ok", o_ok.text
      assert_equal 0, budget.active_children
    end
  end
end
