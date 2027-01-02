# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/tui/compat"
require "tlruby/tui/scrollbar"

class Ratatui060CompatTest < Minitest::Test
  def test_gemspec_requires_0_6_4_and_extensions
    spec = Gem::Specification.load(File.expand_path("../../tlruby.gemspec", __dir__))
    dep = spec.dependencies.find { |d| d.name == "ratatui-rb" }
    refute_nil dep
    refute dep.match?("ratatui-rb", "0.6.1")
    assert dep.match?("ratatui-rb", "0.6.4")
    refute dep.match?("ratatui-rb", "0.7.0")
    %w[ratatui-spinner ratatui-textarea ratatui-tui-widgets ratatui-interact ratatui-tachyonfx ratatui-image].each do |ext|
      ext_dep = spec.dependencies.find { |d| d.name == ext }
      refute_nil ext_dep, "expected dependency on #{ext}"
      assert ext_dep.match?(ext, "0.1.0")
    end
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
