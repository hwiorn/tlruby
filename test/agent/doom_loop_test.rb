# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/agent/doom_loop"

class DoomLoopTest < Minitest::Test
  def test_detects_interleaved_short_line_hesitation_loop
    sample = <<~TEXT
      바로 확인합니다.

      Checking install status.

      호출합니다.

      지금.

      바로 실행합니다.

      호출합니다.

      지금.

      Emitting the call now.

      호출합니다.

      바로.

      호출합니다.

      지금 실행합니다.

      호출합니다.

      바로.

      Calling.

      호출합니다.

      지금.

      바로.

      호출합니다.

      바로 실행합니다.
    TEXT

    detector = TLRuby::Agent::DoomLoop.new
    verdict = detector.feed_text(sample)
    assert verdict, "expected DoomLoop to trip on interleaved short-line narration loop"
    assert_equal :repetition, verdict.kind
    assert_includes verdict.reason, "line loop"
    assert TLRuby::Agent::DoomLoop.repeated?(sample)
  end

  def test_does_not_trip_on_normal_prose
    prose = (1..25).map { |i| "Step #{i}: verified module behavior and updated tests cleanly." }.join("\n")
    detector = TLRuby::Agent::DoomLoop.new
    assert_nil detector.feed_text(prose)
    refute TLRuby::Agent::DoomLoop.repeated?(prose)
  end

  def test_detects_consecutive_block_repetition
    unit = "I should check the exact configuration value now. "
    detector = TLRuby::Agent::DoomLoop.new
    verdict = detector.feed_text(unit * 4)
    assert verdict
    assert_equal :repetition, verdict.kind
  end
end
