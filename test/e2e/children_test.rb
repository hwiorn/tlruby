# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/tools/subagent"

class ChildrenE2ETest < Minitest::Test
  def test_root_submit_validates_assignment_resolves_model_and_reports_in_order
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir,
                                             allowed_models: %w[anthropic/claude-sonnet-4-5 openai/gpt-4.1])
      order = []
      t1 = children.submit(
        assignment: "inspect module A",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "call-a",
        requested_model: "anthropic/claude-sonnet-4-5",
        requested_thinking: "medium",
        runner: lambda do |ticket|
          sleep 0.05
          order << ticket.id
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "result-A", changed_paths: ["a.rb"])
        end
      )
      t2 = children.submit(
        assignment: "inspect module B",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 1,
        caller_id: "call-b",
        requested_model: "openai/gpt-4.1",
        requested_thinking: "high",
        runner: lambda do |ticket|
          order << ticket.id
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "result-B", changed_paths: [])
        end
      )

      refute_equal t1.id, t2.id
      assert_includes t1.id, "t1-c0"
      assert_includes t2.id, "t1-c1"
      assert_equal "anthropic/claude-sonnet-4-5", t1.effective_model
      assert_equal "openai/gpt-4.1", t2.effective_model

      results = children.await_all([t1, t2])
      assert_equal [t1.id, t2.id], results.map(&:ticket_id)
      assert_equal %w[result-A result-B], results.map(&:text)
      assert_equal [:completed, :completed], results.map(&:state)
    end
  end

  def test_failed_child_is_not_reported_as_success_and_output_is_bounded_and_redacted
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir, max_result_bytes: 120)
      ticket = children.submit(
        assignment: "failing job",
        parent_session_id: "sess-1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c1",
        runner: lambda do |_t|
          TLRuby::Agent::Children::Outcome.new(
            state: :failed,
            text: "error with sk-ant-api03-SECRETTOKEN1234567890 #{"x" * 300}",
            reason: "boom"
          )
        end
      )
      outcome = children.await(ticket)
      assert_equal :failed, outcome.state
      refute outcome.success?
      refute_includes outcome.text, "SECRETTOKEN1234567890"
      assert_operator outcome.text.bytesize, :<=, 160
    end
  end

  def test_subagent_tool_ignores_untrusted_model_limits_cwd_and_privileges
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 2, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      seen_cwd = nil
      seen_depth = nil
      tool = TLRuby::Tools::Subagent.new(
        children: children,
        cwd: dir,
        parent_session_id: "sess-root",
        generation: 1,
        runner: lambda do |ticket|
          seen_cwd = ticket.cwd
          seen_depth = ticket.depth
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "safe-ok")
        end
      )
      result = tool.execute(
        {
          "assignment" => "summarize files",
          "cwd" => "/etc",
          "depth" => 0,
          "max_active" => 999,
          "privileges" => "root"
        },
        signal: nil
      )
      refute result.is_error
      assert_equal dir, seen_cwd
      assert_equal 1, seen_depth
      assert_includes result.content.first.text, "safe-ok"
    end
  end
end
