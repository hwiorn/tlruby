# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/todo/graph"

class GraphReplanE2ETest < Minitest::Test
  def test_replan_invalidates_only_changed_nodes_and_transitive_dependents
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 4, max_depth: 1)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      graph = TLRuby::Todo::Graph.new(
        budget: budget,
        children: children,
        parent_session_id: "sess-rp",
        generation: 1,
        nodes: [
          TLRuby::Todo::Graph::Node.new(id: "a", title: "A v1"),
          TLRuby::Todo::Graph::Node.new(id: "b", title: "B", depends_on: ["a"]),
          TLRuby::Todo::Graph::Node.new(id: "c", title: "C independent")
        ]
      )
      graph.run(
        worker: ->(n, _t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: n.title) },
        verifier: ->(_n, _o) { true }
      )
      assert_equal :verified, graph.status_of("a")
      assert_equal :verified, graph.status_of("b")
      assert_equal :verified, graph.status_of("c")

      # Replan changes A -> invalidates A and transitive dependent B, keeps C verified!
      invalidated = graph.replan([
        TLRuby::Todo::Graph::Node.new(id: "a", title: "A v2"),
        TLRuby::Todo::Graph::Node.new(id: "b", title: "B", depends_on: ["a"]),
        TLRuby::Todo::Graph::Node.new(id: "c", title: "C independent")
      ])
      assert_equal %w[a b], invalidated.sort
      assert_equal :pending, graph.status_of("a")
      assert_equal :pending, graph.status_of("b")
      assert_equal :verified, graph.status_of("c")

      ran = []
      graph.run(
        worker: lambda do |n, _t|
          ran << n.id
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: n.title)
        end,
        verifier: ->(_n, _o) { true }
      )
      assert_equal %w[a b], ran
    end
  end
end
