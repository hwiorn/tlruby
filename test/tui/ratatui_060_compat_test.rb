# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/tui/compat"
require "tlruby/tui/scrollbar"

class Ratatui060CompatTest < Minitest::Test
  def test_gemspec_accepts_both_0_5_1_and_0_6_0
    spec = Gem::Specification.load(File.expand_path("../../tlruby.gemspec", __dir__))
    dep = spec.dependencies.find { |d| d.name == "ratatui-rb" }
    refute_nil dep
    assert dep.match?("ratatui-rb", "0.5.1")
    assert dep.match?("ratatui-rb", "0.6.0")
    refute dep.match?("ratatui-rb", "0.7.0")
  end

  def test_compat_summary_reports_capabilities_cleanly
    info = TLRuby::TUI::Compat.summary
    assert_kind_of String, info[:version]
    %i[native_mouse_motion synchronized_draw frame_cells cell_diff_metadata scrollbar_widget table_widget].each do |key|
      assert_includes [true, false], info[key], "expected boolean for #{key}"
    end
    assert_kind_of Hash, info[:extensions]
    assert_equal %i[spinner textarea tui_widgets interact tachyonfx image], info[:extensions].keys
  end

  def test_scrollbar_native_state_and_render_when_supported
    if TLRuby::TUI::Compat.scrollbar_widget?
      st = TLRuby::TUI::Scrollbar.state(total: 20, visible: 5, offset: 4)
      refute_nil st
      assert_equal 4, st.get_position
      assert_nil TLRuby::TUI::Scrollbar.state(total: 5, visible: 5, offset: 0)

      rect = Ratatui::Rect.new(0, 0, 1, 5)
      buf = Ratatui::Buffer.empty(rect)
      assert TLRuby::TUI::Scrollbar.render(rect, buf, total: 20, visible: 5, offset: 4)
      refute TLRuby::TUI::Scrollbar.render(rect, buf, total: 5, visible: 5, offset: 0)

      term = Ratatui::Terminal.test(10, 6)
      called = false
      term.draw do |frame|
        called = TLRuby::TUI::Scrollbar.render(rect, frame, total: 20, visible: 5, offset: 2)
      end
      assert called
    else
      assert_nil TLRuby::TUI::Scrollbar.state(total: 20, visible: 5, offset: 4)
    end
  end
end
