# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"
require "support/fake_clock"
require "tlruby/tui/escape"

class EscTest < Minitest::Test
  def setup
    @clock = FakeClock.new
    @escape = TLRuby::TUI::Escape.new(clock: @clock)
    @history = TLRuby::TUI::History.new
    @editor = TLRuby::TUI::Editor.new(history: @history)
    @keys = TLRuby::TUI::Keybindings.new
  end

  def state(**what) = TLRuby::TUI::Escape::State.new(**what)

  def press(after: 0.1, **what)
    @clock.pass(after)
    @escape.next_action(state(**what))
  end

  def ctrl_c(after: 0.1, **what)
    @clock.pass(after)
    @escape.clear_action(**what)
  end

  # The fullest of what the bottom row may say, or nil.
  def note(keys = @keys) = @escape.hint(keys)&.first

  def up
    @editor.perform("tui.editor.cursorUp")
    @editor.text
  end

  # --- the order of Esc ---

  # ledger: REQ-TUI-6 "메뉴가 열린 채 실행 중"
  def test_an_open_menu_is_closed_before_the_run_is_interrupted
    assert_equal :close_menu, press(menu: true, working: true, draft: "/mo")
    assert_equal :interrupt, press(working: true, draft: "/mo")
  end

  def test_a_viewed_subagent_is_left_before_anything_is_stopped
    assert_equal :leave_subagent, press(subagent: true, compacting: true, working: true)
    assert_equal :close_menu, press(menu: true, subagent: true)
  end

  # ledger: REQ-TUI-6 "재시도 대기 중"
  def test_a_waiting_retry_is_cancelled_before_the_run_is_interrupted
    assert_equal :cancel_retry, press(retrying: true, working: true)
  end

  def test_compaction_is_cancelled_before_a_retry_and_a_run
    assert_equal :cancel_compaction, press(compacting: true, retrying: true, working: true)
  end

  # ledger: REQ-TUI-6 "입력이 있을 때 한 번"
  def test_one_esc_keeps_the_draft
    assert_equal :hint_clear, press(draft: "글"), "one Esc cleared the draft"
  end

  # ledger: REQ-TUI-6 "입력이 있을 때 두 번"
  def test_a_second_esc_clears_the_draft
    press(draft: "글")

    assert_equal :clear_draft, press(draft: "글")
    assert_equal :hint_clear, press(draft: "새 글"), "a third Esc was taken as part of the pair"
  end

  def test_a_second_esc_counts_for_two_seconds_and_is_a_first_one_after
    press(draft: "글")

    assert_equal :hint_clear, press(after: 2.0, draft: "글")
    assert_equal :clear_draft, press(after: 1.99, draft: "글")
  end

  def test_a_slow_second_esc_clears
    press(draft: "글")

    assert_equal :clear_draft, press(after: 1.9, draft: "글"), "a second Esc after 1.9 s was taken for a first one"
  end

  def test_a_changed_draft_starts_the_pair_again
    press(draft: "글")

    assert_equal :hint_clear, press(draft: "글을 더 씀")
  end

  # ledger: REQ-TUI-6 "빈 입력에서 두 번"
  def test_two_escs_in_an_empty_box_open_the_branches
    assert_equal :hint_branches, press(draft: "", branches: true)
    assert_equal :open_branches, press(draft: "", branches: true)
  end

  def test_without_a_branch_list_an_esc_in_an_empty_box_offers_nothing
    assert_equal :ignore, press(draft: "")
    assert_nil note
    assert_equal :ignore, press(draft: "")
  end

  def test_a_box_with_only_blank_lines_counts_as_empty
    assert_equal :hint_branches, press(draft: "  \n ", branches: true)
  end

  def test_an_esc_between_two_others_that_did_something_else_breaks_the_pair
    press(draft: "글")
    press(menu: true, draft: "글")

    assert_equal :hint_clear, press(draft: "글")
  end

  def test_another_key_between_two_escs_breaks_the_pair
    press(draft: "글")
    @escape.forget

    assert_nil note
    assert_equal :hint_clear, press(draft: "글")
  end

  # ledger: REQ-TUI-6 "중단 직후 이어 누름"
  def test_escs_that_follow_an_interrupt_are_ignored_until_a_pause
    assert_equal :interrupt, press(working: true, draft: "글")
    assert_equal :ignore, press(working: true, draft: "글")
    assert_equal :ignore, press(after: 0.4, draft: "예약한 글\n\n글")
    assert_equal :ignore, press(after: 0.4, draft: "예약한 글\n\n글")
    assert_equal :hint_clear, press(after: 0.5, draft: "예약한 글\n\n글")
  end

  def test_escs_that_follow_a_cancelled_retry_are_ignored_too
    press(retrying: true, working: true)

    assert_equal :ignore, press(working: true)
  end

  def test_another_key_after_an_interrupt_ends_the_burst
    press(working: true)
    @escape.forget

    assert_equal :interrupt, press(working: true), "an Esc on a new run was taken for one that followed"
  end

  def test_a_menu_opened_right_after_an_interrupt_still_closes
    press(working: true)

    assert_equal :close_menu, press(menu: true)
  end

  # --- what the bottom row says ---

  # ledger: REQ-TUI-6 "다음에 무엇이 일어나는지 안내 문구"
  def test_the_hint_says_what_the_next_esc_does
    assert_nil note
    press(draft: "글")

    assert_equal "Press Esc again to clear", note
    press(draft: "글")

    assert_equal "Cleared · ↑ to restore", note
    @escape.forget
    press(draft: "", branches: true)

    assert_equal "Press Esc again to open branches", note
    @clock.pass(1.9)

    assert_equal "Press Esc again to open branches", note
    @clock.pass(0.1)

    assert_nil note
  end

  def test_the_note_after_a_clear_stays_as_long_as_the_one_of_ctrl_c
    press(draft: "글")
    press(draft: "글")
    @clock.pass(1.9)

    assert_equal "Cleared · ↑ to restore", note
    @clock.pass(0.1)

    assert_nil note
  end

  def test_the_hint_names_the_keys_of_the_settings
    keys = TLRuby::TUI::Keybindings.new({ "app.clear" => "ctrl+g", "app.interrupt" => "ctrl+x",
                                          "tui.editor.cursorUp" => "ctrl+p" })
    ctrl_c(draft: "글")

    assert_equal "Cleared · Ctrl+P to restore · Press Ctrl+G again to exit", note(keys)
    @escape.forget
    press(draft: "글")

    assert_equal "Press Ctrl+X again to clear", note(keys)
  end

  def test_the_hint_has_shorter_forms_for_a_narrow_row
    ctrl_c(draft: "글")

    assert_equal ["Cleared · ↑ to restore · Press Ctrl+C again to exit",
                  "Cleared · ↑ to restore · Ctrl+C again to exit",
                  "Ctrl+C again to exit"], @escape.hint(@keys)
  end

  # --- queued messages ---

  # ledger: REQ-TUI-7 "예약 메시지 두 개"
  def test_two_queued_messages_come_back_before_the_draft
    restored = TLRuby::TUI::Escape.restore(["먼저 한 것", "그 다음 것"], "쓰던 글")

    assert_equal "먼저 한 것\n\n그 다음 것\n\n쓰던 글", restored.text
    assert_equal 0, restored.images
  end

  def test_blank_parts_are_left_out_of_what_comes_back
    assert_equal "a", TLRuby::TUI::Escape.restore(["a", "  "], "\n").text
  end

  # ledger: REQ-TUI-7 "이미지가 붙은 글"
  def test_a_queued_message_with_images_gives_back_its_text_and_counts_the_images
    image = TLRuby::LLM::Image.new(data: "aGk=", mime_type: "image/png")
    restored = TLRuby::TUI::Escape.restore([[TLRuby::LLM::Text.new("이 그림 "), image, image,
                                             TLRuby::LLM::Text.new("봐 줘")]], "")

    assert_equal "이 그림 봐 줘", restored.text
    assert_equal 2, restored.images
  end

  def test_a_cleared_draft_comes_back_with_the_up_key
    @editor.replace("지울 글\n둘째 줄")
    TLRuby::TUI::Escape.clear_draft(@editor, @history)

    assert_empty @editor.text
    assert_equal "지울 글\n둘째 줄", up
  end

  def test_clearing_an_empty_box_adds_nothing_to_the_history
    TLRuby::TUI::Escape.clear_draft(@editor, @history)

    assert_equal 0, @history.size
  end

  # --- Ctrl+C ---

  # ledger: REQ-TUI-7 "Ctrl+C 한 번은 지우기"
  def test_one_ctrl_c_clears_the_box_and_the_text_can_be_fetched_back
    @editor.replace("쓰던 글")

    assert_equal :clear_draft, ctrl_c(draft: @editor.text)
    TLRuby::TUI::Escape.clear_draft(@editor, @history)

    assert_empty @editor.text
    assert_equal "Cleared · ↑ to restore · Press Ctrl+C again to exit", note
    assert_equal "쓰던 글", up
  end

  def test_one_ctrl_c_in_an_empty_box_says_only_how_to_exit
    ctrl_c(draft: " \n")

    assert_equal "Press Ctrl+C again to exit", note
  end

  # ledger: REQ-TUI-7 "2초 안에 두 번은 종료"
  def test_a_second_ctrl_c_within_two_seconds_quits
    ctrl_c

    assert_equal :quit, ctrl_c(after: 1.9)
  end

  def test_a_second_ctrl_c_after_two_seconds_is_a_first_one_with_a_new_hint
    ctrl_c
    @clock.pass(2.1)

    assert_nil note
    assert_equal :clear_draft, ctrl_c
    assert_equal "Press Ctrl+C again to exit", note
    assert_equal :quit, ctrl_c(after: 1.9)
  end

  def test_the_hint_is_gone_exactly_when_a_second_press_stops_counting
    ctrl_c
    @clock.pass(1.999)

    assert_equal "Press Ctrl+C again to exit", note
    @clock.pass(0.001)

    assert_nil note
    assert_equal :clear_draft, ctrl_c(after: 0)
  end

  def test_another_key_between_two_ctrl_cs_starts_again
    ctrl_c
    @escape.forget

    assert_nil note
    assert_equal :clear_draft, ctrl_c
  end

  def test_an_esc_between_two_ctrl_cs_starts_again
    ctrl_c
    press

    assert_equal :clear_draft, ctrl_c
  end

  def test_a_ctrl_c_that_only_closes_a_menu_is_not_the_first_of_two
    assert_equal :close_menu, ctrl_c(menu: true, draft: "글")
    assert_nil note
    assert_equal :clear_draft, ctrl_c(draft: "글"), "closing a menu and one Ctrl+C quit"
    assert_equal "Cleared · ↑ to restore · Press Ctrl+C again to exit", note
  end

  # --- a held key, without the enhanced keyboard ---

  def plain
    @escape.plain_repeats = true
    @acted = []
  end

  # A press of +action+ that reaches App +after+ seconds: what is acted on at
  # once or once its wait is over is put in @acted.
  def hit(action, after:, queued: false)
    @clock.pass(after)
    @escape.release { @acted << @waited }
    @escape.queued = queued
    @acted << action if @escape.admit(action)
    @waited = action
  end

  def wait(seconds)
    @clock.pass(seconds)
    @escape.release { @acted << @waited }
  end

  def test_with_the_enhanced_keyboard_every_press_is_acted_on_at_once
    assert @escape.admit("app.clear")
    assert @escape.admit("app.clear")
    assert_nil @escape.waits_until
  end

  def test_a_press_that_follows_one_of_its_key_is_acted_on_after_a_short_wait
    plain
    hit("app.clear", after: 0.1)
    hit("app.clear", after: 0.15)

    assert_equal ["app.clear"], @acted
    assert_in_delta @clock.call + 0.1, @escape.waits_until
    wait(0.09)

    assert_equal ["app.clear"], @acted
    wait(0.01)

    assert_equal %w[app.clear app.clear], @acted
    assert_nil @escape.waits_until
  end

  def test_a_held_key_is_one_press
    plain
    hit("app.clear", after: 0.1)
    hit("app.clear", after: 0.5)
    20.times { hit("app.clear", after: 0.033) }
    wait(1.0)

    assert_equal ["app.clear"], @acted, "a held key was taken for two presses"
  end

  # What waited while tlruby was busy is read all at once: +queued+ is every
  # press of it but the first.
  def test_two_presses_that_queued_are_two
    plain
    hit("app.clear", after: 1.0)
    hit("app.clear", after: 0, queued: true)
    wait(0.1)

    assert_equal %w[app.clear app.clear], @acted
  end

  def test_two_presses_that_queued_after_an_older_one_are_both_counted
    plain
    hit("app.clear", after: 0.1)
    hit("app.clear", after: 5.0)
    hit("app.clear", after: 0, queued: true)
    wait(0.1)

    assert_equal ["app.clear"] * 3, @acted
  end

  def test_a_held_key_that_queued_is_one_press
    plain
    hit("app.clear", after: 1.0)
    10.times { hit("app.clear", after: 0, queued: true) }
    wait(0.1)

    assert_equal ["app.clear"], @acted
  end

  def test_two_queued_presses_of_a_key_that_is_still_held_are_one
    plain
    hit("app.clear", after: 1.0)
    hit("app.clear", after: 0, queued: true)
    hit("app.clear", after: 0.033)
    wait(0.1)

    assert_equal ["app.clear"], @acted
  end

  def test_repeats_that_queued_in_the_middle_of_a_held_key_are_no_press
    plain
    hit("app.clear", after: 1.0)
    hit("app.clear", after: 0.5)
    hit("app.clear", after: 0.033)
    hit("app.clear", after: 0.04)
    hit("app.clear", after: 0, queued: true)
    wait(0.1)

    assert_equal ["app.clear"], @acted
  end

  def test_another_action_is_not_a_repeat
    plain
    hit("app.clear", after: 0.1)
    hit("app.interrupt", after: 0.01)
    hit(nil, after: 0.01)
    hit("app.interrupt", after: 0.01)

    assert_equal ["app.clear", "app.interrupt", nil, "app.interrupt"], @acted
  end

  def test_a_second_press_in_time_still_quits_after_its_wait
    plain
    @escape.admit("app.clear")
    ctrl_c(after: 0)
    @clock.pass(1.95)
    @escape.admit("app.clear")
    @clock.pass(0.1)
    said = nil
    @escape.release { said = @escape.clear_action }

    assert_equal :quit, said, "the wait made the press too late"
  end
end

# The keys and the bottom row of the full screen.
class EscScreenTest < Minitest::Test
  HINT = "Press Ctrl+C again to exit"
  CLEARED = "Cleared · ↑ to restore · Press Ctrl+C again to exit"

  def screen(env = ClockedApp::TRUECOLOR, **size)
    clocked = ClockedApp.new(env, **size)
    quits = [] #: Array[Integer]
    clocked.app.define_singleton_method(:quit) { |status| quits << status }
    clocked.draw
    [clocked, quits]
  end

  def key(clocked, name, *modifiers)
    clocked.app.handle({ type: :key, key: name, modifiers: modifiers, kind: :press })
  end

  def ctrl_c(clocked) = key(clocked, "c", :ctrl)

  def type(clocked, text) = text.each_char { |char| key(clocked, char) }

  # Lets the frame of what was just pressed be drawn.
  def shown(clocked)
    clocked.advance(0.05)
    clocked
  end

  def bottom(clocked) = clocked.lines.last.strip

  def box(clocked)
    rules = clocked.lines.each_index.select { |y| clocked.lines[y].start_with?("───") }
    clocked.lines[(rules[-2] + 1)...rules.last].map(&:rstrip)
  end

  def test_one_ctrl_c_says_at_once_that_it_cleared_and_what_the_next_does
    clocked, quits = screen
    type(clocked, "draft")
    ctrl_c(clocked)

    assert_equal CLEARED, bottom(shown(clocked))
    assert_equal [""], box(clocked)
    assert clocked.cells_of("Press").all? { |_, _, _, bold, _| bold }, "the hint does not stand out"
    assert_empty quits
    key(clocked, :up)

    assert_equal ["draft"], box(shown(clocked))
    refute_includes bottom(clocked), "Ctrl+C"
  end

  def test_the_hint_goes_by_itself_after_two_seconds_and_nothing_is_drawn_between
    clocked, = screen
    clocked.settle
    ctrl_c(clocked)

    assert_equal HINT, bottom(shown(clocked))
    draws = clocked.draws
    clocked.advance(1.8)

    assert_equal draws, clocked.draws, "something was redrawn while nothing changed"
    assert_equal HINT, bottom(clocked)
    clocked.advance(0.2)

    assert_equal draws + 1, clocked.draws
    assert_includes bottom(clocked), "claude-opus-5-5"
    refute_includes bottom(clocked), "Ctrl+C"
    assert_nil clocked.app.due, "a timer is left"
  end

  def test_two_presses_on_the_screen_quit_only_within_two_seconds
    clocked, quits = screen
    ctrl_c(clocked)
    shown(clocked).advance(2.05)
    ctrl_c(clocked)

    assert_empty quits
    assert_equal HINT, bottom(shown(clocked))
    clocked.advance(1.8)
    ctrl_c(clocked)

    assert_equal [0], quits
  end

  def test_two_presses_with_no_frame_between_them_quit
    clocked, quits = screen
    type(clocked, "draft")
    draws = clocked.draws
    ctrl_c(clocked)
    ctrl_c(clocked)

    assert_equal [0], quits
    assert_equal draws, clocked.draws
  end

  def test_another_key_takes_the_hint_away_and_the_next_press_is_a_first_one
    clocked, quits = screen
    ctrl_c(clocked)
    shown(clocked)
    type(clocked, "a")

    refute_includes bottom(shown(clocked)), "Ctrl+C"
    ctrl_c(clocked)

    assert_empty quits
    assert_equal CLEARED, bottom(shown(clocked))
  end

  def test_a_paste_is_another_key_too
    clocked, quits = screen
    ctrl_c(clocked)
    clocked.app.handle({ type: :paste, text: "pasted" })

    refute_includes bottom(shown(clocked)), "Ctrl+C"
    ctrl_c(clocked)

    assert_empty quits
  end

  def test_during_a_run_the_words_of_the_run_stay_beside_the_hint
    clocked, = screen(cols: 120)
    clocked.start_tool
    ctrl_c(clocked)
    shown(clocked)

    assert_includes bottom(clocked), "Running bash"
    assert_includes bottom(clocked), "esc to interrupt"
    assert_includes bottom(clocked), HINT
  end

  def test_at_50_columns_and_without_colour_the_hint_reads_whole
    clocked, = screen({ "NO_COLOR" => "1" }, cols: 50)
    type(clocked, "draft")
    ctrl_c(clocked)

    assert_equal "Cleared · ↑ to restore · Ctrl+C again to exit", bottom(shown(clocked))
    assert clocked.cells_of("again").all? { |_, _, _, bold, _| bold }
  end

  def test_at_50_columns_during_a_run_the_hint_takes_a_row_of_its_own
    clocked, = screen(cols: 50)
    clocked.start_tool
    shown(clocked)
    ctrl_c(clocked)
    shown(clocked)

    assert_includes clocked.lines[-2], "Running bash"
    assert_includes clocked.lines[-2], "esc to interrupt"
    assert_equal HINT, bottom(clocked)
    clocked.advance(2.0)

    assert_includes bottom(clocked), "Running bash"
    refute(clocked.lines.any? { |line| line.include?("Ctrl+C") })
  end

  def test_no_size_of_screen_breaks_the_hint
    [1, 2, 3, 10, 21, 30].each do |cols|
      [1, 2, 3, 6].each do |rows|
        clocked, = screen(cols: cols, rows: rows)
        clocked.start_tool
        ctrl_c(clocked)
        shown(clocked)

        assert_equal rows, clocked.lines.size
      end
    end
  end

  def test_esc_clears_at_the_second_press_and_says_so
    clocked, = screen
    type(clocked, "draft")
    key(clocked, :esc)

    assert_equal "Press Esc again to clear", bottom(shown(clocked))
    assert_equal ["draft"], box(clocked)
    key(clocked, :esc)

    assert_equal "Cleared · ↑ to restore", bottom(shown(clocked))
    assert_equal [""], box(clocked)
    key(clocked, :up)

    assert_equal ["draft"], box(shown(clocked))
  end

  def test_an_esc_in_an_empty_box_says_that_a_second_opens_the_branches
    clocked, = screen
    clocked.settle
    key(clocked, :esc)

    assert_equal "Press Esc again to open branches", bottom(shown(clocked))
  end

  def test_a_slow_second_esc_on_the_screen_clears_and_another_key_in_between_does_not
    clocked, = screen
    type(clocked, "draft")
    key(clocked, :esc)
    shown(clocked).advance(1.8)
    key(clocked, :left)
    key(clocked, :esc)

    assert_equal ["draft"], box(shown(clocked)), "a key between the two did not reset the pair"
    clocked.advance(1.8)
    key(clocked, :esc)

    assert_equal [""], box(shown(clocked))
  end

  def test_a_ctrl_c_that_closes_the_search_is_not_the_first_of_two
    clocked, quits = screen
    type(clocked, "draft")
    key(clocked, "r", :ctrl)
    ctrl_c(clocked)

    refute_includes bottom(shown(clocked)), "Ctrl+C"
    assert_equal ["draft"], box(clocked)
    ctrl_c(clocked)

    assert_empty quits
    assert_equal CLEARED, bottom(shown(clocked))
  end

  # --- a held key ---

  def held(clocked, name, *modifiers, kind: :repeat)
    clocked.app.handle({ type: :key, key: name, modifiers: modifiers, kind: kind })
  end

  def test_a_held_ctrl_c_of_the_enhanced_keyboard_is_one_press
    clocked, quits = screen
    type(clocked, "draft")
    ctrl_c(clocked)
    shown(clocked)
    20.times { held(clocked, "c", :ctrl) }

    assert_empty quits, "holding Ctrl+C quit"
    assert_equal CLEARED, bottom(shown(clocked))
    ctrl_c(clocked)

    assert_equal [0], quits, "a repeat was taken for another key"
  end

  def test_a_held_esc_of_the_enhanced_keyboard_is_one_press
    clocked, = screen
    type(clocked, "draft")
    key(clocked, :esc)
    20.times { held(clocked, :esc) }

    assert_equal ["draft"], box(shown(clocked)), "holding Esc cleared the draft"
    assert_equal "Press Esc again to clear", bottom(clocked)
  end

  # A terminal that sends a held key as one press after another: the first
  # repeat comes after the delay of the keyboard and then one every 33 ms.
  def hold(clocked, name, *modifiers)
    key(clocked, name, *modifiers)
    clocked.advance(0.5)
    20.times do
      key(clocked, name, *modifiers)
      clocked.advance(0.033)
    end
    clocked.advance(1.0)
  end

  def plain_screen
    clocked, quits = screen
    clocked.app.instance_variable_get(:@escape).plain_repeats = true
    [clocked, quits]
  end

  def test_a_held_ctrl_c_of_a_plain_terminal_does_not_quit
    clocked, quits = plain_screen
    type(clocked, "draft")
    hold(clocked, "c", :ctrl)

    assert_empty quits, "holding Ctrl+C quit"
    key(clocked, :up)

    assert_equal ["draft"], box(shown(clocked))
  end

  def test_a_held_esc_of_a_plain_terminal_clears_nothing
    clocked, = plain_screen
    type(clocked, "draft")
    hold(clocked, :esc)

    assert_equal ["draft"], box(shown(clocked)), "holding Esc cleared the draft"
  end

  def test_a_held_ctrl_c_that_began_on_the_search_keeps_the_draft
    clocked, quits = plain_screen
    type(clocked, "draft")
    key(clocked, "r", :ctrl)
    hold(clocked, "c", :ctrl)

    assert_empty quits
    assert_equal ["draft"], box(shown(clocked)), "holding Ctrl+C cleared the draft"
  end

  def test_two_fast_presses_of_a_plain_terminal_still_quit
    clocked, quits = plain_screen
    type(clocked, "draft")
    ctrl_c(clocked)

    assert_equal CLEARED, bottom(shown(clocked))
    clocked.advance(0.1)
    ctrl_c(clocked)
    clocked.advance(0.099)

    assert_empty quits
    clocked.advance(0.002)

    assert_equal [0], quits
  end

  def test_two_ctrl_cs_of_a_plain_terminal_that_queued_quit
    clocked, quits = plain_screen
    type(clocked, "draft")
    ctrl_c(clocked)
    clocked.app.instance_variable_get(:@escape).queued = true
    ctrl_c(clocked)
    clocked.advance(0.101)

    assert_equal [0], quits
  end

  def test_another_key_has_the_waiting_press_acted_on_first
    clocked, = plain_screen
    type(clocked, "draft")
    key(clocked, :esc)
    clocked.advance(0.3)
    key(clocked, :esc)
    type(clocked, "x")

    assert_equal ["x"], box(shown(clocked))
  end

  def test_a_held_esc_that_answered_a_question_does_not_go_on_to_stop_the_run
    clocked, = plain_screen
    cancel = TLRuby::Agent::Cancel.new
    clocked.app.instance_variable_set(:@cancel, cancel)
    clocked.app.instance_variable_set(:@running, true)
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => "ls" })
    asked = Thread.new { clocked.app.ask("Run this command?", call) }
    sleep 0.005 until clocked.app.instance_variable_get(:@question) || !asked.alive?
    settled(clocked)
    key(clocked, :esc)

    refute_equal true, asked.value
    clocked.advance(0.5)
    10.times do
      key(clocked, :esc)
      clocked.advance(0.033)
    end

    refute_predicate cancel, :aborted?, "holding Esc stopped the run"
  end

  # Draws the question and waits until it takes an answer.
  def settled(clocked)
    shown(clocked)
    clocked.jump(TLRuby::TUI::Popup::Approval::QUIET)
    clocked
  end

  def test_an_esc_on_a_question_answers_no_and_interrupts_nothing
    clocked, = screen
    cancel = TLRuby::Agent::Cancel.new
    clocked.app.instance_variable_set(:@cancel, cancel)
    clocked.app.instance_variable_set(:@running, true)
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => "ls" })
    asked = Thread.new { clocked.app.ask("Run this command?", call) }
    sleep 0.005 until clocked.app.instance_variable_get(:@question) || !asked.alive?
    settled(clocked)

    assert(clocked.lines.any? { |line| line.include?("Esc refuse") })
    key(clocked, :esc)

    refute_equal true, asked.value
    refute_predicate cancel, :aborted?, "the run was stopped"
  end

  def test_a_run_that_is_cancelled_refuses_the_question_that_waits
    clocked, = screen
    cancel = TLRuby::Agent::Cancel.new
    clocked.app.instance_variable_set(:@cancel, cancel)
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => "ls" })
    asked = Thread.new { clocked.app.ask("Run this command?", call) }
    sleep 0.005 until clocked.app.instance_variable_get(:@question) || !asked.alive?
    cancel.abort!

    refute_equal true, asked.value
  end
end
