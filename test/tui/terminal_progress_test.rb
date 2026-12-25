# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/tui/terminal_progress"

# The window title and the progress display, as strings for the terminal.
class TerminalProgressTest < Minitest::Test
  WINDOWS = { "TERM" => "xterm-256color", "WT_SESSION" => "4a1f" }.freeze
  GHOSTTY = { "TERM" => "xterm-ghostty", "TERM_PROGRAM" => "ghostty", "TERM_PROGRAM_VERSION" => "1.2.0" }.freeze
  PUSH = "\e[22;0t"
  POP = "\e]0;\a\e[23;0t"
  WORKING = "\e]9;4;3\a"
  FAILED = "\e]9;4;2;100\a"
  CLEAR = "\e]9;4;0\a"

  def terminal(env = WINDOWS, **switches) = TLRuby::TUI::TerminalProgress.new(env, **switches)

  def show(terminal, phase, at: 0.0, folder: "/home/dev/project", session: nil)
    terminal.show(phase, folder: folder, session: session, at: at)
  end

  def title(text) = "\e]0;#{text}\a"

  def test_a_task_turns_progress_on_and_its_end_clears_it
    terminal = terminal()

    assert_equal "#{PUSH}#{title("tlruby - project")}", show(terminal, nil)
    assert_equal WORKING, show(terminal, :working)
    assert_equal CLEAR, show(terminal, :done)
  end

  def test_a_failed_task_shows_the_error_state_until_the_next_one
    terminal = terminal()
    show(terminal, :working)

    assert_equal FAILED, show(terminal, :failed)
    assert_equal "", show(terminal, :failed, at: 60.0)
    assert_equal WORKING, show(terminal, :working, at: 61.0)
  end

  def test_waiting_for_an_answer_is_still_at_work_and_an_abort_clears
    terminal = terminal()
    show(terminal, :working)

    assert_equal "", show(terminal, :waiting)
    assert_equal CLEAR, show(terminal, nil)
  end

  def test_nothing_is_written_unless_something_changed
    terminal = terminal()
    show(terminal, :working)

    assert_equal "", show(terminal, :working, at: 0.016)
    assert_equal "", show(terminal, :working, at: 600.0)
    assert_equal title("tlruby - fix the bug - project"), show(terminal, :working, session: "fix the bug")
    assert_nil terminal.due
  end

  # ledger: REQ-FX-6 "지원하지 않는 터미널에는 보내지 않음"
  def test_a_terminal_without_progress_support_is_sent_no_osc_9
    [
      { "TERM" => "xterm-256color" },
      { "TERM" => "xterm-256color", "TERM_PROGRAM" => "Apple_Terminal", "TERM_PROGRAM_VERSION" => "455" },
      { "TERM" => "xterm-256color", "TERM_PROGRAM" => "vscode", "TERM_PROGRAM_VERSION" => "1.99.0" },
      { "TERM" => "xterm-kitty", "KITTY_WINDOW_ID" => "1", "WT_SESSION" => "4a1f" },
      { "TERM" => "foot", "VTE_VERSION" => "8000" },
      { "TERM" => "alacritty", "WT_SESSION" => "4a1f" },
      { "TERM" => "xterm-256color", "TERM_PROGRAM" => "iTerm.app", "TERM_PROGRAM_VERSION" => "3.6.5" },
      { "TERM" => "xterm-256color", "TERM_PROGRAM" => "iTerm.app" },
      { "TERM" => "xterm-ghostty", "TERM_PROGRAM" => "ghostty", "TERM_PROGRAM_VERSION" => "1.1.3" },
      { "TERM" => "xterm-ghostty" },
      { "TERM" => "xterm-256color", "TERM_PROGRAM" => "WezTerm",
        "TERM_PROGRAM_VERSION" => "20240203-110809-5046fc22" },
      { "TERM" => "xterm-256color", "VTE_VERSION" => "7800" },
      { "TERM" => "tmux-256color", "TMUX" => "/tmp/t", "TERM_PROGRAM" => "tmux", "TERM_PROGRAM_VERSION" => "3.6a",
        "WT_SESSION" => "4a1f" },
      { "TERM" => "screen-256color", "STY" => "1.pts", "WT_SESSION" => "4a1f" },
      { "TERM" => "screen", "LC_TERMINAL" => "iTerm2", "LC_TERMINAL_VERSION" => "3.7.0" },
      { "TERM" => "xterm-256color", "ZELLIJ" => "0", "WT_SESSION" => "4a1f" }
    ].each do |env|
      terminal = terminal(env)
      written = [nil, :working, :failed, :done].map { |phase| show(terminal, phase) }.join + terminal.leave

      refute_includes written, "\e]9;", env.inspect
      refute_predicate terminal, :progress?
    end
  end

  def test_a_terminal_that_is_not_known_is_sent_nothing_at_all
    [{}, { "TERM" => "" }, { "TERM" => "dumb", "WT_SESSION" => "4a1f" }, { "TERM" => "linux" },
     { "TERM" => "vt100" }, { "TERM" => "ansi" }].each do |env|
      terminal = terminal(env)
      written = [nil, :working, :failed, :done].map { |phase| show(terminal, phase) }.join + terminal.leave

      assert_equal "", written, env.inspect
    end
  end

  def test_the_terminals_with_progress_support_are_told
    [
      WINDOWS, GHOSTTY,
      { "ConEmuANSI" => "ON" },
      { "TERM" => "xterm-256color", "TERM_PROGRAM" => "WezTerm",
        "TERM_PROGRAM_VERSION" => "20250210-000000-abcdef12" },
      { "TERM" => "xterm-256color", "TERM_PROGRAM" => "iTerm.app", "TERM_PROGRAM_VERSION" => "3.6.6" },
      { "TERM" => "xterm-256color", "LC_TERMINAL" => "iTerm2", "LC_TERMINAL_VERSION" => "3.7.0" },
      { "TERM" => "xterm-256color", "VTE_VERSION" => "8000" },
      { "TERM" => "tmux-256color", "TMUX" => "/tmp/t", "TERM_PROGRAM" => "tmux", "TERM_PROGRAM_VERSION" => "3.7" }
    ].each do |env|
      terminal = terminal(env)

      assert_includes show(terminal, :working), WORKING, env.inspect
    end
  end

  # ledger: REQ-FX-6 "제목에 든 제어 문자를 제거"
  def test_control_characters_are_taken_out_of_the_title
    written = show(terminal, nil, folder: "/x/repo\e]52;c;Zm9v\a\u009b2J", session: "a\x07b\r\nc\u202Ed\u2028e")

    assert_equal "#{PUSH}#{title("tlruby - a b cd e - repo ]52;c;Zm9v 2J")}", written
  end

  def test_a_title_in_bytes_that_are_not_text_is_still_written_as_text
    written = show(terminal, nil, folder: "/x/caf\xC3\xA9\xff".b, session: "\xed\xa0\x80x".b)

    assert_equal "#{PUSH}#{title("tlruby - x - café")}", written
  end

  def test_a_long_title_is_cut_between_characters
    written = show(terminal, nil, folder: "/x/#{"가" * 500}", session: "e#{"\u0301" * 1000}")
    shown = written.delete_prefix("#{PUSH}\e]0;").delete_suffix("\a")

    assert_operator shown.each_grapheme_cluster.count, :<=, 80
    assert_operator shown.bytesize, :<=, 240
    assert_predicate shown, :valid_encoding?
  end

  def test_screen_gets_a_title_of_ascii_only
    terminal = terminal({ "TERM" => "screen.xterm-256color", "STY" => "1.pts" })

    assert_equal "#{PUSH}#{title("tlruby - ?? - caf?")}", show(terminal, nil, folder: "/x/café", session: "한글")
  end

  def test_tmux_keeps_a_title_in_its_own_letters
    terminal = terminal({ "TERM" => "screen-256color", "TMUX" => "/tmp/t" })

    assert_includes show(terminal, nil, folder: "/x/한글"), "tlruby - 한글"
  end

  def test_leaving_clears_the_progress_and_gives_the_title_back_once
    terminal = terminal()
    show(terminal, :working)

    assert_equal "#{CLEAR}#{POP}", terminal.leave
    assert_equal "", terminal.leave
    assert_nil terminal.due
  end

  def test_leaving_after_an_error_clears_it_too
    terminal = terminal()
    show(terminal, :failed)

    assert_equal "#{CLEAR}#{POP}", terminal.leave
  end

  def test_showing_again_after_leaving_writes_both_again
    terminal = terminal()
    show(terminal, :working)
    terminal.leave

    assert_equal "#{PUSH}#{title("tlruby - project")}#{WORKING}", show(terminal, :working, at: 1.0)
  end

  def test_each_of_the_two_can_be_turned_off
    without_title = terminal(WINDOWS, title: false)
    without_progress = terminal(WINDOWS, progress: false)

    assert_equal WORKING, show(without_title, :working)
    assert_equal CLEAR, without_title.leave
    assert_equal "#{PUSH}#{title("tlruby - project")}", show(without_progress, :working)
    assert_equal POP, without_progress.leave
  end

  def test_ghostty_is_told_again_before_it_forgets
    terminal = terminal(GHOSTTY)
    show(terminal, :working, at: 1.0)

    assert_in_delta 11.0, terminal.due
    assert_equal "", show(terminal, :working, at: 10.9)
    assert_equal WORKING, show(terminal, :working, at: 11.0)
    assert_in_delta 21.0, terminal.due
    show(terminal, :done, at: 12.0)

    assert_nil terminal.due
  end
end
