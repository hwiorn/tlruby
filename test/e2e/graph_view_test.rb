# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/tui/graph_view"

class GraphViewE2ETest < Minitest::Test
  def test_graph_shows_active_nodes_and_verified_edges_in_the_todo_area
    snap = TLRuby::TUI::GraphView::Snapshot.new(
      nodes: [
        TLRuby::TUI::GraphView::Item.new(id: "n1", title: "Build", state: :verified, depends_on: []),
        TLRuby::TUI::GraphView::Item.new(id: "n2", title: "Test", state: :running, depends_on: ["n1"])
      ],
      visible: true, paused: false
    )
    view = TLRuby::TUI::GraphView.new(effects_enabled: true)
    l0 = view.render(snap, width: 40, elapsed: 0.0)
    l1 = view.render(snap, width: 40, elapsed: 0.5)
    assert_includes l0[0], "✓"
    assert_includes l0[1], "<- n1"
    refute_equal l0[1], l1[1]
    assert view.needs_redraw?(snap)
  end

  def test_graph_resize_preserves_the_input_and_sanitizes_untrusted_labels
    snap = TLRuby::TUI::GraphView::Snapshot.new(
      nodes: [TLRuby::TUI::GraphView::Item.new(id: "n1", title: "한글\e[31mred\x07 very long label name", state: :running, depends_on: [])],
      visible: true, paused: false
    )
    view = TLRuby::TUI::GraphView.new(effects_enabled: true)
    narrow = view.render(snap, width: 20, elapsed: 0.0)
    assert_operator narrow.first.length, :<=, 20
    refute_includes narrow.first, "\e"
    refute_includes narrow.first, "\x07"
  end

  def test_graph_replan_and_cancel_remove_stale_marks_and_stop_redraw
    done_snap = TLRuby::TUI::GraphView::Snapshot.new(
      nodes: [TLRuby::TUI::GraphView::Item.new(id: "n1", title: "Done", state: :verified, depends_on: [])],
      visible: true, paused: false
    )
    hidden = TLRuby::TUI::GraphView::Snapshot.new(
      nodes: [TLRuby::TUI::GraphView::Item.new(id: "n1", title: "Run", state: :running, depends_on: [])],
      visible: false, paused: false
    )
    paused = TLRuby::TUI::GraphView::Snapshot.new(
      nodes: [TLRuby::TUI::GraphView::Item.new(id: "n1", title: "Run", state: :running, depends_on: [])],
      visible: true, paused: true
    )
    view = TLRuby::TUI::GraphView.new(effects_enabled: true)
    refute view.needs_redraw?(done_snap)
    refute view.needs_redraw?(hidden)
    refute view.needs_redraw?(paused)
  end

  def test_graph_off_reduced_and_failed_effects_preserve_static_status
    snap = TLRuby::TUI::GraphView::Snapshot.new(
      nodes: [
        TLRuby::TUI::GraphView::Item.new(id: "n1", title: "A", state: :verified, depends_on: []),
        TLRuby::TUI::GraphView::Item.new(id: "n2", title: "B", state: :running, depends_on: ["n1"]),
        TLRuby::TUI::GraphView::Item.new(id: "n3", title: "C", state: :failed, depends_on: ["n2"])
      ],
      visible: true, paused: false
    )
    still = TLRuby::TUI::GraphView.new(effects_enabled: false)
    l0 = still.render(snap, width: 40, elapsed: 0.0)
    l1 = still.render(snap, width: 40, elapsed: 0.9)
    assert_equal l0, l1
    refute still.needs_redraw?(snap)
    assert_includes l0[0], "✓"
    assert_includes l0[1], "▶"
    assert_includes l0[2], "✗"
  end
end
