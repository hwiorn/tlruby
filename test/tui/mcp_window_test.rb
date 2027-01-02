# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/mcp/status"
require "tlruby/tui/windows"

class McpPickerTest < Minitest::Test
  class Servers
    attr_accessor :statuses
    attr_reader :calls

    def initialize
      @statuses = []
      @calls = []
    end

    def question = nil
    def folder = nil
    def definition(_name) = nil

    def reconnect(name)
      @calls << [:reconnect, name]
      true
    end

    def disable(name)
      @calls << [:disable, name]
      true
    end

    def enable(name)
      @calls << [:enable, name]
      true
    end

    def logged_out(name)
      @calls << [:logged_out, name]
      true
    end
  end

  def setup
    @servers = Servers.new
    @window = TLRuby::TUI::McpWindow.new(@servers) { flunk "no consent pending" }
    @window.resize(80, 20)
  end

  def server(name, state = :connected, tools: [], error: nil)
    TLRuby::MCP::Status.new(name, "profile", state, tools, error, false)
  end

  def text = @window.rows.map { |row| row.map(&:first).join }.join("\n")

  def key(name) = @window.perform("tui.select.#{name}")

  def panel(strength)
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }, strength: strength)
    TLRuby::TUI::McpWindow::Panel.new(@window, keys: TLRuby::TUI::Keybindings.new,
                                              effects: TLRuby::TUI::Effects.new(motion), mouse: true)
  end

  def test_a_server_that_connects_turns_until_it_has
    moving = panel("subtle")
    @servers.statuses = [server("alpha", :connecting)]
    @window.refresh
    before = text
    assert_in_delta 1.0, moving.due(1.0)
    assert moving.tick(1.0)
    refute_equal before, text
    assert_includes text, "connecting"
    refute moving.tick(1.01), "it turned twice in one step"
    assert_operator moving.due(1.01), :>, 1.01

    @servers.statuses = [server("alpha")]
    @window.refresh
    refute moving.tick(2.0)
    assert_nil moving.due(2.0)
  end

  def test_a_server_that_connects_stands_still_without_motion
    still = panel("off")
    @servers.statuses = [server("alpha", :connecting)]
    @window.refresh
    refute still.tick(1.0)
    assert_nil still.due(1.0)
  end

  def test_identity_survives_a_status_change_search_and_a_round_trip
    assert_includes text, "No MCP servers"
    @servers.statuses = [server("alpha"), server("beta", :connecting), server("gamma")]
    assert @window.refresh
    assert_equal "beta", @window.selected.value
    key("down")
    assert_equal "alpha", @window.selected.value
    @servers.statuses = [server("alpha"), server("beta"), server("gamma")]
    assert @window.refresh
    assert_equal "alpha", @window.selected.value
    refute @window.refresh

    @window.type("gam")
    key("confirm")
    @servers.statuses = [server("alpha"), server("beta"), server("gamma", :failed, error: "token=private\e[2J")]
    @window.refresh
    assert_includes text, "gamma"
    assert_includes text, "Last error"
    refute_match(/private|\e/, text)
    key("confirm")
    assert_equal [[:reconnect, "gamma"]], @servers.calls
    assert_equal :handled, key("cancel")
    assert_equal "gamma", @window.selected.value
    refute_includes text, "alpha"
    assert_equal :cancelled, key("cancel")
  end

  def test_disappearing_selection_does_not_act_on_another_server
    @servers.statuses = [server("alpha"), server("bravo")]
    @window.refresh
    key("confirm")
    @servers.statuses = [server("bravo")]
    key("confirm")
    assert_empty @servers.calls
    assert_includes text, "bravo"
    refute_includes text, "alpha"
  end

  def test_switches_in_place_and_offers_all_tools_even_on_a_small_screen
    @servers.statuses = [server("alpha", :disabled)]
    @window.refresh
    key("confirm")
    assert_includes text, "Enable"
    key("confirm")
    assert_equal [[:enable, "alpha"]], @servers.calls

    @servers.statuses = [server("alpha", tools: Array.new(25) { |n| "tool#{n}" })]
    @window.refresh
    assert_includes text, "25 tools"
    assert_includes text, "Disable"
    4.times do
      break if @window.selected.title == "View tools"

      key("down")
    end
    assert_equal "View tools", @window.selected.title
    key("confirm")
    @window.resize(32, 6)
    @window.type("tool24")
    assert_includes text, "tool24"
    assert_equal :handled, key("cancel")
    assert_equal "View tools", @window.selected.title
    assert_equal :handled, key("cancel")
    assert_equal "alpha", @window.selected.value
  end
end
