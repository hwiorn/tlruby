# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/auto_poke"

class AutoPokeModTest < Minitest::Test
  def test_poke_toggle_and_bounds
    kernel = TLRuby::Kernel.new
    mod = TLRuby::Mods::AutoPoke.new(enabled: true, max_pokes: 2)
    kernel.load(mod)
    assert_same mod, kernel.service("auto_poke")

    assert_includes mod.handle_command("on"), "ON"
    p1 = mod.next_poke(stop_reason: "stop", pending_todos: 3)
    assert_includes p1, "1/2"
    p2 = mod.next_poke(stop_reason: "stop", pending_todos: 2)
    assert_includes p2, "2/2"
    # Capped at max_pokes
    assert_nil mod.next_poke(stop_reason: "stop", pending_todos: 1)
    assert_equal "poke:ON(2/2)", mod.status_badge

    assert_includes mod.handle_command("off"), "OFF"
    assert_equal 0, mod.poke_count
  end

  def test_error_turn_does_not_poke
    mod = TLRuby::Mods::AutoPoke.new(enabled: true, max_pokes: 3)
    assert_nil mod.next_poke(stop_reason: "error", pending_todos: 2)
    assert_nil mod.next_poke(stop_reason: "aborted", pending_todos: 2)
    assert_nil mod.next_poke(stop_reason: "stop", pending_todos: 2, budget_exceeded: true)
  end

  def test_cancel_stops_auto_poke
    mod = TLRuby::Mods::AutoPoke.new(enabled: true, max_pokes: 3)
    refute_nil mod.next_poke(stop_reason: "stop", pending_todos: 1)
    mod.cancel!
    assert_equal 0, mod.poke_count
  end
end
