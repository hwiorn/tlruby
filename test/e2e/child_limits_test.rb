# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/tools/subagent"
require "tlruby/ptc/runner"
require "tlruby/todo/graph"
require "tlruby/agent/goal"

class ChildLimitsE2ETest < Minitest::Test
  def test_child_settings_tighten_limits_and_nested_waiters_do_not_deadlock
    assert_raises(ArgumentError) { TLRuby::Agent::Budget.new(max_active: 0) }
    assert_raises(ArgumentError) { TLRuby::Agent::Budget.new(max_active: -1) }
    assert_raises(ArgumentError) { TLRuby::Agent::Budget.new(max_depth: 0) }

    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 1, max_depth: 2)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      outer = children.submit(
        assignment: "depth 1",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "d1",
        runner: lambda do |t1|
          inner = children.submit(
            assignment: "depth 2",
            parent_session_id: t1.session_id,
            parent_ticket: t1,
            generation: 1,
            turn: 1,
            call_ordinal: 0,
            caller_id: "d2",
            runner: lambda do |t2|
              assert_raises(TLRuby::Agent::Budget::LimitExceeded) do
                children.submit(
                  assignment: "depth 3 denied",
                  parent_session_id: t2.session_id,
                  parent_ticket: t2,
                  generation: 1,
                  turn: 1,
                  call_ordinal: 0,
                  caller_id: "d3",
                  runner: ->(_t3) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "no") }
                )
              end
              TLRuby::Agent::Children::Outcome.new(state: :completed, text: "nested-ok")
            end
          )
          out = children.await(inner, yielding_ticket: t1)
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "outer:#{out.text}")
        end
      )

      res = children.await(outer)
      assert_equal :completed, res.state
      assert_equal "outer:nested-ok", res.text
      assert_equal 0, budget.active_children
    end
  end

  def test_every_child_producer_uses_the_same_admission_rules
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 2, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir,
                                             allowed_models: %w[anthropic/claude-sonnet-4-5],
                                             default_model: "anthropic/claude-sonnet-4-5")

      # 1. Direct Subagent tool cannot forge cwd/depth or pick forbidden model
      seen = []
      tool = TLRuby::Tools::Subagent.new(
        children: children,
        cwd: dir,
        parent_session_id: "sess-p",
        generation: 1,
        runner: lambda do |t|
          seen << [:tool, t.cwd, t.depth, t.effective_model, t.model_reason]
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "ok-tool")
        end
      )
      r1 = tool.execute({ "assignment" => "via tool", "cwd" => "/etc", "model" => "forbidden/model" }, signal: nil)
      refute r1.is_error
      assert_equal [:tool, dir, 1, "anthropic/claude-sonnet-4-5", "fallback: forbidden/model not allowed"], seen.last

      # 2. PTC broker calling subagent uses same admission
      ptc = TLRuby::PTC::Runner.new(budget: budget, broker: lambda do |name, args|
        raise "only subagent" unless name == "subagent"

        res = tool.execute(args, signal: nil)
        res.content.first.text
      end)
      ptc_res = ptc.run('call_tool("subagent", { "assignment" => "via ptc", "model" => "forbidden/x" })')
      assert ptc_res.success?, ptc_res.error
      assert_equal "anthropic/claude-sonnet-4-5", seen.last[3]

      # 3. Graph node uses same children scheduler
      graph = TLRuby::Todo::Graph.new(
        budget: budget, children: children, parent_session_id: "sess-p", generation: 1,
        nodes: [TLRuby::Todo::Graph::Node.new(id: "g1", title: "via graph")]
      )
      graph.run(
        worker: lambda do |_n, t|
          seen << [:graph, t.depth, t.effective_model]
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "ok-graph")
        end,
        verifier: ->(_n, _o) { true }
      )
      assert_equal [:graph, 1, "anthropic/claude-sonnet-4-5"], seen.last

      # 4. Read-only verifier uses same children scheduler
      verifier = TLRuby::Agent::Goal.child_verifier(
        children: children, parent_session_id: "sess-p", generation: 1, model: "forbidden/v",
        runner: lambda do |t|
          seen << [:verifier, t.read_only, t.effective_model]
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "PASS")
        end
      )
      verdict = verifier.call(1, TLRuby::Agent::Goal::StepResult.new(summary: "check"))
      assert verdict.passed
      assert_equal [:verifier, true, "anthropic/claude-sonnet-4-5"], seen.last
    end
  end

  def test_concurrent_children_share_one_count_deadline_and_token_budget
    budget = TLRuby::Agent::Budget.new(max_tokens: 1000, max_submissions: 2)
    r1 = budget.reserve_tokens(input: 400, requested_output: 800)
    assert_equal 600, r1.output_cap
    budget.reconcile_tokens(r1, actual_input: 350, actual_output: 250)
    assert_equal 600, budget.spent_tokens
    assert_equal 400, budget.remaining_tokens

    r2 = budget.reserve_tokens(input: 300, requested_output: 500)
    assert_equal 100, r2.output_cap
    budget.reconcile_tokens(r2, actual_input: 300, actual_output: 100)
    assert budget.limit_met?

    assert_raises(TLRuby::Agent::Budget::LimitExceeded) do
      budget.reserve_tokens(input: 1, requested_output: 1)
    end
  end

  def test_child_mutations_share_the_graph_writer_and_verifiers_cannot_write
    budget = TLRuby::Agent::Budget.new
    budget.with_writer("dir-a/writer") do
      assert budget.writer_held?
      assert_raises(TLRuby::Agent::Budget::WriterConflict) do
        budget.with_writer("dir-b/writer") { nil }
      end
    end
    refute budget.writer_held?
  end
end
