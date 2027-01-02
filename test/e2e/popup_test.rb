# frozen_string_literal: true

require "test_helper"
require "support/pty_screen"
require "support/fake_llm"
require "support/saved_sessions"
require "tlruby"
require "tlruby/session/lock"
require "support/terminal_env"
require "support/tui_session"
require "tmpdir"

# REQ-TUI-17 through the real exe/tlruby on a PTY with the fake LLM server:
# what /status, /usage, the key list and the hooks show opens in a window over
# the conversation and leaves nothing in it.
class PopupE2eTest < Minitest::Test
  include TUISession
  include SavedSessions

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

  CTRL_D = "\x04"
  CTRL_E = "\x05"
  CTRL_R = "\x12"
  CTRL_BACKSPACE = "\e[127;5u"
  DOWN = "\e[B"

  # Two saved sessions, "parser work" the newer one.
  def with_two_sessions
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      parser = saved_session(home, project, id: "019a0000-0000-7000-8000-000000000001", asked: "lone question",
                                            answer: "lone answer", name: "parser work")
      other = saved_session(home, project, id: "019a0000-0000-7000-8000-000000000002", asked: "other question",
                                           answer: "other answer")
      File.utime(Time.now - 60, Time.now - 60, parser)
      File.utime(Time.now - 600, Time.now - 600, other)
      yield home, project, parser, other
    end
  end

  def trashed(home, session)
    Dir.glob(File.join(home, ".tlruby/agent/trash/*", File.basename(session)))
  end

  # Moves down the list until the session +title+ is the chosen one.
  def choose_session(screen, title)
    5.times do
      break if screen.text.match?(/→ .*#{title}/)

      before = screen.text
      screen.type(DOWN)
      screen.wait_until("the choice never moved") { screen.text != before }
    end
    screen.wait_for(/→ .*#{title}/)
  end

  def listed(screen) = screen.wait_for("Ctrl+T transcript", "the list of sessions did not open")

  def test_the_details_of_a_session_open_over_the_list_and_close_back_to_the_same_place
    with_two_sessions do |home, project|
      with_screen(home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        ready(screen)
        ask(screen, "/resume")
        listed(screen)
        screen.type("parser")
        screen.wait_gone("other question")
        screen.type(CTRL_E)
        opened(screen, "Session:  019a0000-0000-7000-8000-000000000001")

        close_window(screen)

        screen.wait_for("> parser", "the search text is gone")
        assert_match(/→ .*parser work/, screen.text)
        refute_includes screen.text, "Session:"
        close_levels(screen, 2)
        screen.wait_gone("Ctrl+T transcript")
        quit(screen)
      end
    end
  end

  def test_a_session_is_deleted_from_the_list_after_a_question_that_starts_at_no
    with_two_sessions do |home, project, parser, other|
      with_screen(home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        ready(screen)
        ask(screen, "/resume")
        listed(screen)
        screen.type(CTRL_D)
        screen.wait_for("→ No", "no question before a delete")
        assert_includes screen.text, "Delete the session \"parser work\"?"
        screen.key(:enter)
        screen.wait_gone("→ No")
        assert_path_exists parser

        screen.type(CTRL_D)
        screen.wait_for("→ No")
        screen.type(DOWN)
        screen.wait_for("→ Yes")
        screen.key(:enter)

        screen.wait_for("Moved to ~/.tlruby/agent/trash/", "nothing says where it went")
        refute_path_exists parser
        assert_equal 1, trashed(home, parser).size
        refute_includes screen.text, "parser work"
        assert_match(/→ .*other question/, screen.text)
        assert_path_exists other
        screen.key(:esc)
        screen.wait_gone("Ctrl+T transcript")
        quit(screen)
      end
    end
  end

  def test_the_open_session_and_one_another_tlruby_holds_are_neither_deleted_nor_renamed
    with_two_sessions do |home, project, parser, other|
      with_screen(says("one-done"), home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        ready(screen)
        ask(screen, "open one")
        answered(screen, "one-done")
        lock = TLRuby::Session::Lock.acquire(File.realpath(parser), warnings: $stderr)
        begin
          ask(screen, "/resume")
          listed(screen)
          screen.wait_for("(current)")
          screen.type(CTRL_D)
          screen.wait_for("Cannot delete the session that is open here")
          refute_includes screen.text, "→ No"

          choose_session(screen, "parser work")
          screen.type(CTRL_D)
          screen.wait_for("in use by another tlruby process")
          refute_includes screen.text, "→ No"
          screen.type(CTRL_R)
          # The words of the refused delete stand there already, so a key after
          # it tells when Ctrl+R was read: a window it opened would take the key.
          screen.type(DOWN)
          screen.wait_for(/→ .*other question/, "Ctrl+R was not refused")
          refute_includes screen.text, "Rename session"
          assert_path_exists parser
          assert_path_exists other
        ensure
          lock.release
        end
        screen.key(:esc)
        screen.wait_gone("Ctrl+T transcript")
        quit(screen)
      end
    end
  end

  def test_a_session_is_renamed_from_the_list_and_so_is_the_open_one
    with_two_sessions do |home, project, _parser, other|
      with_screen(says("one-done"), home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        ready(screen)
        ask(screen, "open one")
        answered(screen, "one-done")
        ask(screen, "/resume")
        listed(screen)
        choose_session(screen, "other question")
        screen.type(CTRL_R)
        opened(screen, "Rename session")
        screen.type("better name")
        screen.key(:enter)

        screen.wait_for(/→ .*better name/, "the list does not show the new name")
        named = records(other).last
        assert_equal %w[session_info better\ name], named.values_at("type", "name")

        choose_session(screen, "open one")
        screen.type(CTRL_R)
        opened(screen, "Rename session")
        # The name it was given by itself stands there.
        screen.type("\x15")
        screen.type("this talk")
        screen.key(:enter)
        screen.wait_for(/this talk .*\(current\)/)
        screen.key(:esc)
        screen.wait_gone("Ctrl+T transcript")
        screen.wait_for("Session name set: this talk")
        quit(screen)
      end
    end
  end

  # A folder that takes no new file, so that no session in it can be held.
  def read_only(folder)
    skip "root writes anything" if Process.uid.zero?

    File.chmod(0o500, folder)
    yield
  ensure
    File.chmod(0o700, folder)
  end

  # Asks to delete and to rename the chosen session, and is told why neither is done.
  def refused_changes(screen)
    { CTRL_D => "→ No", CTRL_R => "Rename session" }.each do |key, window|
      choose_session(screen, "parser work")
      screen.type(key)
      screen.wait_for("The session cannot be changed: Permission denied")
      refute_includes screen.text, window
      choose_session(screen, "other question")
    end
  end

  def test_a_session_of_a_read_only_folder_is_neither_deleted_nor_renamed_and_the_program_goes_on
    with_two_sessions do |home, project, parser|
      with_screen(says("one-done"), home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        ready(screen)
        read_only(File.dirname(parser)) do
          ask(screen, "/resume")
          listed(screen)
          refused_changes(screen)
          screen.key(:esc)
          screen.wait_gone("Ctrl+T transcript")
          quit(screen)
        end
        assert_path_exists parser
      end
    end
  end

  def test_a_read_only_folder_ends_no_answer_that_is_under_way
    with_two_sessions do |home, project, parser|
      replies = [long_answer(200, pause: 0.05)]
      with_screen(*replies, home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        ready(screen)
        ask(screen, "go")
        screen.wait_for("word1", "the answer never began")
        read_only(File.dirname(parser)) do
          ask(screen, "/resume")
          listed(screen)
          refused_changes(screen)
          refute_includes screen.text, "the-end", "the answer was over before the keys were pressed"
          screen.key(:esc)
          screen.wait_gone("Ctrl+T transcript")
          answered(screen, "the-end", within: 30.0)
          quit(screen)
        end
      end
    end
  end

  def test_a_folder_that_turns_read_only_while_a_window_asks_leaves_the_session_as_it_was
    with_two_sessions do |home, project, parser|
      with_screen(home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        ready(screen)
        ask(screen, "/resume")
        listed(screen)
        choose_session(screen, "parser work")
        screen.type(CTRL_R)
        opened(screen, "Rename session")
        read_only(File.dirname(parser)) do
          screen.type(" again")
          screen.key(:enter)
          screen.wait_for("cannot save the session")
        end
        screen.type(CTRL_D)
        screen.wait_for("→ No")
        screen.type(DOWN)
        screen.wait_for("→ Yes")
        read_only(File.dirname(parser)) do
          screen.key(:enter)
          screen.wait_for("The session cannot be changed: Permission denied")
          screen.key(:esc)
          screen.wait_gone("Ctrl+T transcript")
          quit(screen)
        end
        assert_path_exists parser
      end
    end
  end

  def test_a_session_file_whose_name_is_not_utf_8_is_listed_and_deleted_beside_the_others
    with_two_sessions do |home, project, parser, other|
      odd = File.join(File.dirname(parser), "caf\xE9.jsonl".dup.force_encoding(Encoding::UTF_8))
      File.rename(parser, odd)
      with_screen(home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        ready(screen)
        ask(screen, "/resume")
        listed(screen)
        screen.wait_for("other question")
        choose_session(screen, "parser work")
        lock = TLRuby::Session::Lock.acquire(odd, warnings: $stderr)
        begin
          screen.type(CTRL_D)
          screen.wait_for("in use by another tlruby process")
        ensure
          lock.release
        end
        screen.type(CTRL_D)
        screen.wait_for("→ No")
        screen.type(DOWN)
        screen.wait_for("→ Yes")
        screen.key(:enter)
        screen.wait_for("Moved to")
        screen.key(:esc)
        screen.wait_gone("Ctrl+T transcript")
        quit(screen)

        refute_path_exists odd
        assert_path_exists other
      end
    end
  end

  def test_in_the_list_of_r_ctrl_d_leaves_and_ctrl_backspace_deletes
    with_two_sessions do |home, project, parser|
      with_screen(args: ["-r"], home: home, project: project, cols: 100, rows: 30) do |screen, _server|
        listed(screen)
        assert_includes screen.text, "Ctrl+Backspace delete"
        screen.type(CTRL_BACKSPACE)
        screen.wait_for("→ No")
        screen.type(DOWN)
        screen.wait_for("→ Yes")
        screen.key(:enter)
        screen.wait_for("Moved to")
        refute_path_exists parser

        screen.key(:ctrl_d)
        assert_equal 0, left(screen)
      end
    end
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
      # The cursor is hidden at the end of the frame that draws the window.
      screen.wait_until("the cursor of the input box shows through the window") { !screen.cursor_visible? }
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
      close_levels(screen, 2)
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
