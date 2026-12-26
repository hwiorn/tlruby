# frozen_string_literal: true

require "test_helper"
require "support/pty_screen"
require "support/fake_llm"
require "support/terminal_env"
require "support/tui_session"
require "tmpdir"

# REQ-TUI-17 through the real exe/tlruby on a PTY with the fake LLM server:
# what /status, /usage, the key list and the hooks show opens in a window over
# the conversation and leaves nothing in it.
class PopupE2eTest < Minitest::Test
  include TUISession

  WITH_MODS = File.expand_path("../support/tlruby_with_mods", __dir__)

  def window_open?(screen) = screen.text.include?("╭") && screen.text.include?("Esc close")

  def opened(screen, text)
    screen.wait_until("no window with #{text.inspect}") { window_open?(screen) && screen.text.include?(text) }
  end

  # Moves down the list to the row +name+ and takes it.
  def choose_row(screen, name)
    20.times do
      break if screen.text.include?("→ #{name}")

      before = screen.text
      screen.type("\e[B")
      screen.wait_until("the choice never moved") { screen.text != before }
    end
    screen.key(:enter)
  end

  def quit(screen)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def test_status_and_usage_open_over_the_conversation_and_leave_nothing_in_it
    with_screen(long_answer(400), cols: 100, rows: 30) do |screen, _server|
      ready(screen)
      ask(screen, "go")
      answered(screen, "the-end")
      ask(screen, "/status")
      opened(screen, "Session id:")
      above = screen.lines.first(screen.row_of("╭"))
      assert(above.any? { |line| line.include?("word") }, "the conversation is not behind the window")
      refute screen.cursor_visible?, "the cursor of the input box shows through the window"
      close_window(screen)
      screen.wait_for("the-end")
      refute_includes screen.text, "Session id:"
      screen.wait_until("the cursor did not come back") { screen.cursor_visible? }

      ask(screen, "/usage")
      opened(screen, "Usage of this session")
      close_window(screen)
      refute_includes screen.text, "Usage of this session"
      quit(screen)
    end
  end

  def test_the_question_mark_lists_the_keys_in_a_window
    with_screen(cols: 100, rows: 30) do |screen, _server|
      ready(screen)
      screen.type("?")
      opened(screen, "Conversation:")
      close_window(screen)
      refute_includes screen.text, "Conversation:"
      quit(screen)
    end
  end

  def test_the_details_of_a_hook_open_over_the_list_and_close_back_to_it
    with_screen(command: WITH_MODS, env: { "TLRUBY_TEST_MODS" => "guard" }, cols: 120, rows: 40) do |screen, _server|
      ready(screen)
      ask(screen, "/hooks")
      screen.wait_for("All events", "the window of the hooks did not open")
      choose_row(screen, "tool_call")
      screen.wait_for("1. guard")
      screen.key(:enter)
      opened(screen, "Plugin: guard")
      assert_includes screen.text, "Hook: tool_call"
      assert_includes screen.text, "State: on"

      close_window(screen)
      screen.wait_for("1. guard", "the list under the window is gone")
      refute_includes screen.text, "Plugin: guard"
      2.times { screen.key(:esc) }
      screen.wait_until("the list never closed") { !screen.text.include?("All events") }
      quit(screen)
    end
  end

  def test_a_window_opened_during_a_run_leaves_the_run_going_and_the_input_box_alone
    with_screen(long_answer(300, pause: 0.01), cols: 100, rows: 30) do |screen, _server|
      ready(screen)
      ask(screen, "count")
      screen.wait_for("word3")
      ask(screen, "/status")
      opened(screen, "Session id:")
      screen.type("never sent")
      screen.wait_until("the answer stopped growing behind the window") { screen.text.include?("the-end") }
      assert window_open?(screen)

      close_window(screen)
      assert_includes screen.text, "the-end"
      refute_includes screen.text, "Operation aborted"
      refute_includes screen.text, "never sent"
      quit(screen)
    end
  end

  def test_a_resize_and_a_suspend_keep_the_window_and_the_terminal_comes_back
    with_screen(shell: PTYScreen::JOB_SHELL, cols: 100, rows: 30) do |screen, _server|
      ready(screen)
      screen.type("?")
      opened(screen, "Conversation:")
      screen.resize(50, 14)
      screen.wait_until("the window did not take the screen") { screen.lines.first.start_with?("╭") }
      screen.resize(100, 30)
      screen.wait_until("the window did not shrink back") { window_open?(screen) && !screen.lines.first.start_with?("╭") }

      screen.key(:ctrl_z)
      screen.wait_for("STOPPED", "tlruby never stopped")
      screen.type("\r")
      opened(screen, "Conversation:")
      close_window(screen)
      quit(screen)
    end
  end

  def test_quitting_with_a_window_open_gives_the_terminal_back
    with_screen(cols: 100, rows: 30) do |screen, _server|
      ready(screen)
      screen.type("?")
      opened(screen, "Conversation:")
      Process.kill(:TERM, screen.command_pid)

      left(screen)
    end
  end
end
