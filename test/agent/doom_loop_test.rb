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

  def test_terminal_progress_notify_event_uses_protocol
    require "tlruby/tui/terminal_progress"
    ghostty = TLRuby::TUI::TerminalProgress.new({ "TERM" => "xterm-256color", "TERM_PROGRAM" => "ghostty" })
    msg = ghostty.notify_event("Interrupted: doom-loop detected", folder: "/tmp/proj", session: "s1")
    assert_includes msg, "\e]777;notify;"
    assert_includes msg, "Interrupted: doom-loop detected"

    iterm = TLRuby::TUI::TerminalProgress.new({ "TERM" => "xterm-256color", "TERM_PROGRAM" => "iTerm.app" })
    msg2 = iterm.notify_event("Interrupted: doom-loop detected", folder: "/tmp/proj", session: "s1")
    assert_includes msg2, "\e]9;"
    assert_includes msg2, "Interrupted: doom-loop detected"

    plain = TLRuby::TUI::TerminalProgress.new({ "TERM" => "xterm-256color" })
    assert_equal "\a", plain.notify_event("Interrupted: doom-loop detected", folder: "/tmp/proj", session: "s1")
  end
end
