# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/todo/graph"

class GraphE2ETest < Minitest::Test
  def test_validates_graph_executes_by_dependency_and_releases_slot_before_verification
    Dir.mktmpdir do |dir|
      # Rejects cycles, self-edges, duplicates, missing deps
      assert_raises(TLRuby::Todo::Graph::InvalidGraph) do
        TLRuby::Todo::Graph.validate([
          TLRuby::Todo::Graph::Node.new(id: "a", title: "A", depends_on: ["a"])
        ])
      end
      assert_raises(TLRuby::Todo::Graph::InvalidGraph) do
        TLRuby::Todo::Graph.validate([
          TLRuby::Todo::Graph::Node.new(id: "a", title: "A", depends_on: ["b"]),
          TLRuby::Todo::Graph::Node.new(id: "b", title: "B", depends_on: ["a"])
        ])
      end
      assert_raises(TLRuby::Todo::Graph::InvalidGraph) do
        TLRuby::Todo::Graph.validate([
          TLRuby::Todo::Graph::Node.new(id: "a", title: "A", depends_on: ["missing"])
        ])
      end

      budget = TLRuby::Agent::Budget.new(max_active: 2, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      order = []
      slot_during_verify = nil

      graph = TLRuby::Todo::Graph.new(
        budget: budget,
        children: children,
        parent_session_id: "sess-g1",
        generation: 1,
        nodes: [
          TLRuby::Todo::Graph::Node.new(id: "n1", title: "Build"),
          TLRuby::Todo::Graph::Node.new(id: "n2", title: "Test", depends_on: ["n1"]),
          TLRuby::Todo::Graph::Node.new(id: "n3", title: "Lint")
        ]
      )

      result = graph.run(
        worker: lambda do |node, _ticket|
          order << "work:#{node.id}"
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "done-#{node.id}")
        end,
        verifier: lambda do |node, _outcome|
          slot_during_verify = budget.active_children if node.id == "n2"
          order << "verify:#{node.id}"
          true
        end
      )

      assert_equal :completed, result.state
      assert_operator order.index("verify:n1"), :<, order.index("work:n2")
      assert_equal 0, slot_during_verify
    end
  end
end
