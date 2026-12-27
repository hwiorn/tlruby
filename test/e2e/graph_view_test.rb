# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/tui/graph_view"

class GraphViewE2ETest < Minitest::Test
  def test_graph_view_renders_marks_sanitizes_clips_and_stops_redraw_at_rest
    snap = TLRuby::TUI::GraphView::Snapshot.new(
      nodes: [
        TLRuby::TUI::GraphView::Item.new(id: "n1", title: "Build\e[31m app", state: :verified, depends_on: []),
        TLRuby::TUI::GraphView::Item.new(id: "n2", title: "Run very long integration suite name", state: :running, depends_on: ["n1"])
      ],
      visible: true,
      paused: false
    )

    view = TLRuby::TUI::GraphView.new(effects_enabled: true)
    lines0 = view.render(snap, width: 32, elapsed: 0.0)
    lines1 = view.render(snap, width: 32, elapsed: 0.5)
    assert_equal 2, lines0.size
    lines0.each { |l| assert_operator l.length, :<=, 32 }
    refute_includes lines0.first, "\e"
    refute_equal lines0[1], lines1[1]
    assert view.needs_redraw?(snap)

    # Motion off -> static fallback & no redraw
    still = TLRuby::TUI::GraphView.new(effects_enabled: false)
    assert_equal still.render(snap, width: 32, elapsed: 0.0), still.render(snap, width: 32, elapsed: 0.5)
    refute still.needs_redraw?(snap)

    # Hidden or paused -> no redraw
    hidden = TLRuby::TUI::GraphView::Snapshot.new(nodes: snap.nodes, visible: false, paused: false)
    paused = TLRuby::TUI::GraphView::Snapshot.new(nodes: snap.nodes, visible: true, paused: true)
    refute view.needs_redraw?(hidden)
    refute view.needs_redraw?(paused)
  end
end
