# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby"
require "tlruby/tui/app"
require_relative "../support/clocked_app"

# Characters a terminal draws as nothing, or that turn the reading direction:
# a name or a command must not look like another one.
class UnseenTest < Minitest::Test
  OVERRIDES = ["\u202A", "\u202B", "\u202C", "\u202D", "\u202E", "\u2066", "\u2067", "\u2068", "\u2069"].freeze
  UNSEEN = [*OVERRIDES, "\u200B", "\u200E", "\u200F", "\u061C", "\uFEFF", "\u2028", "\u2029", "\u2060", "\u00AD",
            "\u3164", "\u{E0041}"].freeze
  # A family, a rainbow flag, a heart, the flag of England, Persian with its
  # non-joiner and a Devanagari conjunct with its joiner.
  KEPT = ["👨\u200D👩\u200D👧", "🏳\uFE0F\u200D🌈", "❤\uFE0F",
          "🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
          "می\u200Cروم", "क\u094D\u200Dष"].freeze

  def shown(text) = TLRuby::TUI.clean(text)

  def test_each_unseen_character_is_shown_by_its_number
    UNSEEN.each do |character|
      assert_equal "a<U+#{format("%04X", character.ord)}>b", shown("a#{character}b"), character.ord.to_s(16)
    end
  end

  def test_a_joiner_beside_plain_letters_is_shown
    assert_equal "r<U+200D>m <U+200C>x y<U+200C>", shown("r\u200Dm \u200Cx y\u200C")
  end

  def test_emoji_and_languages_that_join_are_left_as_they_are
    KEPT.each { |text| assert_equal text, shown(text) }
  end

  def test_an_answer_loses_what_turns_the_direction_and_keeps_the_rest
    said = "x\u200Ey\u200B #{KEPT.join(" ")}"

    assert_equal said, TLRuby::TUI.prose("#{OVERRIDES.join}#{said}")
    assert_equal "a b c", TLRuby::TUI.prose("a\u2028b\u2029c")
  end

  def test_what_is_typed_or_pasted_is_not_changed
    raw = "a\u202Eb\u200Bc"

    assert_equal raw, TLRuby::TUI::Editor.normalize(raw)
    assert_equal raw, TLRuby::TUI::Picker.safe(raw)
  end

  def test_a_call_shows_what_its_command_holds_and_an_answer_is_not_turned
    clocked = ClockedApp.new
    clocked.start_tool("c1", "bash", { "command" => "cat evil\u202Etxt.sh" })
    clocked.end_tool(said: "out\u200Bput")
    clocked.start_answer
    clocked.finish_answer("Read \u202Edone\u202C.")
    clocked.settle
    screen = clocked.lines.join("\n")

    assert_includes screen, "cat evil<U+202E>txt.sh"
    assert_includes screen, "out<U+200B>put"
    assert_includes screen, "Read done."
    OVERRIDES.each { |character| refute_includes screen, character }
  end

  def test_a_notice_and_the_words_of_the_user_are_each_drawn_their_own_way
    clocked = ClockedApp.new
    clocked.app.notice("Cannot read a\u202Eb")
    clocked.settle

    assert_includes clocked.lines.join("\n"), "Cannot read a<U+202E>b"
  end

  def test_a_diff_on_the_screen_shows_them_and_the_export_keeps_them
    diff = "+1 if role != \"user\u202E\""
    clocked = ClockedApp.new
    clocked.start_tool("c1", "write", { "path" => "a.rb", "content" => "x" })
    result = TLRuby::Tools::Result.new([TLRuby::LLM::Text.new("ok")], details: { diff: diff })
    clocked.app.receive(TLRuby::Agent::Event.new(type: "tool_execution_end", tool_call_id: "c1", result: result,
                                                 is_error: false))
    clocked.settle

    assert_includes clocked.lines.join("\n"), "user<U+202E>\""
    exported = TLRuby::TUI::DiffView.numbered(diff).flat_map { |row| row.map(&:first) }.join
    assert_includes exported, "\u202E"
  end
end
