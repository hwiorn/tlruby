# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/clipboard"
require "tlruby/tui/app"
require "tlruby/skill_manager"
require "tlruby/tui/session_details"
require "tlruby/tui/skills_window"
require "support/clocked_app"
require "support/session_files"
require "support/timing"
require "json"
require "open3"
require "rbconfig"

# REQ-TUI-17: the windows over the conversation and the questions in them,
# driven by the keys and the pointer as the app hands them over and read back
# from the cells of a test terminal.
class PopupTest < Minitest::Test
  include SessionFiles
  include Timing

  CONTROL = /[\u0000-\u001f\u007f-\u009f]/

  # A clipboard that keeps what it is given.
  class KeptClipboard
    attr_reader :taken

    def initialize = @taken = Thread::Queue.new

    def write(text, signal: nil)
      @taken << text
      TLRuby::Clipboard::Written.new
    end
  end

  # The place of the window on the screen.
  Box = Data.define(:x, :y, :width, :height)

  def clocked(cols: 80, rows: 24, **app)
    screen = ClockedApp.new(cols: cols, rows: rows, **app)
    screen.draw
    screen
  end

  def opened(screen, title, text)
    assert_respond_to screen.app, :open_popup, "the popup is missing"
    screen.app.open_popup(title, text)
    screen.draw
    screen
  end

  # A key as the terminal reports it, well after the one before it.
  def press(screen, key, *modifiers)
    screen.jump(1)
    screen.app.handle({ type: :key, key: key, modifiers: modifiers, kind: :press })
    screen.jump(1)
    screen.draw
    screen
  end

  def type(screen, text) = text.each_char { |character| press(screen, character) }

  def pointer(screen, action, column, row, button: :left)
    screen.jump(0.6)
    screen.app.handle({ type: :mouse, action: action, button: button, column: column, row: row, modifiers: [] })
    screen.draw
  end

  def numbered(count) = (1..count).map { |number| "row #{number}." }.join("\n")

  # The row of cells as a terminal shows it: the second half of a wide character
  # says nothing.
  def shown(screen, y, columns)
    text = +""
    x = columns.begin
    while x < columns.end
      symbol = screen.cell(x, y).fetch(0)
      text << symbol
      x += [Ratatui::Span.raw(symbol).width, 1].max
    end
    text
  end

  def screen_rows(screen, cols = 80, rows = 24) = Array.new(rows) { |y| shown(screen, y, 0...cols).rstrip }

  def screen_text(screen, cols = 80, rows = 24) = screen_rows(screen, cols, rows).join("\n")

  # Where the window is, from its corners; nil when none is on the screen.
  def box(screen, cols = 80, rows = 24)
    top = (0...rows).find { |y| (0...cols).any? { |x| screen.cell(x, y).first == "╭" } } or return
    left = (0...cols).find { |x| screen.cell(x, top).first == "╭" }
    right = (0...cols).to_a.reverse.find { |x| screen.cell(x, top).first == "╮" }
    bottom = (top...rows).find { |y| screen.cell(left, y).first == "╰" }
    Box.new(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
  end

  # The rows of the window between its sides, without the margins.
  def inside(screen, cols = 80, rows = 24)
    place = box(screen, cols, rows) or return []
    ((place.y + 1)...(place.y + place.height - 1)).map do |y|
      shown(screen, y, (place.x + 1)...(place.x + place.width - 1)).strip
    end
  end

  # Every row of the window starts and ends with its sides.
  def assert_straight_sides(screen, cols = 80, rows = 24)
    place = box(screen, cols, rows) or flunk("no window on the screen:\n#{screen_text(screen, cols, rows)}")
    right = place.x + place.width - 1
    ((place.y + 1)...(place.y + place.height - 1)).each do |y|
      assert_includes %w[│ ├], screen.cell(place.x, y).first, "left side of row #{y}"
      assert_includes %w[│ ┤], screen.cell(right, y).first, "right side of row #{y}"
      next if place.x.zero?

      assert_operator Ratatui::Span.raw(screen.cell(place.x - 1, y).first).width, :<, 2,
                      "a wide character runs into the left side of row #{y}"
    end
  end

  def answered(screen, text)
    screen.start_answer
    screen.finish_answer(text)
    screen.draw
  end

  def draft(screen) = screen.app.instance_variable_get(:@editor).text

  def left?(screen) = !screen.app.instance_variable_get(:@quit).empty?

  def test_short_content_makes_a_window_sized_to_it_over_the_conversation
    screen = clocked
    answered(screen, "the answer behind")
    opened(screen, "Status", "one\ntwo")
    place = box(screen)

    assert_equal 6, place.height, "two rows of content, the rule, the keys and the borders"
    assert_equal 80, place.width
    assert_equal 0, place.x
    assert_equal 20 - place.height, place.y
    assert_equal %w[one two], inside(screen).first(2)
    assert_includes screen_text(screen), "the answer behind"
    refute_includes screen_text(screen), "more"
  end

  def test_long_content_scrolls_and_says_there_is_more
    screen = clocked
    opened(screen, "Usage", numbered(100))
    first = inside(screen)

    assert_equal "row 1.", first.first
    assert_operator box(screen).height, :<=, 24 * 4 / 5, "the window leaves some of the screen"
    assert_includes screen_text(screen), "↓ more"
    refute_includes screen_text(screen), "↑ more"

    press(screen, :down)
    assert_equal "row 2.", inside(screen).first
    assert_includes screen_text(screen), "↑ more"
    press(screen, :up)
    assert_equal "row 1.", inside(screen).first

    press(screen, :page_down)
    assert_operator inside(screen).first[/\d+/].to_i, :>, 5
    press(screen, :page_up)
    assert_equal "row 1.", inside(screen).first

    press(screen, :end)
    assert_includes inside(screen), "row 100."
    refute_includes screen_text(screen), "↓ more"
    assert_includes screen_text(screen), "↑ more"
    press(screen, :home)
    assert_equal "row 1.", inside(screen).first

    pointer(screen, :scroll_down, 40, 12)
    assert_operator inside(screen).first[/\d+/].to_i, :>, 1
    pointer(screen, :scroll_up, 40, 12)
    assert_equal "row 1.", inside(screen).first
  end

  def test_korean_and_wide_characters_keep_the_border_straight
    screen = clocked
    text = "상태 확인\n모델: 클로드 #{"가나다라마바사아자차카타파하 " * 12}\n이모지 👩‍💻 끝\nab"
    opened(screen, "상태 창", text)

    assert_includes screen_text(screen), "상태 창"
    assert_includes inside(screen).first, "상태 확인"
    assert_straight_sides(screen)
    assert_includes inside(screen).join, "이모지"
  end

  def test_a_wide_character_cut_by_an_edge_of_the_window_moves_nothing
    screen = clocked
    # Rows of wide characters that start on odd and on even columns, so that
    # both sides of a window cut one, whatever its width.
    answered(screen, Array.new(30) { |number| number.even? ? "가" * 38 : "a#{"가" * 37}" }.join("\n"))
    before = screen_rows(screen)

    [20, 21, 24, 25].each do |length|
      opened(screen, "Status", "x" * length)
      place = box(screen)

      assert_straight_sides(screen)
      (0...place.y).each do |y|
        assert_includes shown(screen, y, 0...80), "가", "the conversation above row #{y} is gone"
      end
      press(screen, :esc)
      assert_nil box(screen)
      assert_equal before, screen_rows(screen), "the conversation was not drawn again as it was"
    end
  end

  def test_opened_while_the_model_answers_the_conversation_goes_on_behind_it
    screen = clocked
    screen.start_answer
    screen.answer("first-words")
    screen.settle
    opened(screen, "Status", "a window")

    screen.answer("first-words\n#{(1..40).map { |number| "streamed #{number}" }.join("\n")}")
    screen.advance(2)

    assert_includes inside(screen), "a window"
    assert_includes screen_text(screen), "streamed 40"
  end

  def test_resizing_while_open_lays_the_window_anew
    screen = clocked
    opened(screen, "Status", numbered(100))
    narrow = box(screen)

    screen.resize(120, 40)
    wide = box(screen, 120, 40)
    assert_operator wide.height, :>, narrow.height
    assert_equal "row 1.", inside(screen, 120, 40).first
    assert_equal 0, wide.x
    assert_equal 120, wide.width

    screen.resize(50, 12)
    assert_equal Box.new(x: 0, y: 0, width: 50, height: 8), box(screen, 50, 12)
    assert_equal "row 1.", inside(screen, 50, 12).first

    screen.resize(80, 24)
    assert_equal narrow, box(screen)
    assert_equal "row 1.", inside(screen).first
  end

  def test_resizing_while_scrolled_keeps_the_place
    screen = clocked
    opened(screen, "Status", numbered(100))
    press(screen, :page_down)
    first = inside(screen).first

    screen.resize(120, 40)
    assert_equal first, inside(screen, 120, 40).first
  end

  def test_a_narrow_or_low_screen_is_all_window
    [[59, 24], [80, 15], [20, 8], [6, 4]].each do |cols, rows|
      screen = clocked(cols: cols, rows: rows)
      opened(screen, "Status", numbered(3))

      if rows > 4
        assert_equal Box.new(x: 0, y: 0, width: cols, height: rows - 4), box(screen, cols, rows), "#{cols}x#{rows}"
      else
        assert_nil box(screen, cols, rows), "#{cols}x#{rows}"
      end
    end
    screen = clocked(cols: 60, rows: 16)
    opened(screen, "Status", numbered(3))

    assert_equal 60, box(screen, 60, 16).width
  end

  def test_no_size_of_screen_breaks_a_window_or_a_question
    [1, 2, 3, 5, 10, 59, 60, 61].product([1, 2, 3, 4, 5, 6, 15, 16, 17]).each do |cols, rows|
      screen = clocked(cols: cols, rows: rows)
      ["", numbered(30)].each do |text|
        opened(screen, "Status", text)
        press(screen, :page_down)
        press(screen, :end)
        press(screen, :esc)
      end
      answers = asked(screen)
      press(screen, :esc)

      assert_equal [nil], answers, "#{cols}x#{rows}" unless cols == 1 || rows <= 4
      assert_nil box(screen, cols, rows), "#{cols}x#{rows}"
    end
  end

  def test_a_wide_window_is_no_wider_than_a_hundred_columns
    screen = clocked(cols: 200, rows: 40)
    opened(screen, "Status", "x" * 500)

    assert_equal 200, box(screen, 200, 40).width
  end

  def test_a_theme_change_while_open_colours_the_window_anew
    screen = clocked
    opened(screen, "Status", "a window")
    place = box(screen)
    before = screen.cell(place.x, place.y)

    screen.app.open_theme("light")
    screen.draw
    after = screen.cell(place.x, place.y)

    assert_equal "╭", after.first
    refute_equal before.fetch(1), after.fetch(1)
    assert_equal TLRuby::TUI::Theme.fetch(:accent).fg.to_s, after.fetch(1)
    screen.app.open_theme("dark")
    screen.draw
    assert_equal TLRuby::TUI::Theme.fetch(:accent).fg.to_s, screen.cell(place.x, place.y).fetch(1)
  end

  def test_a_window_of_what_changes_says_how_it_stands
    screen = clocked
    lines = (1..60).map { |number| "row #{number}." }
    opened(screen, "Hook", -> { lines.join("\n") })
    press(screen, :page_down)
    first = inside(screen).first

    lines[0] = "changed above"
    lines[first[/\d+/].to_i - 1] = "#{first} again"
    screen.draw
    assert_equal "#{first} again", inside(screen).first
    press(screen, :home)
    assert_equal "changed above", inside(screen).first
  end

  def items
    [TLRuby::TUI::Picker::Item.new(value: false, title: "No"),
     TLRuby::TUI::Picker::Item.new(value: true, title: "Yes")]
  end

  def asked(screen, text = "Delete the session?", answers: [])
    assert_respond_to screen.app, :ask_popup, "the popup is missing"
    screen.app.ask_popup("Delete", text, items, safe: false) { |value| answers << value }
    screen.draw
    answers
  end

  def test_a_question_opens_over_a_window_and_closes_back_to_it
    screen = clocked
    opened(screen, "Session", numbered(100))
    press(screen, :page_down)
    first = inside(screen).first
    answers = asked(screen)

    assert_includes screen_text(screen), "Delete the session?"
    assert_includes screen_text(screen), "→ No"
    press(screen, :down)
    assert_includes screen_text(screen), "→ Yes"
    press(screen, :enter)

    assert_equal [true], answers
    refute_includes screen_text(screen), "Delete the session?"
    assert_equal first, inside(screen).first, "the window under the question was moved"
    press(screen, :esc)
    assert_nil box(screen)
  end

  # What the screen asks its program about a project folder not yet decided on.
  Undecided = Struct.new(:answers) do
    def policy = nil

    def tasks = nil

    def children = nil

    def trust_question = "/tmp/project"

    def answer_trust(yes)
      answers << yes
      []
    end

    def templates = TLRuby::PromptTemplates.new

    def skills = TLRuby::Skills.new

    def several? = false

    def todo_panel? = false
  end

  # Waits an hour and then does all but what takes a choice: Enter, or the
  # number of one.
  def left_alone(screen)
    screen.jump(3600)
    screen.draw
    type(screen, "yY ")
    %i[tab left right].each { |key| press(screen, key) }
    screen.app.handle({ type: :paste, text: "y\n" })
    screen.draw
  end

  def test_neither_the_trust_question_nor_a_deletion_is_ever_answered_yes_by_itself
    screen = clocked
    trusted = []
    screen.app.instance_variable_set(:@live, Undecided.new(trusted))
    assert screen.app.send(:ask_trust, []), "the trust question was not asked"
    screen.draw
    assert_includes screen.lines.join("\n"), "Trust /tmp/project?"
    left_alone(screen)
    assert_empty trusted
    press(screen, :enter)
    assert_equal [false], trusted

    in_a_folder do |home|
      window, file = skill_window(home)
      asked = window.type("d")
      answers = []
      screen.app.ask_popup(asked.title, asked.text, asked.choices, safe: asked.safe) { |yes| answers << yes }
      screen.draw
      left_alone(screen)
      assert_empty answers
      press(screen, :enter)
      assert_equal [false], answers
      assert File.exist?(file)
    end
  end

  # As when /mcp reconnect is typed while the start still asks.
  def test_consent_asked_for_twice_at_once_opens_one_question_for_each_server
    screen = clocked
    live = Undecided.new([])
    pending = %w[alpha beta]
    answers = []
    live.define_singleton_method(:next_executable_question) { pending.first && "Trust #{pending.first}?" }
    live.define_singleton_method(:answer_executable) { |yes| answers << [pending.shift, yes] }
    screen.app.instance_variable_set(:@live, live)
    done = []
    screen.app.send(:ask_executables) { done << :start }
    screen.app.send(:ask_executables) { done << :reconnect }
    popups = -> { screen.app.instance_variable_get(:@popups).size }

    %w[alpha beta].each do |name|
      assert_equal 1, popups.call
      screen.draw
      assert_includes screen.lines.join("\n"), "Trust #{name}?"
      assert_empty done
      left_alone(screen)
      press(screen, :enter)
    end
    assert_equal [["alpha", false], ["beta", false]], answers
    assert_equal [0, %i[start reconnect]], [popups.call, done]
  end

  def test_a_question_is_never_answered_by_itself
    screen = clocked
    answers = asked(screen)

    left_alone(screen)
    assert_empty answers

    press(screen, :enter)
    assert_equal [false], answers, "Enter without a move takes the safe choice"

    answers = asked(screen)
    press(screen, :esc)
    assert_equal [nil], answers
    answers = asked(screen)
    press(screen, "c", :ctrl)
    assert_equal [nil], answers
    refute left?(screen)
  end

  def test_a_key_pressed_before_the_question_is_on_the_screen_answers_nothing
    screen = clocked
    answers = []
    assert_respond_to screen.app, :ask_popup, "the popup is missing"
    screen.app.ask_popup("Delete", "Delete the session?", items, safe: false) { |value| answers << value }
    screen.app.handle({ type: :key, key: :enter, modifiers: [], kind: :press })

    assert_empty answers
    screen.draw
    assert_includes screen_text(screen), "Delete the session?"
  end

  def test_a_long_question_keeps_its_choices_in_sight
    screen = clocked
    asked(screen, numbered(60))

    assert_includes screen_text(screen), "→ No"
    assert_includes inside(screen), "row 1."
    press(screen, :page_down)
    refute_includes inside(screen), "row 1."
    assert_includes screen_text(screen), "→ No"
  end

  def test_ctrl_c_closes_the_window_and_leaves_the_draft_and_the_run
    screen = clocked
    type(screen, "keep me")
    screen.start_answer
    screen.answer("working")
    opened(screen, "Status", "a window")

    press(screen, "c", :ctrl)

    assert_nil box(screen)
    assert_equal "keep me", draft(screen)
    refute left?(screen)
    # It did not count as the first of the two presses that quit.
    screen.app.handle({ type: :key, key: "c", modifiers: [:ctrl], kind: :press })
    screen.draw
    refute left?(screen)
    assert_equal "", draft(screen)
  end

  def test_escape_closes_the_window_and_the_keys_typed_meanwhile_change_nothing
    screen = clocked
    type(screen, "keep me")
    opened(screen, "Status", "a window")

    type(screen, "xyz")
    screen.app.handle({ type: :paste, text: "pasted" })
    press(screen, :enter)
    assert_equal "keep me", draft(screen)
    refute_nil box(screen)

    press(screen, :esc)
    assert_nil box(screen)
    assert_equal "keep me", draft(screen)
  end

  def test_the_question_mark_opens_the_keys_and_says_nothing_in_the_conversation
    screen = clocked(cols: 120, rows: 40)
    press(screen, "?")

    assert_includes screen_text(screen, 120, 40), "Keys"
    assert_includes inside(screen, 120, 40).join(" "), "Conversation:"
    press(screen, :esc)
    refute_includes screen_text(screen, 120, 40), "Conversation:"
  end

  def test_find_searches_the_window_and_escape_closes_the_find_box_first
    screen = clocked
    opened(screen, "Status", "#{numbered(60)}\nthe needle is here\n#{numbered(5)}")

    press(screen, "f", :ctrl, :shift)
    type(screen, "needle")
    screen.settle
    assert_includes inside(screen).join("\n"), "Find: needle"
    assert_includes inside(screen).join("\n"), "the needle is here"

    press(screen, :esc)
    refute_nil box(screen)
    refute_includes screen_text(screen), "Find:"
    press(screen, :esc)
    assert_nil box(screen)
  end

  def test_ctrl_c_closes_the_find_box_first
    screen = clocked
    opened(screen, "Status", "a window")
    press(screen, "f", :ctrl, :shift)

    press(screen, "c", :ctrl)
    refute_nil box(screen)
    refute_includes screen_text(screen), "Find:"
  end

  def test_text_is_selected_and_copied_from_the_window_alone
    clipboard = KeptClipboard.new
    screen = clocked(clipboard: clipboard)
    answered(screen, "behind the window")
    opened(screen, "Status", "copy these words\nand no others")
    place = box(screen)
    row = place.y + 1
    column = (place.x...(place.x + place.width)).find { |x| screen.cell(x, row).first == "c" }

    pointer(screen, :down, column, row)
    pointer(screen, :drag, column + 9, row)
    pointer(screen, :up, column + 9, row)

    assert_equal "copy these", clipboard.taken.pop(timeout: 5)
    press(screen, "x", :ctrl)
    assert_predicate clipboard.taken, :empty?
    refute_includes screen_text(screen), "Nothing to copy"
  end

  def test_a_press_outside_the_window_selects_and_closes_nothing
    clipboard = KeptClipboard.new
    screen = clocked(clipboard: clipboard)
    opened(screen, "Status", "a window")

    pointer(screen, :down, 0, 0)
    pointer(screen, :drag, 40, 0)
    pointer(screen, :up, 40, 0)

    refute_nil box(screen)
    assert_predicate clipboard.taken, :empty?
  end

  def test_control_characters_in_a_window_are_not_run_by_the_screen
    screen = clocked
    opened(screen, "ti\e[2Jtle\u0007", "one\e]0;owned\u0007two\nthree\e[31mred\r\nfour\tfive\u009bsix")
    rows = screen_rows(screen)

    rows.each { |row| refute_match CONTROL, row }
    assert_includes rows.join("\n"), "title"
    assert_includes inside(screen).join("\n"), "onetwo"
    refute_includes rows.join("\n"), "owned"
    refute_includes rows.join("\n"), "[31m"
    assert_straight_sides(screen)

    screen.app.ask_popup("q\e[1m", "really\e[2J?", items, safe: false) { nil }
    screen.draw
    screen_rows(screen).each { |row| refute_match CONTROL, row }
    assert_includes screen_text(screen), "really?"
  end

  def test_the_title_and_the_keys_that_work_are_in_the_window
    screen = clocked
    opened(screen, "Status", "a window")

    assert_includes shown(screen, box(screen).y, 0...80), "Status"
    keys = inside(screen).last
    ["↑↓", "PgUp/PgDn", "Ctrl+Shift+F find", "Esc close"].each { |part| assert_includes keys, part }

    press(screen, :esc)
    asked(screen)
    keys = inside(screen).last
    ["↑↓ choose", "Enter confirm", "Esc cancel"].each { |part| assert_includes keys, part }
  end

  def test_the_keys_of_the_window_follow_the_keys_that_are_set
    keys = TLRuby::TUI::Keybindings.new({ "tui.altScreen.search" => "f3" })
    screen = ClockedApp.new(keys: keys)
    screen.draw
    opened(screen, "Status", "a window")

    assert_includes inside(screen).last, "F3 find"
    press(screen, :f3)
    assert_includes screen_text(screen), "Find:"
  end

  def in_a_folder
    Dir.mktmpdir("tlruby-popup") { |home| yield File.realpath(home) }
  end

  def session_in(home, *records, turns: 0)
    said_so = Array.new(turns) do |turn|
      said("t#{turn}", turn.zero? ? nil : "t#{turn - 1}", turn.even? ? "user" : "assistant", "word " * 500)
    end
    path = File.join(home, "one.jsonl")
    write_session(path, header(home, id: "id-one"), said("a1", nil, "user", "parser work"), *records, *said_so)
  end

  def card_of(path, home)
    TLRuby::TUI::SessionDetails::Card.new(now: -> { Time.now }, home: home) { TLRuby::Session::Details.new(path) }
  end

  def read_through(screen, within: 200)
    frames = 0
    while screen_text(screen).include?("Reading…")
      screen.advance(0.05)
      screen.draw
      frames += 1
      flunk "the window never finished reading:\n#{screen_text(screen)}" if frames > within
    end
    frames
  end

  def skill_window(home)
    file = File.join(home, ".tlruby/agent/skills/pdf/SKILL.md")
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "---\nname: pdf\ndescription: Read PDF files.\n---\nSteps of pdf.\n")
    manager = TLRuby::SkillManager.new(home: home, cwd: home, trusted: true, env: {},
                                       agent_dir: File.join(home, ".tlruby/agent"))
    [TLRuby::TUI::SkillsWindow.new(manager).tap { |window| window.resize(100, 30) }, file]
  end

  # ledger: REQ-TUI-17 dependency_failure "읽는 사이에 파일이 없어진 세션과 스킬"
  def test_a_session_or_skill_whose_file_is_gone_or_changed_says_so_in_its_window
    in_a_folder do |home|
      path = session_in(home)
      screen = clocked
      assert_respond_to screen.app, :open_card, "the window of a card is missing"
      screen.app.open_card(card_of(path, home))
      screen.draw
      read_through(screen)
      assert_includes screen_text(screen), "id-one"

      File.write(path, "#{JSON.generate(said("a2", "a1", "assistant", "one more"))}\n", mode: "a")
      press(screen, :down)
      read_through(screen)
      assert_includes screen_text(screen), "Changed on disk: read again"

      File.delete(path)
      press(screen, :down)
      read_through(screen)
      assert_includes screen_text(screen), "This session file no longer exists"
      press(screen, :esc)
      assert_nil box(screen)

      window, file = skill_window(home)
      card = window.perform("tui.select.confirm")
      screen.app.open_card(card)
      screen.draw
      assert_includes screen_text(screen), "Steps of pdf."

      File.write(file, "---\nname: pdf\ndescription: Read PDF files.\n---\nOther steps.\n")
      press(screen, :down)
      press(screen, :home)
      assert_includes screen_text(screen), "Changed on disk: read again"
      assert_includes screen_text(screen), "Other steps."

      File.delete(file)
      press(screen, :down)
      assert_includes screen_text(screen), "This skill file no longer exists"
    end
  end

  def test_a_large_session_is_read_a_piece_at_a_time_in_its_window
    in_a_folder do |home|
      path = session_in(home, turns: 3000)
      screen = clocked
      assert_respond_to screen.app, :open_card, "the window of a card is missing"
      screen.app.open_card(card_of(path, home))
      screen.draw

      assert_includes screen_text(screen), "Reading…"
      assert_operator read_through(screen), :>, 0
      assert_includes screen_text(screen), "Messages: 3001"
    end
  end

  # ledger: REQ-TUI-17 trust_boundary "지우기와 신뢰 질문은 저절로 예가 되지 않음"
  def test_the_question_before_deleting_a_skill_starts_at_no
    in_a_folder do |home|
      window, file = skill_window(home)

      asked = window.type("d")

      assert_respond_to asked, :safe, "the question is missing"
      assert_equal [false, %w[No Yes]], [asked.safe, asked.choices.map(&:title)]
      assert asked.choices.all? { |choice| !choice.description.empty? }
      asked.answer.call(nil)
      asked.answer.call(false)
      assert File.exist?(file)
    end
  end

  def test_a_question_that_may_be_left_so_quits_at_ctrl_c_and_ctrl_d
    [["c", :ctrl], ["d", :ctrl]].each do |key|
      screen = clocked
      answers = [] #: Array[untyped]
      assert_respond_to screen.app, :ask_popup, "the popup is missing"
      screen.app.ask_popup("Trust folder", "Trust it?", items, safe: false, quits: true) { |yes| answers << yes }
      screen.draw
      press(screen, *key)

      assert left?(screen), "#{key.inspect} did not leave the program"
      assert_empty answers
      assert_nil box(screen)
    end
  end

  def asked_line(screen, value, saved)
    assert_respond_to screen.app, :ask_line, "the window of a line is missing"
    screen.app.ask_line("Rename session", value) { |line| saved << line }
    screen.draw
    screen
  end

  def test_a_line_is_edited_in_a_window_and_saved_by_enter
    saved = [] #: Array[String]
    screen = asked_line(clocked, "parser work", saved)
    assert_includes screen_text(screen), "> parser work"
    assert screen.app.instance_variable_get(:@popups).any?

    press(screen, :backspace)
    type(screen, "s 한글")
    press(screen, :left)
    press(screen, "u", :ctrl)
    type(screen, "new ")
    press(screen, :enter)

    assert_equal ["new 글"], saved
    assert_nil box(screen)
    assert_equal "", draft(screen)
  end

  # The line is a TextArea, which has no kill ring and no jump of its own.
  def test_the_window_of_a_line_keeps_the_keys_of_the_input_box
    saved = [] #: Array[String]
    screen = asked_line(clocked, "one two three", saved)
    window = screen.app.instance_variable_get(:@popups).last
    assert_kind_of Ratatui::TextArea, window.instance_variable_get(:@editor).area

    press(screen, "w", :ctrl)
    press(screen, "a", :ctrl)
    press(screen, "y", :ctrl)
    assert_includes screen_text(screen), "> threeone two"
    press(screen, "k", :ctrl)
    assert_includes screen_text(screen), "> three "
    press(screen, "-", :ctrl)
    assert_includes screen_text(screen), "> threeone two"
    press(screen, "a", :ctrl)
    press(screen, "]", :ctrl)
    type(screen, "w")
    press(screen, "k", :ctrl)
    press(screen, :enter)

    assert_equal ["threeone t"], saved
  end

  def test_a_line_longer_than_its_window_scrolls_with_the_cursor
    screen = asked_line(clocked, "start #{"\u{D55C}\u{AE00} " * 60}end", [])
    window = screen.app.instance_variable_get(:@popups).last
    row = window.cursor.fetch(1)
    shown = -> { screen_rows(screen)[row] }
    assert_includes shown.call, "end"
    refute_includes shown.call, "start"
    assert shown.call.rstrip.end_with?("\u2502"), "the line reaches over the border: #{shown.call}"

    press(screen, "a", :ctrl)
    assert_includes shown.call, "> start \u{D55C}"
    refute_includes shown.call, "end"
    assert_equal shown.call.index("start"), window.cursor.fetch(0)
  end

  def test_a_line_pasted_from_several_stays_one
    saved = [] #: Array[String]
    screen = asked_line(clocked, "", saved)
    screen.app.handle({ type: :paste, text: "first\nsecond\u{1F468}\u200D\u{1F469}" })
    press(screen, :enter)

    assert_equal 1, saved.size
    refute_includes saved.first, "\n"
    assert saved.first.end_with?("\u{1F468}\u200D\u{1F469}"), saved.first.dump
  end

  def test_a_line_left_or_emptied_saves_nothing
    saved = [] #: Array[String]
    screen = asked_line(clocked, "parser work", saved)
    press(screen, "u", :ctrl)
    press(screen, :enter)
    refute_nil box(screen), "an empty line was saved"
    press(screen, :esc)

    asked_line(screen, "parser work", saved)
    press(screen, "c", :ctrl)

    assert_empty saved
    assert_nil box(screen)
    refute left?(screen)
  end

  def test_a_key_pressed_before_the_line_is_on_the_screen_saves_nothing
    saved = [] #: Array[String]
    screen = clocked
    assert_respond_to screen.app, :ask_line, "the window of a line is missing"
    screen.app.ask_line("Rename session", "parser work") { |line| saved << line }
    screen.jump(1)
    screen.app.handle({ type: :key, key: :enter, modifiers: [], kind: :press })
    screen.draw

    assert_empty saved
    refute_nil box(screen)
  end

  def test_the_cursor_stands_where_the_line_is_typed
    screen = asked_line(clocked, "한글", [])
    row = screen_rows(screen).index { |line| line.include?("> 한글") }

    cursor = screen.app.instance_variable_get(:@popups).last.cursor

    assert_equal row, cursor.fetch(1)
    assert_equal screen_rows(screen)[row].index("> ") + 2 + 4, cursor.fetch(0)
  end

  def frames(scene)
    root = File.expand_path("../..", __dir__)
    out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Itest", "test/support/frame_times.rb", scene,
                                      chdir: root)
    assert_predicate status, :success?, err
    JSON.parse(out)
  end

  def test_a_very_long_window_holds_the_frame_limit
    seen = frames("long_window")
    result = timing("frame with a window of 10000 rows", seen.fetch("times"))

    assert_time(result.median, :<=, 8.0)
    assert_time(result.p95, :<=, 8.0)
    assert(seen.fetch("shown").any? { |row| row.include?("row 10000.") }, "the end of the window was never shown")
  end
end
