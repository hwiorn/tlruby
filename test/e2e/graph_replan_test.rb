# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/todo/graph"

class GraphReplanE2ETest < Minitest::Test
  def test_replanning_invalidates_changed_nodes_and_their_transitive_dependents_only
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      graph = TLRuby::Todo::Graph.new(
        budget: budget, children: children, parent_session_id: "rp1", generation: 1,
        nodes: [
          TLRuby::Todo::Graph::Node.new(id: "a", title: "A v1"),
          TLRuby::Todo::Graph::Node.new(id: "b", title: "B", depends_on: ["a"]),
          TLRuby::Todo::Graph::Node.new(id: "c", title: "C", depends_on: ["b"]),
          TLRuby::Todo::Graph::Node.new(id: "d", title: "D unrelated")
        ]
      )
      graph.run(worker: ->(n, _t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: n.title) }, verifier: ->(_n, _o) { true })

      invalidated = graph.replan([
        TLRuby::Todo::Graph::Node.new(id: "a", title: "A v2"),
        TLRuby::Todo::Graph::Node.new(id: "b", title: "B", depends_on: ["a"]),
        TLRuby::Todo::Graph::Node.new(id: "c", title: "C", depends_on: ["b"]),
        TLRuby::Todo::Graph::Node.new(id: "d", title: "D unrelated")
      ])
      assert_equal %w[a b c], invalidated.sort
      assert_equal :verified, graph.status_of("d")
    end
  end

  def test_graph_additions_and_cosmetic_reordering_preserve_verified_work
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      graph = TLRuby::Todo::Graph.new(
        budget: budget, children: children, parent_session_id: "rp2", generation: 1,
        nodes: [
          TLRuby::Todo::Graph::Node.new(id: "a", title: "A"),
          TLRuby::Todo::Graph::Node.new(id: "b", title: "B")
        ]
      )
      graph.run(worker: ->(n, _t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: n.title) }, verifier: ->(_n, _o) { true })

      invalidated = graph.replan([
        TLRuby::Todo::Graph::Node.new(id: "b", title: "B"),
        TLRuby::Todo::Graph::Node.new(id: "a", title: "A"),
        TLRuby::Todo::Graph::Node.new(id: "c", title: "C new")
      ])
      assert_equal ["c"], invalidated
      assert_equal :verified, graph.status_of("a")
      assert_equal :verified, graph.status_of("b")
      assert_equal :pending, graph.status_of("c")
    end
  end

  def test_a_stale_child_or_verifier_cannot_complete_a_replanned_node
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      graph = TLRuby::Todo::Graph.new(
        budget: budget, children: children, parent_session_id: "rp3", generation: 1,
        nodes: [TLRuby::Todo::Graph::Node.new(id: "a", title: "A v1")]
      )
      inc1 = graph.incarnation_of("a")
      graph.replan([TLRuby::Todo::Graph::Node.new(id: "a", title: "A v2")])
      inc2 = graph.incarnation_of("a")
      assert_operator inc2, :>, inc1
      assert_equal :pending, graph.status_of("a")
    end
  end

  def test_reopen_keeps_selective_invalidation_without_replaying_old_commands
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      graph = TLRuby::Todo::Graph.new(
        budget: budget, children: children, parent_session_id: "rp4", generation: 1,
        nodes: [
          TLRuby::Todo::Graph::Node.new(id: "keep", title: "Keep"),
          TLRuby::Todo::Graph::Node.new(id: "redo", title: "Redo v1")
        ]
      )
      graph.run(worker: ->(n, _t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: n.title) }, verifier: ->(_n, _o) { true })
      graph.replan([
        TLRuby::Todo::Graph::Node.new(id: "keep", title: "Keep"),
        TLRuby::Todo::Graph::Node.new(id: "redo", title: "Redo v2")
      ])

      ran = []
      graph.run(worker: ->(n, _t) { ran << n.id; TLRuby::Agent::Children::Outcome.new(state: :completed, text: n.title) }, verifier: ->(_n, _o) { true })
      assert_equal ["redo"], ran
    end
  end

  def test_replan_failure_leaves_the_previous_revision_intact
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      graph = TLRuby::Todo::Graph.new(
        budget: budget, children: children, parent_session_id: "rp5", generation: 1,
        nodes: [TLRuby::Todo::Graph::Node.new(id: "a", title: "A")]
      )
      graph.run(worker: ->(n, _t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: n.title) }, verifier: ->(_n, _o) { true })

      assert_raises(TLRuby::Todo::Graph::InvalidGraph) do
        graph.replan([
          TLRuby::Todo::Graph::Node.new(id: "a", title: "A", depends_on: ["b"]),
          TLRuby::Todo::Graph::Node.new(id: "b", title: "B", depends_on: ["a"])
        ])
      end
      assert_equal :verified, graph.status_of("a")
    end
  end
end
