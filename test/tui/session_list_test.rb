# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/session/list"
require "tlruby/tui/effects"
require "tlruby/tui/keybindings"
require "tlruby/tui/motion"
require "tlruby/tui/session_details"
require "support/session_files"
require "tmpdir"

# REQ-TUI-17 and the session list as in Pi: what the keys of the list of saved
# sessions ask for, what stays chosen once a session is gone or renamed, and the
# details as a window reads them.
class SessionListTest < Minitest::Test
  include SessionFiles

  NOW = Time.utc(2026, 12, 26, 9, 0, 0)
  Browser = TLRuby::TUI::SessionBrowser

  def setup
    @home = File.realpath(Dir.mktmpdir("tlruby-list"))
    @work = File.join(@home, "work")
    Dir.mkdir(@work)
    @folder = TLRuby::Session::Store.folder(@home, @work)
    FileUtils.mkdir_p(@folder)
    @keys = TLRuby::TUI::Keybindings.new
    @effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
  end

  def teardown = FileUtils.rm_rf(@home)

  def session(name, ago:, title: "work on #{name}")
    records = [said("#{name}1", nil, "user", title), said("#{name}2", "#{name}1", "assistant", "done with #{name}")]
    path = write_session(File.join(@folder, "#{name}.jsonl"), header(@work, id: "id-#{name}"), *records)
    File.utime(NOW - ago, NOW - ago, path)
    path
  end

  # Three sessions, listed newest first: alpha, bravo, charlie.
  def three
    %w[alpha bravo charlie].each_with_index.map { |name, index| session(name, ago: 60 * (index + 1)) }
  end

  def browser(leaves: false)
    source = lambda do |everywhere, order|
      TLRuby::Session::List.browse(@folder, cwd: @work, chosen: true, everywhere: everywhere, order: order)
    end
    built = Browser.new(source, effects: @effects, keys: @keys, home: @home, clock: -> { NOW }, leaves: leaves)
    built.resize(100, 40)
    settle(built)
  end

  def settle(browser)
    browser.step while browser.busy?
    browser
  end

  def press(browser, name, *modifiers)
    typed = name if modifiers.empty? && name.length == 1
    outcome = browser.key(@keys.actions(name, modifiers), typed)
    settle(browser)
    outcome
  end

  def screen(browser, width = 100, height = 40)
    browser.resize(width, height)
    browser.rows.map { |row| row.map(&:first).join }.join("\n")
  end

  def chosen(browser) = browser.selected&.title

  def read(card)
    card.step while card.busy?
    card.text
  end

  def test_ctrl_d_asks_to_delete_the_chosen_session
    paths = three
    list = browser
    press(list, "down")

    asked = press(list, "d", :ctrl)

    assert_instance_of Browser::Delete, asked
    assert_equal paths[1], asked.path
    assert_equal "work on bravo", asked.title
    assert_equal "2 messages · last used 2m ago", asked.about
    assert File.exist?(paths[1]), "the key alone deleted the session"
  end

  def test_ctrl_backspace_deletes_only_while_nothing_is_searched
    paths = three
    list = browser

    assert_instance_of Browser::Delete, press(list, "backspace", :ctrl)

    press(list, "b")

    refute_instance_of Browser::Delete, press(list, "backspace", :ctrl)
    assert File.exist?(paths[1])
  end

  def test_ctrl_r_asks_for_a_name_with_the_one_there_is
    paths = three
    File.write(paths[0], "#{JSON.generate(entry("session_info", "n1", "alpha2", name: "first one"))}\n", mode: "a")
    File.utime(NOW - 10, NOW - 10, paths[0])
    list = browser

    named = press(list, "r", :ctrl)
    press(list, "down")
    unnamed = press(list, "r", :ctrl)

    assert_instance_of Browser::Rename, named
    assert_equal [paths[0], "first one"], [named.path, named.name]
    assert_equal [paths[1], ""], [unnamed.path, unnamed.name]
  end

  def test_delete_and_rename_on_an_empty_list_do_nothing
    list = browser

    assert_equal :handled, press(list, "d", :ctrl)
    assert_equal :handled, press(list, "r", :ctrl)
  end

  def test_once_a_session_is_gone_the_one_beside_it_is_chosen
    paths = three
    list = browser
    press(list, "down")

    File.delete(paths[1])
    list.removed(paths[1])

    assert_equal "work on charlie", chosen(list)
    refute_includes screen(list), "work on bravo"

    File.delete(paths[2])
    list.removed(paths[2])

    assert_equal "work on alpha", chosen(list), "the last one gone did not leave the one before it chosen"
  end

  def test_a_session_gone_from_a_search_keeps_the_search
    paths = three
    session("other", ago: 500, title: "something else")
    list = browser
    "\"work on\"".each_char { |character| press(list, character) }
    first = list.selected.value
    File.delete(first)
    list.removed(first)

    shown = screen(list)
    assert_includes shown, "> \"work on\""
    refute_includes shown, "something else"
    assert_includes paths - [first], list.selected.value
  end

  def test_once_renamed_a_session_stays_chosen_under_its_new_name
    paths = three
    list = browser
    press(list, "down")
    File.write(paths[1], "#{JSON.generate(entry("session_info", "n1", "bravo2", name: "new name"))}\n", mode: "a")

    list.renamed
    settle(list)
    list.say("Renamed")

    assert_equal "new name", chosen(list)
    assert_includes screen(list), "Renamed"
  end

  def test_the_keys_of_delete_and_rename_are_shown
    three
    keys = screen(browser).lines.last(2).join

    assert_includes keys, "Ctrl+R rename"
    assert_includes keys, "Ctrl+D delete"
  end

  def test_a_list_that_ctrl_d_leaves_shows_the_other_key_of_delete
    three
    keys = screen(browser(leaves: true)).lines.last(2).join

    assert_includes keys, "Ctrl+Backspace delete"
    refute_includes keys, "Ctrl+D delete"
  end

  def test_ctrl_e_gives_the_details_for_a_window_and_leaves_the_list_as_it_is
    three
    list = browser
    press(list, "down")
    before = screen(list)

    card = press(list, "e", :ctrl)

    assert_equal "Session", card.title
    text = read(card)
    assert_includes text, "id-bravo"
    assert_includes text, "work on bravo"
    assert_includes text, "Messages: 2"
    assert_equal before, screen(list), "the list changed under the window"
  end

  def test_details_whose_file_changed_or_is_gone_say_so
    paths = three
    card = press(browser, "e", :ctrl)
    read(card)

    File.write(paths[0], "#{JSON.generate(said("x3", "alpha2", "user", "one more"))}\n", mode: "a")
    changed = read(card.tap(&:text))

    assert_includes changed, "Changed on disk: read again"
    assert_includes changed, "Messages: 3"

    File.delete(paths[0])
    card.text

    assert_equal "This session file no longer exists", read(card)
  end
end
