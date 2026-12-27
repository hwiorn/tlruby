# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/tools/subagent"
require "tlruby/ptc/runner"

class DynamicLoopE2ETest < Minitest::Test
  def test_ptc_branches_on_real_child_results_and_uses_the_shared_scheduler
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      tool = TLRuby::Tools::Subagent.new(
        children: children, cwd: dir, parent_session_id: "sess-d1", generation: 1,
        runner: lambda do |t|
          text = t.assignment.include?("probe") ? "branch-B" : "final-from-#{t.assignment}"
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: text, tokens: 40)
        end
      )
      runner = TLRuby::PTC::Runner.new(budget: budget, broker: lambda do |name, args|
        raise "unexpected #{name}" unless name == "subagent"

        res = tool.execute(args, signal: nil)
        raise res.content.first.text if res.is_error

        res.content.first.text
      end)

      program = <<~RUBY
        first = call_tool("subagent", { "assignment" => "probe" })
        call_tool("subagent", { "assignment" => first })
      RUBY
      out = runner.run(program)
      assert out.success?, out.error
      assert_equal "final-from-branch-B", out.value
      assert_equal 2, budget.submissions
      assert_equal 80, budget.spent_tokens
    end
  end

  def test_dynamic_cancel_drains_the_running_and_waiting_children
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 1, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      entered = Thread::Queue.new
      t1 = children.submit(
        assignment: "step 1", parent_session_id: "sess-dc", generation: 1, turn: 1, call_ordinal: 0, caller_id: "c0",
        runner: lambda do |t|
          entered << true
          sleep 0.02 until t.cancelled?
          TLRuby::Agent::Children::Outcome.new(state: :stopped, text: "stopped", reason: "cancelled")
        end
      )
      t2 = children.submit(
        assignment: "step 2", parent_session_id: "sess-dc", generation: 1, turn: 1, call_ordinal: 1, caller_id: "c1",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "never") }
      )
      entered.pop
      children.cancel_generation(1, reason: "parent cancelled")
      assert_equal [:stopped, :stopped], children.await_all([t1, t2]).map(&:state)
      assert_equal 0, budget.active_children
    end
  end

  def test_dynamic_repetition_spans_program_calls_and_child_sessions
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_submissions: 3)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      3.times do |i|
        t = children.submit(
          assignment: "repeat #{i}", parent_session_id: "sess-rep", generation: 1, turn: 1, call_ordinal: i, caller_id: "r#{i}",
          runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "same") }
        )
        children.await(t)
      end
      assert_raises(TLRuby::Agent::Budget::LimitExceeded) do
        children.submit(
          assignment: "repeat 4", parent_session_id: "sess-rep", generation: 1, turn: 2, call_ordinal: 0, caller_id: "r4",
          runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "no") }
        )
      end
    end
  end

  def test_dynamic_child_failure_selects_the_error_branch_once
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      attempts = 0
      tool = TLRuby::Tools::Subagent.new(
        children: children, cwd: dir, parent_session_id: "sess-df", generation: 1,
        runner: lambda do |t|
          attempts += 1
          if t.assignment == "risky"
            TLRuby::Agent::Children::Outcome.new(state: :failed, text: "boom", reason: "err")
          else
            TLRuby::Agent::Children::Outcome.new(state: :completed, text: "recovered")
          end
        end
      )
      runner = TLRuby::PTC::Runner.new(budget: budget, broker: lambda do |_name, args|
        res = tool.execute(args, signal: nil)
        raise res.content.first.text if res.is_error

        res.content.first.text
      end)
      program = <<~RUBY
        begin
          call_tool("subagent", { "assignment" => "risky" })
        rescue => e
          call_tool("subagent", { "assignment" => "fallback" })
        end
      RUBY
      out = runner.run(program)
      assert out.success?, out.error
      assert_equal "recovered", out.value
      assert_equal 2, attempts
    end
  end

  def test_dynamic_requests_obey_shared_authority_and_admission_limits
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_tokens: 150)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir,
                                             allowed_models: %w[anthropic/claude-sonnet-4-5],
                                             default_model: "anthropic/claude-sonnet-4-5")
      tool = TLRuby::Tools::Subagent.new(
        children: children, cwd: dir, parent_session_id: "sess-da", generation: 1, read_only: true,
        runner: lambda do |t|
          assert t.read_only
          assert_equal "anthropic/claude-sonnet-4-5", t.effective_model
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "ok", tokens: 150)
        end
      )
      res = tool.execute({ "assignment" => "work", "model" => "forbidden/x", "read_only" => false }, signal: nil)
      refute res.is_error
      assert budget.limit_met?
      res2 = tool.execute({ "assignment" => "over cap" }, signal: nil)
      assert res2.is_error
    end
  end
end
