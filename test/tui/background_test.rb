# frozen_string_literal: true

require "test_helper"
require "json"
require "support/system_motion"
require "support/tui_session"

# The terminal is asked for its background before the screen opens. Whatever it
# answers, or does not, nothing of it reaches the input box, and what was typed
# meanwhile does.
class BackgroundTest < Minitest::Test
  include SystemMotion
  include TUISession

  KEYBOARD = "\e[?0u"
  ATTRIBUTES = "\e[?62;22c"
  QUESTION = "\e]11;?\a\e[?996n\e[c"
  DARK = "\e]11;rgb:1e1e/1e1e/2e2e\a"
  LIGHT = "\e]11;rgb:fdfd/f6f6/e3e3\e\\"

  # A terminal that answers +colour+ when asked for it.
  def terminal(colour) = { "?u" => KEYBOARD, "c" => ATTRIBUTES, "11?" => colour }.compact

  # Runs the screen on +terminal+ with an editor that leaves a mark if it is
  # ever started.
  def on_terminal(terminal, env: {}, **options)
    Dir.mktmpdir("tlruby-editor-mark") do |folder|
      mark = File.join(folder, "started")
      editor = File.join(folder, "editor")
      File.write(editor, "#!/bin/sh\n: > #{mark}\n")
      File.chmod(0o755, editor)
      with_moving_terminal({ "VISUAL" => editor, "EDITOR" => editor, "COLORFGBG" => nil }.merge(env)) do |given|
        with_screen(says("answer"), env: given, terminal: terminal, **options) do |screen, server|
          yield screen, server, mark
        end
      end
    end
  end

  # How the screen took the background: from the row of what the user said.
  def seen_background(screen)
    ready(screen)
    screen.key(:ctrl_c)
    ask(screen, "said")
    screen.wait_for("Done")
    row = screen.styled.find do |cells|
      cells.map(&:first).join.strip.delete_suffix("copy").rstrip.delete_prefix("▌") == "said"
    end
    flunk "the message is not on the screen:\n#{screen.text}" unless row
    return :unknown if row.first.first == "▌"

    { 254 => :light, 238 => :dark }.fetch(row.first.last.bg)
  end

  def assert_clean_end(screen, mark, box: [""])
    ready(screen)
    # The first frame may still be arriving.
    screen.wait_until("the input box was never drawn") { !screen.input_lines.empty? }
    assert_equal box, screen.input_lines, "a stray key reached the input box"
    refute File.exist?(mark), "the external editor was started"
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  def assert_takes(expected, answer, env: {})
    on_terminal(terminal(answer), env: env) do |screen, _server, mark|
      assert_clean_end(screen, mark)
      assert_includes screen.output, QUESTION, "the terminal was not asked"
      assert_equal expected, seen_background(screen)
      refute File.exist?(mark), "the external editor was started"
      quit(screen)
    end
  end

  def test_an_answer_ending_in_bel_names_a_dark_background
    assert_takes(:dark, DARK)
  end

  def test_an_answer_ending_in_st_names_a_light_background
    assert_takes(:light, LIGHT)
  end

  def test_an_answer_with_alpha_and_short_parts_is_taken
    assert_takes(:light, "\e]11;rgba:f/e/d/f\a")
  end

  def test_an_answer_that_arrives_byte_by_byte_is_read
    assert_takes(:light, (LIGHT + ATTRIBUTES).chars)
  end

  def test_the_colour_of_the_terminal_wins_over_colorfgbg
    assert_takes(:light, LIGHT, env: { "COLORFGBG" => "15;0" })
  end

  def test_attributes_without_a_colour_leave_what_colorfgbg_says
    assert_takes(:unknown, nil)
    assert_takes(:light, nil, env: { "COLORFGBG" => "0;15" })
  end

  def test_a_broken_answer_is_ignored
    ["\e]11;rgb:zzzz/0000/0000\a", "\e]11;rgb:11111/0000/0000\a", "\e]11;rgb:1e1e/1e1e\a", "\e]11;?\a",
     "\e]10;rgb:ffff/ffff/ffff\a", "\e]11;rgb:1e1e/1e1e/2e2e"].each do |broken|
      assert_takes(:unknown, broken)
    end
  end

  def test_an_over_long_answer_is_ignored_and_none_of_it_becomes_keys
    assert_takes(:unknown, "\e]11;rgb:#{"f" * 10_000}\a")
    assert_takes(:unknown, "#{"\e]52;c;#{"QUJD" * 2000}\a"}#{LIGHT}")
  end

  def test_text_typed_before_and_between_the_answers_goes_into_the_input_box
    between = "#{"\e]11;rgb:1e1e/1e1e/2e2e\a"}후에 \e[A\eOB\rrm -rf\n\x07\x03 done\t"
    on_terminal(terminal("before #{between}")) do |screen, server, mark|
      assert_clean_end(screen, mark, box: ["before 후에 rm -rf done"])
      assert_empty server.requests, "what was typed was sent"
      quit(screen)
    end
  end

  def test_text_typed_while_the_program_starts_goes_into_the_input_box
    on_terminal(terminal(DARK)) do |screen, server, mark|
      screen.type("early words\r")
      input_shows(screen, "early words")

      refute File.exist?(mark)
      assert_empty server.requests, "what was typed was sent"
      quit(screen)
    end
  end

  def seconds_to_open(screen)
    screen.wait_until("never asked") { screen.output.include?("\e]11;?") }
    screen.wait_until("never opened") { screen.output.include?("\e[?1049h") }
  end

  def test_an_answering_terminal_delays_the_start_by_a_few_milliseconds
    times = Array.new(5) do
      on_terminal(terminal(DARK)) do |screen, _server, _mark|
        took = seconds_to_open(screen) * 1000
        ready(screen)
        quit(screen)
        took
      end
    end

    assert_operator timing("from the question to the screen", times).median, :<=, 100.0
  end

  def test_a_terminal_that_answers_nothing_costs_a_second_and_is_not_asked_again
    on_terminal({}) do |screen, _server, mark|
      took = seconds_to_open(screen)
      assert_operator took, :>=, 0.9
      assert_clean_end(screen, mark)
      assert_equal :unknown, seen_background(screen)
      assert_equal 1, screen.output.scan("\e]11;?").size
      quit(screen)
    end
  end

  def test_nothing_is_asked_where_the_keyboard_is_not_queried
    on_terminal(terminal(LIGHT), env: { "TLRUBY_NO_KEYBOARD_QUERY" => "1" }) do |screen, _server, mark|
      assert_clean_end(screen, mark)
      refute_includes screen.output, "\e]11;?"
      assert_equal :unknown, seen_background(screen)
      quit(screen)
    end
  end

  def test_after_the_external_editor_and_after_a_suspend_the_terminal_is_asked_once_each
    on_terminal(terminal(LIGHT), shell: PTYScreen::JOB_SHELL) do |screen, _server, mark|
      ready(screen)
      screen.key(:ctrl_g)
      screen.wait_until("the editor never ran") { File.exist?(mark) }
      ready(screen)
      screen.wait_until("the terminal was not asked after the editor") { screen.output.scan("\e]11;?").size == 2 }
      screen.key(:ctrl_z)
      screen.wait_for("STOPPED")
      screen.type("\n")
      screen.wait_until("the screen did not come back") { screen.alternate? }

      assert_equal :light, seen_background(screen)
      assert_equal 3, screen.output.scan("\e]11;?").size
      screen.key(:ctrl_c)
      screen.key(:ctrl_d)
      screen.wait_for("DONE")
    end
  end

  def test_print_mode_asks_nothing
    FakeLLM.run(text: "plain") do |url, _server|
      out, err, status = FakeLLM.tlruby(url, "-p", "hi", env: { "COLORTERM" => "truecolor" })

      assert_equal ["plain\n", 0], [out, status.exitstatus]
      refute_includes "#{out}#{err}", "\e]11"
    end
  end
end
