# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby"
require "tlruby/tui/app"
require_relative "../support/clocked_app"
require_relative "../support/tui_session"
require "async"

# What the permission window shows of a call while a key is registered for
# masking, and what a test may take for the call it asked about.
class ApprovalDisplayTest < Minitest::Test
  include TUISession

  # The question as the permission rules put it to the user.
  QUESTION = "Reason: this call can change something that the rules do not clear.\n" \
             "Working folder: /tmp/project\n" \
             "Scope: exactly this call; a longer grant covers no other arguments."
  # Inert made-up values: only the masking below knows them.
  UNRELATED = "Qv7nRb2x"
  SPLIT = "Hm4tZk9w"

  # The two readers assert_asks_for takes of a screen.
  Screen = Struct.new(:lines) do
    def text = lines.join("\n")

    # Drawn already: nothing more will come.
    def wait_until(message) = yield(self) || raise(Minitest::Assertion, message)
  end

  # Each test has a mask of its own: a value registered in the shared one stays
  # there for the whole process.
  def setup
    @shared = TLRuby::KeyMask::SHARED
    mask_with(TLRuby::KeyMask.new)
    @clocked = ClockedApp.new(cols: 80, rows: 24)
    @cancel = TLRuby::Agent::Cancel.new
    @clocked.app.instance_variable_set(:@cancel, @cancel)
    @clocked.draw
  end

  def teardown
    @cancel.abort!
    @asked&.join
    mask_with(@shared)
  end

  def test_without_a_registered_key_a_carriage_return_is_shown_by_its_number
    ask("echo alpha\rbeta")

    assert_includes screen.text, "echo alpha<U+000D>beta"
  end

  def test_an_unrelated_registered_key_keeps_the_number_of_a_carriage_return
    TLRuby::KeyMask::SHARED.add(UNRELATED)

    ask("echo alpha\rbeta")

    assert_includes screen.text, "echo alpha<U+000D>beta"
  end

  def test_a_mask_longer_than_its_value_keeps_the_whole_end_of_the_call
    TLRuby::KeyMask::SHARED.add(UNRELATED)

    ask("echo #{UNRELATED} finalword")

    assert_includes screen.text, "echo [redacted] finalword"
    refute_includes screen.text, UNRELATED
  end

  def test_a_value_split_by_a_carriage_return_is_not_shown
    TLRuby::KeyMask::SHARED.add(SPLIT)

    ask("echo #{SPLIT[0, 4]}\r#{SPLIT[4..]} finalword")

    refute_includes screen.text, SPLIT[0, 4]
    refute_includes screen.text, SPLIT[4..]
    assert_includes screen.text, "[redacted]"
  end

  def test_a_value_disguised_by_a_terminal_sequence_is_not_shown
    TLRuby::KeyMask::SHARED.add(SPLIT)

    ask("echo #{SPLIT[0, 4]}\e[31m#{SPLIT[4..]} finalword")

    refute_includes screen.text, SPLIT[0, 4]
    refute_includes screen.text, SPLIT[4..]
    assert_includes screen.text, "[redacted]"
  end

  def test_the_exact_command_passes_for_the_question_about_it
    ask("render report")

    assert_asks_for(screen, "render report")
  end

  def test_a_command_without_its_space_does_not_pass_for_the_question
    ask("render report")

    assert_asks_for(screen, "render report")
    assert_raises(Minitest::Assertion) { assert_asks_for(screen, "renderreport") }
  end

  def test_the_start_of_a_command_does_not_pass_for_the_question
    ask("render report")

    assert_asks_for(screen, "render report")
    assert_raises(Minitest::Assertion) { assert_asks_for(screen, "render") }
  end

  def test_one_space_does_not_pass_for_a_question_about_two
    ask("render  report")

    assert_asks_for(screen, "render  report")
    assert_raises(Minitest::Assertion) { assert_asks_for(screen, "render report") }
  end

  def test_two_spaces_do_not_pass_for_a_question_about_one
    ask("render report")

    assert_asks_for(screen, "render report")
    assert_raises(Minitest::Assertion) { assert_asks_for(screen, "render  report") }
  end

  def test_the_exact_command_writes_every_space_as_an_escape
    ask("cat 'a b' \\u0020")

    assert_includes screen.text, %q(Exact command: "cat\u0020'a\u0020b'\u0020\\\\u0020")
  end

  def test_the_exact_command_writes_characters_that_show_nothing_as_escapes
    ask("echo a\u200Bb\u00A0c\u007F\u{E0041}")

    assert_includes screen.text, 'Exact command: "echo\u0020a\u200bb\u00a0c\u007f\udb40\udc41"'
  end

  def test_the_exact_command_masks_a_key_that_holds_a_space
    TLRuby::KeyMask::SHARED.add("#{UNRELATED} #{SPLIT}")

    ask("echo #{UNRELATED} #{SPLIT} finalword")

    assert_includes screen.text, 'Exact command: "echo\u0020[redacted]\u0020finalword"'
    refute_includes screen.text, UNRELATED
    refute_includes screen.text, SPLIT
  end

  def test_the_exact_command_masks_a_key_split_by_a_carriage_return
    TLRuby::KeyMask::SHARED.add(SPLIT)

    ask("echo #{SPLIT[0, 4]}\r#{SPLIT[4..]} finalword")

    assert_includes screen.text, 'Exact command: "echo\u0020[redacted]\r[redacted]\u0020finalword"'
    refute_includes screen.text, SPLIT[0, 4]
    refute_includes screen.text, SPLIT[4..]
  end

  def test_a_call_that_is_not_a_command_has_no_exact_command_line
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "write", arguments: { "path" => "a b" })

    refute_includes TLRuby::TUI::Popup::Approval.text(QUESTION, call), "Exact command:"
  end

  private

  def mask_with(mask)
    TLRuby::KeyMask.send(:remove_const, :SHARED)
    TLRuby::KeyMask.const_set(:SHARED, mask)
  end

  # Asks the user about a bash call, which nothing here runs.
  def ask(command)
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => command })
    @asked = Thread.new { @clocked.app.confirm_action(QUESTION, call, false) }
    sleep 0.005 until @clocked.app.instance_variable_get(:@question) || !@asked.alive?
    @clocked.draw
  end

  def screen = Screen.new(@clocked.lines)
end
