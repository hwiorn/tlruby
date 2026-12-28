# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/tui/keybindings"
require "support/input_box"
require "support/clocked_app"
require "support/session_files"
require "support/tui_session"
require "tlruby/session/store"

# The default keys are Pi's (packages/tui/src/keybindings.ts and
# packages/coding-agent/src/core/keybindings.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.
class KeybindingsTest < Minitest::Test
  # What tlruby does with a key, with the keys it has when nothing is set.
  DEFAULTS = {
    "tui.editor.cursorUp" => %w[up], "tui.editor.cursorDown" => %w[down],
    "tui.editor.historyPrevious" => [], "tui.editor.historyNext" => [],
    "tui.editor.cursorLeft" => %w[left ctrl+b], "tui.editor.cursorRight" => %w[right ctrl+f],
    "tui.editor.cursorWordLeft" => %w[alt+left ctrl+left alt+b],
    "tui.editor.cursorWordRight" => %w[alt+right ctrl+right alt+f],
    "tui.editor.cursorLineStart" => %w[home ctrl+a], "tui.editor.cursorLineEnd" => %w[end ctrl+e],
    "tui.editor.jumpForward" => ["ctrl+]"], "tui.editor.jumpBackward" => ["ctrl+alt+]"],
    "tui.editor.pageUp" => %w[pageUp ctrl+pageUp], "tui.editor.pageDown" => %w[pageDown ctrl+pageDown],
    "tui.editor.deleteCharBackward" => %w[backspace shift+backspace],
    "tui.editor.deleteCharForward" => %w[delete shift+delete ctrl+d],
    "tui.editor.deleteWordBackward" => %w[ctrl+w alt+backspace],
    "tui.editor.deleteWordForward" => %w[alt+d alt+delete], "tui.editor.deleteToLineStart" => %w[ctrl+u],
    "tui.editor.deleteToLineEnd" => %w[ctrl+k], "tui.editor.yank" => %w[ctrl+y],
    "tui.editor.yankPop" => %w[alt+y], "tui.editor.undo" => %w[ctrl+- ctrl+7],
    "tui.input.newLine" => %w[shift+enter ctrl+j], "tui.input.submit" => %w[enter],
    "app.interrupt" => %w[escape], "app.clear" => %w[ctrl+c], "app.exit" => %w[ctrl+d],
    "app.suspend" => %w[ctrl+z], "app.editor.external" => %w[ctrl+g],
    "app.message.followUp" => %w[alt+enter], "app.message.dequeue" => %w[alt+up],
    "app.history.search" => %w[ctrl+r], "app.help.show" => %w[?],
    "tui.input.tab" => %w[tab], "tui.select.up" => %w[up], "tui.select.down" => %w[down],
    "tui.select.pageUp" => %w[pageUp], "tui.select.pageDown" => %w[pageDown],
    "tui.select.confirm" => %w[enter], "tui.select.cancel" => %w[escape ctrl+c],
    "app.model.select" => %w[ctrl+l], "app.model.cycleForward" => %w[ctrl+p],
    "app.model.cycleBackward" => %w[shift+ctrl+p], "app.tools.expand" => %w[ctrl+o]
  }.freeze

  def test_keeps_pis_keys_and_adds_its_own
    keys = keybindings

    assert_equal DEFAULTS, DEFAULTS.keys.to_h { |action| [action, keys.keys(action)] }
    assert_empty keys.problems
    assert_equal ["app.children.list"], keys.actions("a", %i[alt]), "Alt+A opens stage 3 subagents"
  end

  def test_names_each_key_of_the_terminal_as_pi_does
    keys = keybindings
    { [:esc, []] => "app.interrupt", [:page_up, []] => "tui.altScreen.pageUp",
      [:page_down, %i[ctrl]] => "tui.editor.pageDown", [:enter, %i[shift]] => "tui.input.newLine",
      [:enter, %i[alt]] => "app.message.followUp", [:up, %i[alt]] => "app.message.dequeue",
      ["]", %i[ctrl]] => "tui.editor.jumpForward", ["]", %i[ctrl alt]] => "tui.editor.jumpBackward",
      ["?", []] => "app.help.show", ["?", %i[shift]] => "app.help.show",
      ["-", %i[ctrl]] => "tui.editor.undo" }.each do |(name, modifiers), action|
      assert_equal action, keys.actions(name, modifiers).first, "#{modifiers.inspect} #{name.inspect}"
    end
    assert_empty keys.actions("x", [])
    assert_empty keys.actions(:left, %i[hyper])
  end

  def test_reads_a_shifted_letter_and_the_names_of_special_keys
    # Esc is taken only where another key still stops a run.
    keys = keybindings("tui.editor.undo" => %w[shift+l ctrl+space shift+tab esc return f5 super+k],
                       "app.interrupt" => "f2")
    [["L", %i[shift]], [" ", %i[ctrl]], [:back_tab, %i[shift]], [:esc, []], [:enter, []], [:f5, []],
     ["k", %i[super]]].each do |name, modifiers|
      assert_includes keys.actions(name, modifiers), "tui.editor.undo", "#{modifiers.inspect} #{name.inspect}"
    end
    refute_includes keys.actions("l", []), "tui.editor.undo"
  end

  # Without the enhanced keyboard a terminal sends one byte for Ctrl and a
  # symbol, which reads as Ctrl and a digit. Pi matches the byte.
  def test_reads_the_digits_old_terminals_send_for_control_symbols
    keys = keybindings
    { ["4", %i[ctrl]] => nil, ["5", %i[ctrl]] => "tui.editor.jumpForward",
      ["5", %i[ctrl alt]] => "tui.editor.jumpBackward", ["7", %i[ctrl]] => "tui.editor.undo",
      ["h", %i[ctrl]] => "tui.editor.deleteCharBackward" }.each do |(name, modifiers), action|
      assert_equal [action].compact, keys.actions(name, modifiers).take(1), name
    end
    assert_equal "tui.editor.undo", keybindings("tui.editor.undo" => "ctrl+-").actions("7", %i[ctrl]).first
    assert_equal "tui.editor.yank", keybindings("tui.editor.yank" => "ctrl+5").actions("5", %i[ctrl]).first
    assert_equal "tui.editor.yank", keybindings("tui.editor.yank" => "ctrl+\\").actions("4", %i[ctrl]).first
  end

  def test_undo_is_alt_z_under_windows_as_in_pi
    env = { "WSL_DISTRO_NAME" => "Ubuntu" }
    # Said to be on Linux, as WSL is: macOS does not look for it.
    keys = TLRuby::TUI::Keybindings.new(env: env, platform: TLRuby::TUI::Keybindings.platform(env, host: "linux"))

    assert_equal %w[alt+z ctrl+7], keys.keys("tui.editor.undo")
  end

  # ledger: REQ-TUI-5 "빈 목록으로 끄기"
  def test_an_empty_list_turns_an_action_off
    keys = keybindings("tui.editor.undo" => [])
    assert_empty keys.keys("tui.editor.undo")
    assert_empty keys.actions("-", %i[ctrl])
    assert_empty keys.actions("7", %i[ctrl])
    assert_empty keys.problems
    refute_match(/\bundo\b/, keys.help.join("\n"))

    box = InputBox.new(keys: keys).type("abc")
    box.press("-", :ctrl).press("7", :ctrl)
    assert_equal "abc", box.text
  end

  # ledger: REQ-TUI-5 "모르는 동작 이름"
  def test_an_unknown_action_is_reported_and_one_pi_has_is_not
    keys = keybindings("tui.editor.fly" => "ctrl+x", "app.model.select" => "ctrl+l", "tui.input.tab" => "tab",
                       "$schema" => "https://example.test/schema.json", "tui.editor.undo" => "ctrl+x")

    assert_equal 1, keys.problems.size, keys.problems.inspect
    assert_includes keys.problems.first, "tui.editor.fly"
    assert_equal "tui.editor.undo", keys.actions("x", %i[ctrl]).first
  end

  def test_every_name_of_pis_is_known
    names = %w[
      tui.editor.historyPrevious tui.input.tab tui.input.copy tui.select.up tui.select.down tui.select.pageUp
      tui.select.pageDown tui.select.confirm tui.select.cancel tui.altScreen.pageUp tui.altScreen.pageDown
      tui.altScreen.halfPageUp tui.altScreen.halfPageDown tui.altScreen.lineUp tui.altScreen.lineDown
      tui.altScreen.previousPrompt tui.altScreen.nextPrompt tui.altScreen.search tui.altScreen.searchNext
      tui.altScreen.searchPrevious tui.altScreen.searchClose tui.altScreen.top tui.altScreen.bottom
      app.thinking.cycle app.thinking.save app.model.cycleForward app.model.cycleBackward app.model.select
      app.tools.expand app.thinking.toggle app.session.toggleNamedFilter app.message.copy
      app.clipboard.pasteImage app.session.new app.session.tree app.session.fork app.session.resume
      app.tree.foldOrUp app.tree.unfoldOrDown app.tree.editLabel app.tree.toggleLabelTimestamp
      app.session.togglePath app.session.toggleSort app.session.rename app.session.delete
      app.session.deleteNoninvasive app.models.save app.models.enableAll app.models.clearAll
      app.models.toggleProvider app.models.reorderUp app.models.reorderDown app.tree.filter.default
      app.tree.filter.noTools app.tree.filter.userOnly app.tree.filter.labeledOnly app.tree.filter.all
      app.tree.filter.cycleForward app.tree.filter.cycleBackward
    ]
    keys = keybindings(names.to_h { |name| [name, "ctrl+o"] })

    assert_empty keys.problems
  end

  # As in Pi, a file from before the actions had their dots still works.
  def test_reads_the_names_pi_used_before
    keys = keybindings("cursorLeft" => "alt+h", "undo" => "ctrl+x", "interrupt" => "ctrl+q",
                       "newLine" => "ctrl+n", "tui.input.newLine" => "ctrl+o", "externalEditor" => "ctrl+t")

    assert_empty keys.problems
    assert_equal [%w[alt+h], %w[ctrl+x], %w[ctrl+q], %w[ctrl+o], %w[ctrl+t]],
                 %w[tui.editor.cursorLeft tui.editor.undo app.interrupt tui.input.newLine app.editor.external]
      .map { |action| keys.keys(action) }
  end

  # ledger: REQ-TUI-5 "잘못된 키 이름"
  def test_a_bad_key_name_is_reported_and_the_action_keeps_its_keys
    bad = { "tui.editor.undo" => "ctrl+foo", "tui.input.newLine" => ["ctrl+n", "Shift+Enter"],
            "tui.editor.yank" => "ctrl+ctrl+y", "app.clear" => "", "app.exit" => "ctrl+\xFF".b.force_encoding("UTF-8"),
            "tui.editor.cursorLeft" => "pageup", "tui.editor.cursorUp" => "ctrl+p" }
    keys = keybindings(bad)

    assert_equal 6, keys.problems.size, keys.problems.inspect
    bad.keys.take(6).each do |action|
      assert_equal DEFAULTS.fetch(action), keys.keys(action), action
      assert(keys.problems.any? { |problem| problem.include?(action) }, "#{action} was not reported")
    end
    assert_equal %w[ctrl+p], keys.keys("tui.editor.cursorUp")
  end

  # ledger: REQ-TUI-5 "키 여러 개"
  def test_every_key_of_a_list_does_the_action_and_the_default_keys_stop
    keys = keybindings("tui.editor.cursorLeft" => %w[ctrl+n alt+h ctrl+n])
    assert_equal %w[ctrl+n alt+h], keys.keys("tui.editor.cursorLeft")

    box = InputBox.new(keys: keys).type("abc")
    box.press("n", :ctrl).press("h", :alt).type("x")
    assert_equal "axbc", box.text
    box.press(:left).type("y")
    assert_equal "axybc", box.text
  end

  # ledger: REQ-TUI-5 "깨진 JSON이면 기본값을 쓰고 알림"
  def test_broken_json_leaves_the_default_keys_and_says_so
    loaded(%({"tui.editor.undo": "ctrl+x",\n)) do |keys, path|
      assert_equal DEFAULTS.fetch("tui.editor.undo"), keys.keys("tui.editor.undo")
      assert_equal 1, keys.problems.size
      assert_includes keys.problems.first, "#{path}:"
      assert_includes keys.problems.first, "not valid JSON"
      assert_includes InputBox.new(width: 200, keys: keys).screen, "not valid JSON"
    end
  end

  # ledger: REQ-TUI-5 "배열이 아닌 값"
  def test_a_value_that_is_neither_a_key_nor_a_list_of_keys_is_ignored
    bad = { "tui.editor.undo" => 7, "tui.editor.yank" => { "key" => "ctrl+x" }, "app.clear" => [1],
            "app.exit" => nil, "tui.input.submit" => true, "tui.editor.cursorUp" => [["ctrl+p"]] }
    keys = keybindings(bad)

    assert_equal 6, keys.problems.size, keys.problems.inspect
    bad.each_key { |action| assert_equal DEFAULTS.fetch(action), keys.keys(action), action }
  end

  def test_a_file_that_holds_no_object_is_ignored_whole
    loaded(%(["ctrl+x"])) do |keys, path|
      assert_equal ["#{path}: must hold a JSON object; the default keys are used"], keys.problems
      assert_equal DEFAULTS.fetch("tui.editor.undo"), keys.keys("tui.editor.undo")
    end
  end

  # ledger: REQ-TUI-5 "무시한 항목을 알림"
  def test_shows_what_it_ignored_without_control_characters
    content = JSON.generate("fly\u0007\e[31m\nred\u009b" => "x", "tui.editor.undo" => "ctrl+\u001b]0;t\u0007q",
                            "tui.editor.yank" => 3)
    loaded(content) do |keys, _path|
      assert_equal 3, keys.problems.size
      keys.problems.each { |problem| refute_match(/[[:cntrl:]]/, problem) }
      shown = InputBox.new(width: 200, keys: keys).screen
      assert_includes shown, "flyred"
      assert_includes shown, "tui.editor.undo"
      assert_includes shown, "tui.editor.yank"
    end
  end

  def test_reads_the_file_with_a_byte_order_mark_as_pi_does
    loaded("\uFEFF" + JSON.generate("tui.editor.undo" => "ctrl+x")) do |keys, _path|
      assert_empty keys.problems
      assert_equal %w[ctrl+x], keys.keys("tui.editor.undo")
    end
  end

  def test_reads_only_tlrubys_own_folder
    Dir.mktmpdir("tlruby-keys") do |home|
      FileUtils.mkdir_p(File.join(home, ".pi", "agent"))
      File.write(File.join(home, ".pi", "agent", "keybindings.json"), JSON.generate("tui.editor.undo" => "ctrl+x"))

      keys = TLRuby::TUI::Keybindings.load(home, {})

      assert_equal DEFAULTS.fetch("tui.editor.undo"), keys.keys("tui.editor.undo")
      assert_empty keys.problems
    end
    assert_empty TLRuby::TUI::Keybindings.load("", {}).problems
  end

  def test_a_folder_in_place_of_the_file_is_reported
    Dir.mktmpdir("tlruby-keys") do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent", "keybindings.json"))

      keys = TLRuby::TUI::Keybindings.load(home, {})

      assert_includes keys.problems.fetch(0), "is not a regular file"
    end
  end

  def test_a_question_mark_in_an_empty_input_shows_the_keys_that_are_set
    keys = keybindings("tui.editor.undo" => "ctrl+x", "app.thinking.cycle" => "ctrl+y")
    box = InputBox.new(width: 100, height: 40, keys: keys)
    box.press("?")

    # The keys are in a window, whose rows wrap between its sides.
    shown = box.rows.map { |row| row.strip.delete_prefix("│").delete_suffix("│").strip }.join(" ")
    ["ctrl+x undo", "enter send", "shift+enter, ctrl+j new line", "alt+enter queue next cut after this run",
     "ctrl+r search history", "ctrl+v paste an image or text", "? show these keys", "ctrl+c clear",
     "ctrl+l choose a model"].each { |entry| assert_includes shown, entry }
    assert_equal "", box.text
    ["shift+tab", "alt+a"].each { |key| refute_match(/#{Regexp.escape(key)}(?![A-Za-z])/, shown) }
  end

  def test_the_view_lists_every_action_that_has_a_key_and_no_other
    help = keybindings("tui.editor.historyPrevious" => "ctrl+p").help.join("\n")

    keys = DEFAULTS.values.reject(&:empty?).map { |names| names.join(", ") }
    keys.each { |names| assert_includes help, "#{names} " }
    assert_includes help, "ctrl+p older input"
    refute_includes help, "newer input"
  end

  def test_a_question_mark_after_other_text_is_typed
    box = InputBox.new.type("really?")

    assert_equal "really?", box.text
    refute_includes box.screen, "search history"
  end

  def test_the_question_mark_is_typed_once_the_view_has_another_key
    box = InputBox.new(width: 100, height: 40, keys: keybindings("app.help.show" => "f1"))
    box.press("?")
    assert_equal "?", box.text

    box.press(:backspace).press(:f1)
    assert_includes box.screen, "search history"
  end

  def test_a_key_bound_to_an_action_tlruby_does_not_have_is_still_typed
    box = InputBox.new(keys: keybindings("app.thinking.cycle" => "x")).type("x")

    assert_equal "x", box.text
  end

  def test_a_changed_newline_key_replaces_the_default_one
    keys = keybindings("tui.input.newLine" => "ctrl+n")
    box = InputBox.new(keys: keys).type("a")
    box.press("n", :ctrl).type("b")
    box.press(:enter, :shift).type("c")

    assert_equal "a\nbc", box.text
  end

  def test_a_question_is_answered_by_the_keys_that_are_set
    box = InputBox.new(keys: keybindings("app.clear" => "ctrl+x", "tui.select.cancel" => "ctrl+y"))
    waiting = box.ask("run it?")
    box.press("c", :ctrl).press(:esc, :shift)
    refute waiting.join(0.05), "a key that is not set answered"

    box.press("x", :ctrl)
    assert_equal TLRuby::TUI::App::REFUSED, waiting.value
  end

  def test_a_jump_takes_the_next_character_even_when_the_key_does_something
    box = InputBox.new.type("a?b")
    box.press("a", :ctrl).press("]", :ctrl).press("?").type("X")
    assert_equal "aX?b", box.text

    box = InputBox.new.press("]", :ctrl).press("?")
    refute_includes box.screen, "search history"
  end

  def test_another_key_of_the_app_ends_the_wait_for_a_jump
    box = InputBox.new.type("abc")
    box.press("]", :ctrl).press("c", :ctrl).type("c")

    assert_equal "c", box.text
  end

  def test_a_backslash_sends_when_enter_and_shift_enter_are_swapped
    keys = keybindings("tui.input.submit" => "shift+enter", "tui.input.newLine" => "enter")
    box = InputBox.new(keys: keys).type("a")
    box.press(:enter).type("b")
    assert_equal "a\nb", box.text

    # With no agent to send to the text stays, without the backslash.
    box.type("\\").press(:enter)
    assert_equal "a\nb", box.text
  end

  private

  def keybindings(user = {}) = TLRuby::TUI::Keybindings.new(user)

  # The keys a keybindings.json holding +content+ gives.
  def loaded(content)
    Dir.mktmpdir("tlruby-keys") do |home|
      path = File.join(home, ".tlruby", "agent", "keybindings.json")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
      yield TLRuby::TUI::Keybindings.load(home, {}), path
    end
  end
end

# REQ-TUI-13: the keys of Windows and WSL.
class WindowsKeybindingsTest < Minitest::Test
  # Where Pi's Windows keys differ (core/keybindings.ts); undo keeps tlruby's Ctrl+7.
  SHARED = {
    "app.model.cycleBackward" => %w[alt+p], "app.message.followUp" => %w[ctrl+q],
    "app.message.dequeue" => %w[alt+q], "tui.altScreen.search" => %w[ctrl+f],
    "app.clipboard.pasteImage" => %w[alt+v ctrl+v]
  }.freeze
  WINDOWS = SHARED.merge("tui.editor.undo" => %w[ctrl+z ctrl+7], "app.suspend" => []).freeze
  WSL = SHARED.merge("tui.editor.undo" => %w[alt+z ctrl+7]).freeze

  Keys = TLRuby::TUI::Keybindings

  def table(keys) = Keys::DEFAULTS.keys.to_h { [_1, keys.keys(_1)] }

  def test_windows_has_pis_windows_keys_for_every_action
    assert_equal Keys::DEFAULTS.merge(WINDOWS), table(Keys.new(env: {}, platform: :windows))
  end

  def test_wsl_has_pis_windows_keys_for_every_action
    assert_equal Keys::DEFAULTS.merge(WSL), table(Keys.new(env: {}, platform: :wsl))
  end

  def test_linux_and_macos_keep_their_keys
    linux = Keys.platform({}, host: "linux", release: "Linux version 6.1.0-generic")
    mac = Keys.platform({ "WSLENV" => "x" }, host: "darwin24", release: "")

    [linux, mac].each { assert_equal Keys::DEFAULTS, table(Keys.new(env: {}, platform: _1)) }
    assert_equal Keys::DEFAULTS, table(Keys.new)
  end

  def test_the_platform_is_told_from_the_platform_and_the_environment
    assert_equal :windows, Keys.platform({}, host: "mingw32", release: "")
    assert_equal :windows, Keys.platform({}, host: "mswin64", release: "")
    %w[WSL_DISTRO_NAME WSL_INTEROP WSLENV].each do |name|
      assert_equal :wsl, Keys.platform({ name => "x" }, host: "linux", release: ""), name
    end
    assert_equal :wsl, Keys.platform({}, host: "linux", release: "Linux version 5.15-microsoft-standard-WSL2")
    assert_equal :unix, Keys.platform({ "WSLENV" => "" }, host: "linux-gnu", release: "")
  end

  def test_the_keys_a_user_set_win_over_the_windows_keys
    keys = Keys.new({ "tui.altScreen.search" => "ctrl+l", "tui.editor.undo" => [] }, env: {}, platform: :windows)

    assert_equal %w[ctrl+l], keys.keys("tui.altScreen.search")
    assert_empty keys.keys("tui.editor.undo")
    assert_equal %w[ctrl+q], keys.keys("app.message.followUp")
  end

  def test_the_windows_keys_are_the_ones_that_act
    keys = Keys.new(env: {}, platform: :windows)

    assert_includes keys.actions("f", [:ctrl]), "tui.altScreen.search"
    refute_includes keys.actions("z", [:ctrl]), "app.suspend"
    assert_includes keys.actions("z", [:ctrl]), "tui.editor.undo"
    assert_includes keys.actions("q", [:ctrl]), "app.message.followUp"
  end

  def test_the_keys_are_read_from_the_profiles_folder
    Dir.mktmpdir do |home|
      agent = File.join(home, ".tlruby", "agent")
      work = File.join(home, ".tlruby", "profiles", "work")
      { agent => "ctrl+l", work => "ctrl+k" }.each do |folder, key|
        FileUtils.mkdir_p(folder)
        File.write(File.join(folder, "keybindings.json"), JSON.generate("app.interrupt" => key))
      end

      assert_equal %w[ctrl+k], Keys.load(home, {}, folder: work).keys("app.interrupt")
      assert_equal %w[ctrl+l], Keys.load(home, {}).keys("app.interrupt")
      assert_equal %w[ctrl+k], Keys.load(home, { "TLRUBY_PROFILE" => "work" }).keys("app.interrupt")
      assert_equal %w[escape], Keys.load(home, {}, folder: nil).keys("app.interrupt")
    end
  end

  def test_the_start_hint_shows_the_keys_in_use
    assert_equal "enter send · shift+enter or ctrl+j new line · esc interrupt · ctrl+c twice quit", Keys.new.hint
    mine = Keys.new({ "tui.input.newLine" => "ctrl+j", "app.interrupt" => [], "app.clear" => "ctrl+q" })

    assert_equal "enter send · ctrl+j new line · ctrl+q twice quit", mine.hint
  end

  def test_the_list_of_keys_shows_the_windows_keys
    listed = Keys.new(env: {}, platform: :windows).help.join("\n")

    assert_match(/ctrl\+f/, listed)
    refute_match(/ctrl\+shift\+f/, listed)
  end
end

# Two actions on one key: the user's key beats a default, and what cannot be
# had is said at the start.
class KeyClashTest < Minitest::Test
  include TUISession
  include SessionFiles

  DEFAULTS = KeybindingsTest::DEFAULTS

  def keybindings(user = {}) = TLRuby::TUI::Keybindings.new(user)

  def test_a_users_key_beats_the_default_of_another_action
    keys = keybindings("tui.editor.undo" => "ctrl+x")

    assert_equal ["tui.editor.undo"], keys.actions("x", %i[ctrl])
    assert_empty keys.keys("app.message.copy")
    assert_includes keys.help.join("\n"), "ctrl+x undo"
    refute_match(/copy/i, keys.help.join("\n"))
    assert_nil keys.clash
  end

  # A key of the conversation is offered it before the box, so it must go.
  def test_the_box_is_given_the_key_the_conversation_had
    screen = ClockedApp.new(keys: keybindings("tui.editor.undo" => "ctrl+x"))
    screen.draw

    screen.app.handle({ type: :key, key: "a", modifiers: [], kind: :press })
    screen.app.handle({ type: :key, key: "x", modifiers: [:ctrl], kind: :press })
    screen.settle

    refute_includes screen.lines.join("\n"), "No agent messages"
    assert_empty screen.app.instance_variable_get(:@editor).text
  end

  def test_a_key_stays_where_the_users_action_is_never_read
    keys = keybindings("app.todo.toggle" => "ctrl+e")

    assert_equal ["app.todo.toggle"], keys.actions("e", %i[ctrl]) - ["app.session.expand"]
    assert_includes keys.actions("e", %i[ctrl], :list), "tui.editor.cursorLineEnd"
    assert_includes keys.actions("e", %i[ctrl], :list), "app.session.expand"
    assert_equal %w[ctrl+e], keys.keys("app.session.expand")
    assert_equal %w[end ctrl+e], keys.keys("tui.editor.cursorLineEnd")
    assert_nil keys.clash
  end

  def test_a_key_given_to_a_list_is_not_taken_from_the_box
    keys = keybindings("app.session.delete" => "ctrl+c")

    assert_equal "app.clear", ClockedApp.new(keys: keys).app.send(:bound, "c", [:ctrl])
    assert_includes keys.actions("c", %i[ctrl], :search), "app.clear"
    assert_equal ["app.session.delete"], keys.actions("c", %i[ctrl], :list)
    assert_equal %w[ctrl+c], keys.keys("app.clear")
    assert_nil keys.clash
  end

  def test_a_key_given_to_the_box_keeps_its_meaning_in_lists
    keys = keybindings("app.model.select" => "enter", "tui.editor.deleteToLineEnd" => "ctrl+r")

    assert_includes keys.actions(:enter, [], :list), "tui.select.confirm"
    refute_includes keys.actions(:enter, []), "tui.input.submit"
    assert_includes keys.actions("r", %i[ctrl], :list), "app.session.rename"
    assert_equal "tui.editor.deleteToLineEnd", ClockedApp.new(keys: keys).app.send(:bound, "r", [:ctrl])
  end

  def test_the_last_key_that_stops_a_run_is_not_taken
    keys = keybindings("app.model.select" => "escape")

    assert_equal "app.interrupt", keys.actions(:esc, []).first
    assert_equal %w[escape], keys.keys("app.interrupt")
    refute_includes keys.actions(:esc, []), "app.model.select"
    assert_equal "keybindings.json: escape stays app.interrupt, not app.model.select: the file leaves no other " \
                 "key to stop a run", keys.clash
  end

  def test_the_last_key_that_quits_is_not_taken
    keys = keybindings("app.model.select" => "ctrl+c", "app.todo.toggle" => "ctrl+d")
    left = keys.actions("c", %i[ctrl]) | keys.actions("d", %i[ctrl])

    assert(left.include?("app.clear") || left.include?("app.exit"), left.inspect)
    assert_match(/ stays app\.(clear|exit), not app\.[a-z.A-Z]+: the file leaves no other key to quit/, keys.clash)
  end

  # An empty list turns an action off (REQ-TUI-5): that is kept, and said.
  def test_keys_turned_off_that_leave_no_way_to_stop_or_quit_are_said
    keys = keybindings("app.interrupt" => [], "app.clear" => [], "app.exit" => [])

    assert_empty keys.keys("app.interrupt")
    assert_includes keys.clash, "no key stops a run"
    assert_includes keys.clash, "no key quits; /quit does"
    assert_nil keybindings("app.clear" => [], "app.interrupt" => "f2").clash
  end

  # ctrl+r renames in the list of sessions and searches the history in the box.
  def test_a_key_of_a_list_takes_it_from_other_lists_alone
    keys = keybindings("app.session.delete" => "ctrl+r")

    assert_empty keys.keys("app.session.rename")
    assert_equal %w[ctrl+r], keys.keys("app.history.search")
    assert_equal "app.history.search", ClockedApp.new(keys: keys).app.send(:bound, "r", [:ctrl])
    assert_includes keys.actions("r", %i[ctrl], :list), "app.session.delete"
  end

  # The running program routes the key by what is open.
  def test_a_list_and_the_box_each_do_what_the_file_says_with_one_key
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      agent = File.join(home, ".tlruby", "agent")
      FileUtils.mkdir_p([agent, project])
      File.write(File.join(agent, "keybindings.json"), JSON.generate("app.session.delete" => "ctrl+c"))
      folder = TLRuby::Session::Store.folder(home, File.realpath(project))
      FileUtils.mkdir_p(folder)
      write_session(File.join(folder, "s.jsonl"), header(File.realpath(project), id: "s1"),
                    said("a1", nil, "user", "an old talk"))
      with_screen(home: home, project: project, rows: 30, cols: 100) do |screen, _server|
        ready(screen)
        screen.type("a draft")
        screen.key(:ctrl_c)
        screen.wait_until("the box was not cleared") { !screen.input_lines.join.include?("a draft") }
        ask(screen, "/resume")
        screen.wait_for("an old talk")
        screen.key(:ctrl_c)
        screen.wait_for("Delete", "the list did not ask about deleting")
      end
    end
  end

  def test_quitting_an_empty_box_and_deleting_in_a_full_one_share_a_key
    keys = keybindings("tui.editor.deleteWordForward" => "ctrl+d")

    assert_equal %w[ctrl+d], keys.keys("app.exit")
    assert_equal %w[app.exit tui.editor.deleteWordForward], keys.actions("d", %i[ctrl]).first(2)
    assert_nil keys.clash
  end

  def test_keys_written_as_the_defaults_take_nothing_away
    keys = keybindings(DEFAULTS)

    assert_equal DEFAULTS, DEFAULTS.keys.to_h { |action| [action, keys.keys(action)] }
    assert_equal %w[ctrl+x], keys.keys("app.message.copy")
    assert_nil keys.clash
  end

  def test_two_keys_of_the_users_on_one_key_are_said_in_one_line
    keys = keybindings("tui.editor.undo" => "ctrl+q", "tui.editor.yank" => "ctrl+q", "app.interrupt" => "f2",
                       "app.tools.expand" => "f2")

    assert_equal "keybindings.json: f2 is app.interrupt, not app.tools.expand; " \
                 "ctrl+q is tui.editor.undo, not tui.editor.yank", keys.clash
    assert_equal ["tui.editor.undo"], keys.actions("q", %i[ctrl])
    assert_empty keys.keys("tui.editor.yank")
    assert_empty keys.keys("app.tools.expand")
    assert_empty keys.problems
  end

  # Without the enhanced keyboard a terminal cannot tell these apart.
  def test_keys_a_terminal_sends_alike_are_said
    { "ctrl+-" => ["ctrl+7", "tui.editor.undo"], "ctrl+i" => ["tab", "tui.input.tab"],
      "ctrl+m" => ["enter", "tui.input.submit"], "ctrl+[" => ["escape", "app.interrupt"],
      "ctrl+h" => ["backspace", "tui.editor.deleteCharBackward"],
      "ctrl+shift+c" => ["ctrl+c", "app.clear"] }.each do |key, (other, action)|
      clash = keybindings("app.model.select" => key).clash.to_s

      assert_match(/\Akeybindings\.json: some terminals send #{Regexp.escape(key)} as /, clash, key)
      assert_includes clash, "as #{other} (#{action}", key
    end
  end

  def test_an_action_tlruby_does_not_have_yet_takes_no_key
    keys = keybindings("app.thinking.cycle" => "ctrl+x")

    assert_equal %w[ctrl+x], keys.keys("app.message.copy")
    assert_nil keys.clash
  end

  def test_the_clash_is_one_short_line_however_many_there_are
    names = TLRuby::TUI::Keybindings::DEFAULTS.keys
    clash = keybindings(names.to_h { |name| [name, %w[ctrl+o f5]] }).clash

    assert_operator clash.length, :<, 400, clash
    refute_includes clash, "\n"
    assert_match(/ and \d+ more/, clash)
  end

  def test_the_start_says_the_clash_and_the_list_of_keys_shows_what_holds
    keys = keybindings("tui.editor.undo" => "ctrl+q", "tui.editor.yank" => "ctrl+q")
    screen = ClockedApp.new(cols: 100, keys: keys)
    screen.draw

    assert_includes screen.lines.join("\n"), "keybindings.json: ctrl+q is tui.editor.undo, not tui.editor.yank"
    listed = keys.help.join("\n")
    assert_includes listed, "ctrl+q undo"
    refute_includes listed, "ctrl+q Put back"
    assert_empty keys.keys("tui.editor.yank")
  end
end
