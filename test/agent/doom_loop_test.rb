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

  def test_compaction_context_entries_excludes_doom_loop_turns_without_tool_calls
    require "tlruby/session/entry"
    loop_text = (["호출합니다.", "바로.", "지금.", "Emitting."] * 6).join("\n\n")
    branch = [
      { "type" => "message", "id" => "u1", "message" => { "role" => "user", "content" => "start" } },
      { "type" => "message", "id" => "a_loop",
        "message" => { "role" => "assistant", "stopReason" => "stop",
                       "content" => [{ "type" => "text", "text" => loop_text }] } },
      { "type" => "message", "id" => "a_abort",
        "message" => { "role" => "assistant", "stopReason" => "aborted",
                       "errorMessage" => "Interrupted: doom-loop detected (repeat)",
                       "content" => [{ "type" => "text", "text" => "partial" }] } },
      { "type" => "message", "id" => "a_tool",
        "message" => { "role" => "assistant", "stopReason" => "toolUse",
                       "content" => [{ "type" => "text", "text" => loop_text },
                                     { "type" => "toolCall", "id" => "t1", "name" => "bash", "arguments" => {} }] } },
      { "type" => "message", "id" => "a_ok",
        "message" => { "role" => "assistant", "stopReason" => "stop",
                       "content" => [{ "type" => "text", "text" => "All done cleanly." }] } },
      { "type" => "compaction", "id" => "c1", "summary" => "sum", "firstKeptEntryId" => "u1" }
    ]

    kept_ids = TLRuby::Session::Entry.context_entries(branch).map { |e| e["id"] }
    assert_equal %w[c1 u1 a_tool a_ok], kept_ids
  end

  def test_detects_pair_alternating_loop_with_high_unique_ratio
    lines = (1..26).map { |i| "Unique filler sentence #{i}." }
    lines += ["바로 확인합니다."] * 9 + ["즉시 실행합니다."] * 8
    detector = TLRuby::Agent::DoomLoop.new
    verdict = detector.feed_text(lines.join("\n\n"))
    assert verdict, "expected DoomLoop to trip on pair-alternating hesitation loop"
    assert_equal :repetition, verdict.kind
  end

  def test_does_not_trip_on_repeated_ruby_end_lines
    rbs = <<~RBS
      interface _Session
        def auto_named?: () -> bool
      end
      interface _SummaryBackend
        def complete: (String prompt) -> String
      end
      interface _Describer
        def refresh: (session: String) -> Hash[String, untyped]?
      end
      class Foo
        module Bar
          class Baz
            def call: () -> void
          end
        end
      end
      class Qux
        def run: () -> bool
      end
    RBS
    detector = TLRuby::Agent::DoomLoop.new
    assert_nil detector.feed_text(rbs)
    refute TLRuby::Agent::DoomLoop.repeated?(rbs)
  end

  def test_does_not_trip_on_repeated_table_rows
    md_table = (["| key | value |", "| --- | --- |"] + ["| same | value |"] * 20).join("\n")
    box_table = (["┌──────┬───────┐"] + ["│ same │ value │"] * 20 + ["└──────┴───────┘"]).join("\n")
    assert_nil TLRuby::Agent::DoomLoop.new.feed_text(md_table)
    assert_nil TLRuby::Agent::DoomLoop.new.feed_text(box_table)
    refute TLRuby::Agent::DoomLoop.repeated?(md_table)
    refute TLRuby::Agent::DoomLoop.repeated?(box_table)
  end
end
