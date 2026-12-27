# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/tui/held_input"

class HeldInputTest < Minitest::Test
  def test_held_input_queue_and_recall
    held = TLRuby::TUI::HeldInput.new
    assert held.empty?
    assert_nil held.badge

    refute held.enqueue("   ")
    assert held.enqueue("first follow-up")
    assert held.enqueue("second follow-up")
    assert_equal 2, held.size
    assert_equal "Held(2): first follow-up", held.badge

    assert_equal "second follow-up", held.recall_last
    assert_equal 1, held.size

    held.clear!
    assert held.empty?
  end

  def test_held_input_fifo_vs_steer
    held = TLRuby::TUI::HeldInput.new
    held.enqueue("step A")
    held.enqueue("step B")
    held.enqueue("urgent steer")

    assert_equal "urgent steer", held.steer_latest
    assert_equal "step A", held.dequeue
    assert_equal "step B", held.dequeue
    assert_nil held.dequeue
  end

  def test_abort_preserves_held_input
    held = TLRuby::TUI::HeldInput.new
    held.enqueue("\e[31mkeep me\e[0m")
    preserved = held.on_abort
    assert_equal 1, preserved.size
    assert_equal "Held(1): keep me", held.badge
  end
end
