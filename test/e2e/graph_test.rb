# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/todo/graph"

class GraphE2ETest < Minitest::Test
  def test_five_tasks_run_only_after_their_prerequisites_verify
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      events = []
      nodes = [
        TLRuby::Todo::Graph::Node.new(id: "r1", title: "Research A"),
        TLRuby::Todo::Graph::Node.new(id: "r2", title: "Research B"),
        TLRuby::Todo::Graph::Node.new(id: "m", title: "Merge", depends_on: %w[r1 r2]),
        TLRuby::Todo::Graph::Node.new(id: "w1", title: "Write X", depends_on: %w[m]),
        TLRuby::Todo::Graph::Node.new(id: "w2", title: "Write Y", depends_on: %w[m])
      ]
      graph = TLRuby::Todo::Graph.new(budget: budget, children: children, parent_session_id: "g5", generation: 1, nodes: nodes)
      res = graph.run(
        worker: lambda do |n, t|
          events << "work:#{n.id}:#{t.session_id}"
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "done-#{n.id}")
        end,
        verifier: lambda do |n, _o|
          events << "verify:#{n.id}"
          true
        end
      )
      assert_equal :completed, res.state
      assert_operator events.index("verify:r1"), :<, events.index { |e| e.start_with?("work:m:") }
      assert_operator events.index("verify:r2"), :<, events.index { |e| e.start_with?("work:m:") }
      assert_operator events.index("verify:m"), :<, events.index { |e| e.start_with?("work:w1:") }
      assert_operator events.index("verify:m"), :<, events.index { |e| e.start_with?("work:w2:") }
    end
  end

  def test_invalid_graph_never_replaces_the_plan_or_starts_children
    assert_raises(TLRuby::Todo::Graph::InvalidGraph) do
      TLRuby::Todo::Graph.validate([TLRuby::Todo::Graph::Node.new(id: "a", title: "A", depends_on: ["a"])])
    end
    assert_raises(TLRuby::Todo::Graph::InvalidGraph) do
      TLRuby::Todo::Graph.validate([
        TLRuby::Todo::Graph::Node.new(id: "a", title: "A", depends_on: ["b"]),
        TLRuby::Todo::Graph::Node.new(id: "b", title: "B", depends_on: ["a"])
      ])
    end
    assert_raises(TLRuby::Todo::Graph::InvalidGraph) do
      TLRuby::Todo::Graph.validate([
        TLRuby::Todo::Graph::Node.new(id: "a", title: "A"),
        TLRuby::Todo::Graph::Node.new(id: "a", title: "Dup")
      ])
    end
    assert_raises(TLRuby::Todo::Graph::InvalidGraph) do
      TLRuby::Todo::Graph.validate([TLRuby::Todo::Graph::Node.new(id: "a", title: "A", depends_on: ["unknown"])])
    end
  end

  def test_graph_never_releases_dependents_on_missing_or_uncommitted_evidence
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      ran = []
      graph = TLRuby::Todo::Graph.new(
        budget: budget, children: children, parent_session_id: "g-blk", generation: 1,
        nodes: [
          TLRuby::Todo::Graph::Node.new(id: "a", title: "Blocked root"),
          TLRuby::Todo::Graph::Node.new(id: "b", title: "Dependent", depends_on: ["a"]),
          TLRuby::Todo::Graph::Node.new(id: "c", title: "Independent")
        ]
      )
      res = graph.run(
        worker: ->(n, _t) { ran << n.id; TLRuby::Agent::Children::Outcome.new(state: :completed, text: "ok") },
        verifier: ->(n, _o) { n.id != "a" }
      )
      assert_equal :failed, res.state
      assert_equal :failed, graph.status_of("a")
      assert_equal :pending, graph.status_of("b")
      assert_equal :verified, graph.status_of("c")
      refute_includes ran, "b"
    end
  end

  def test_graph_todo_updates_cannot_approve_their_own_nodes
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      graph = TLRuby::Todo::Graph.new(
        budget: budget, children: children, parent_session_id: "g-self", generation: 1,
        nodes: [TLRuby::Todo::Graph::Node.new(id: "n1", title: "Self-claim")]
      )
      res = graph.run(
        worker: ->(_n, _t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "I marked it completed") },
        verifier: ->(_n, _o) { false }
      )
      assert_equal :failed, res.state
      assert_equal :failed, graph.status_of("n1")
    end
  end

  def test_graph_allows_parallel_readers_but_only_one_writer_across_paths
    budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 1)
    budget.with_writer("path/a.rb") do
      assert budget.writer_held?
      assert_raises(TLRuby::Agent::Budget::WriterConflict) do
        budget.with_writer("other/b.rb") { nil }
      end
    end
    refute budget.writer_held?
  end
end
