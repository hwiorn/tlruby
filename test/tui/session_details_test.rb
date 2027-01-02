# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/session/list"
require "tlruby/session/store"
require "tlruby/tui/effects"
require "tlruby/tui/keybindings"
require "tlruby/tui/motion"
require "tlruby/tui/session_details"
require "support/clocked_app"
require "support/session_files"
require "weakref"
require "support/timing"
require "support/tui_session"
require "tlruby/key_mask"
require "json"
require "open3"
require "rbconfig"

# REQ-TUI-14: the details and the full transcript of a saved session, in the
# list /resume and -r open, driven by keys as the app hands them over.
class SessionDetailsTest < Minitest::Test
  include SessionFiles
  include Timing

  NOW = Time.utc(2026, 12, 25, 12, 0, 0)
  CONTROL = /[\u0000-\u001f\u007f-\u009f]/

  def setup
    @home = File.realpath(Dir.mktmpdir("tlruby-details"))
    @work = File.join(@home, "work")
    Dir.mkdir(@work)
    @folder = TLRuby::Session::Store.folder(@home, @work)
    FileUtils.mkdir_p(@folder)
    @keys = TLRuby::TUI::Keybindings.new
    @effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
  end

  def teardown = FileUtils.rm_rf(@home)

  # A session file of +records+ after its header, last used +ago+ seconds ago.
  def session(name, *records, ago: 60, folder: @folder, cwd: @work, **fields)
    FileUtils.mkdir_p(folder)
    path = write_session(File.join(folder, "#{name}.jsonl"), header(cwd, id: "id-#{name}", **fields), *records)
    File.utime(NOW - ago, NOW - ago, path)
    path
  end

  # A talk of a question and an answer, as two records in a row.
  def talk(question, answer, after: nil, tag: "a")
    [said("#{tag}1", after, "user", question), said("#{tag}2", "#{tag}1", "assistant", answer)]
  end

  def called(id, parent, calls, **fields)
    content = calls.map { |call, name, arguments| { type: "toolCall", id: call, name: name, arguments: arguments } }
    entry("message", id, parent, message: { role: "assistant", content: content, provider: "anthropic",
                                            model: "claude-opus-5-5", stopReason: "toolUse" }.merge(fields))
  end

  def result(id, parent, call, text, name: "bash", error: false)
    entry("message", id, parent, message: { role: "toolResult", toolCallId: call, toolName: name,
                                            content: [{ type: "text", text: text }], isError: error })
  end

  def browser(current: nil, keys: @keys)
    source = lambda do |everywhere, order|
      TLRuby::Session::List.browse(@folder, cwd: @work, chosen: false, everywhere: everywhere, order: order)
    end
    made = TLRuby::TUI::SessionBrowser.new(source, effects: @effects, keys: keys, current: current, home: @home,
                                                   clock: -> { NOW })
    made.resize(100, 40)
    settle(made)
  end

  # Does all the work that waits, one step at a time as the app would.
  def settle(browser)
    steps = 0
    while browser.busy? || browser.due(0.0) == 0.0
      browser.busy? ? browser.step : browser.tick(0.0)
      steps += 1
      flunk "the work never ends" if steps > 20_000
    end
    browser
  end

  def press(browser, name, *modifiers)
    typed = name if name.is_a?(String) && (modifiers - [:shift]).empty?
    outcome = browser.key(@keys.actions(name, modifiers), typed)
    settle(browser)
    outcome
  end

  def rows(browser, width = 100, height = 40)
    browser.resize(width, height)
    browser.rows.map { |row| row.map(&:first).join }
  end

  def screen(browser, width = 100, height = 40) = rows(browser, width, height).join("\n")

  # What the window that Ctrl+E asks for says once its file is read.
  def details(browser) = read(press(browser, "e", :ctrl))

  def read(card)
    steps = 0
    while card.busy?
      card.step
      flunk "the window never finished reading" if (steps += 1) > 20_000
    end
    card.text
  end
  def transcript(browser) = press(browser, "t", :ctrl)

  # Everything the transcript view holds, read from its top to its end.
  def whole(browser)
    press(browser, :home, :ctrl)
    seen = []
    200.times do
      page = rows(browser)[0...-2]
      seen.concat(page)
      press(browser, :page_down)
      break if rows(browser)[0...-2] == page
    end
    seen.join("\n")
  end

  # The selected item's title.
  def chosen(browser) = browser.selected&.title

  def test_an_expanded_session_shows_its_details
    usage = { input: 1000, output: 200, cacheRead: 0, cacheWrite: 0, cost: { total: 0.125 } }
    session("one", *talk("How do I sort?", "Use sort_by."), said("a3", "a2", "user", "Thanks."),
            said("a4", "a3", "assistant", "You are welcome.", usage: usage, model: "claude-haiku-5-5"),
            ago: 3600, gitBranch: "feature/stage1", timestamp: "2026-12-23T12:00:00.000Z")
    list = browser

    shown = details(list)

    ["Session:  id-one", "Created:  2d ago", "Updated:  1h ago", "Folder:   ~/work", "Branch:   feature/stage1",
     "Models:   anthropic/claude-opus-5-5, anthropic/claude-haiku-5-5", "Messages: 4", "Cost:     $0.125",
     "> Thanks.", "< You are welcome.", "> How do I sort?"].each do |wanted|
      assert_includes shown, wanted, "the session's details were not shown"
    end
  end

  def test_a_session_without_messages_says_so
    session("empty")
    list = browser

    assert_includes screen(list), "(no messages)"
    shown = details(list)
    assert_includes shown, "Messages: 0"
    assert_includes shown, "Nothing was said yet"
    transcript(list)
    assert_includes screen(list), "Nothing was said in this session"
  end

  def test_a_session_without_a_name_is_told_by_its_first_message
    session("plain", *talk("Rename me", "Later."))
    list = browser

    assert_equal "Rename me", chosen(list)
    refute_includes details(list), "Name:"

    session("named", entry("session_info", "n1", nil, name: "The sorting talk"), *talk("Hello", "Hi."), ago: 1)
    named = browser
    assert_includes details(named), "Name:     The sorting talk"
  end

  def test_an_old_session_without_a_branch_says_it_was_not_recorded
    old = File.join(@folder, "old.jsonl")
    message = ->(role, text) { { type: "message", timestamp: TIMESTAMP, message: { role: role, content: text } } }
    write_session(old, { type: "session", id: "id-old", timestamp: TIMESTAMP, cwd: @work },
                  message.call("user", "From long ago"), message.call("assistant", [{ type: "text", text: "Yes." }]))
    before = File.binread(old)
    list = browser

    shown = details(list)
    assert_includes shown, "Branch:   not recorded"
    assert_includes shown, "> From long ago"
    transcript(list)
    assert_includes whole(list), "From long ago"
    assert_includes whole(list), "Yes."
    assert_equal before, File.binread(old), "looking at a session must not rewrite it"
  end

  def test_a_new_session_records_the_branch_it_was_started_on
    FileUtils.mkdir_p(File.join(@work, ".git"))
    File.write(File.join(@work, ".git/HEAD"), "ref: refs/heads/feature/x\n")
    sub = File.join(@work, "deep/down")
    FileUtils.mkdir_p(sub)
    store = TLRuby::Session::Store.create(@folder, cwd: sub, warnings: StringIO.new)
    store.record(TLRuby::LLM::UserMessage.new(content: "hello"))

    assert_equal "feature/x", records(store.path).first["gitBranch"]
    assert_nil TLRuby::Session::Store.memory(cwd: sub).header["gitBranch"]
    store.close
    opened = TLRuby::Session::Store.open(store.path, cwd: sub, warnings: StringIO.new)
    assert_equal "feature/x", opened.header["gitBranch"]
  end

  def test_the_branch_is_read_from_a_worktree_and_not_made_up
    git = TLRuby::Session::GitBranch
    assert_nil git.of(@work), "no repository"

    real = File.join(@home, "repo/.git/worktrees/w")
    FileUtils.mkdir_p(real)
    File.write(File.join(real, "HEAD"), "ref: refs/heads/topic\n")
    File.write(File.join(@work, ".git"), "gitdir: ../repo/.git/worktrees/w\n")
    assert_equal "topic", git.of(@work)

    File.write(File.join(real, "HEAD"), "#{"0" * 40}\n")
    assert_nil git.of(@work), "a detached HEAD is no branch"
    File.write(File.join(@work, ".git"), "gitdir: /nowhere\n")
    assert_nil git.of(@work)
  end

  def test_the_list_shows_this_folder_or_all_folders
    other = File.join(@home, "other")
    session("here", *talk("In this folder", "Yes."))
    session("there", *talk("In the other folder", "Yes."), ago: 1, cwd: other,
                                                           folder: TLRuby::Session::Store.folder(@home, other))
    list = browser

    assert_includes screen(list), "In this folder"
    refute_includes screen(list), "In the other folder"
    assert_includes screen(list), "[This folder]"

    press(list, :right)
    assert_includes screen(list), "[All folders]"
    assert_includes screen(list), "In this folder"
    assert_includes screen(list), "In the other folder"
    assert_includes screen(list), "~/other"
    assert_equal "In this folder", chosen(list), "the chosen session stays chosen"

    press(list, :left)
    refute_includes screen(list), "In the other folder"
  end

  def test_the_list_sorts_by_last_use_or_by_creation
    session("2026-01-01T00-00-00-000Z_old", *talk("Made first", "a"), ago: 10)
    session("2026-02-01T00-00-00-000Z_new", *talk("Made last", "b"), ago: 5000,
                                                                     timestamp: "2026-02-01T00:00:00.000Z")
    session("unnamed", *talk("Made between", "c"), ago: 100, timestamp: "2026-01-15T00:00:00.000Z")
    list = browser

    assert_equal ["Made first", "Made between", "Made last"], list.picker.items.map(&:title)
    assert_includes screen(list), "[Last used]"

    press(list, :tab)
    press(list, :right)
    assert_includes screen(list), "[Created]"
    assert_equal ["Made last", "Made between", "Made first"], list.picker.items.map(&:title)
    assert_equal "Made first", chosen(list), "the chosen session stays chosen"

    press(list, :left)
    assert_equal ["Made first", "Made between", "Made last"], list.picker.items.map(&:title)
  end

  def test_a_session_with_branches_names_the_others
    session("forked", *talk("Start here", "Sure."),
            said("b1", "a2", "user", "Try the first way"), said("b2", "b1", "assistant", "First way done."),
            entry("label", "l1", "b2", targetId: "b1", label: "first try"),
            said("c1", "a2", "user", "Try the second way"), said("c2", "c1", "assistant", "Second way done."),
            said("d1", "a2", "user", "Try the third way"), said("d2", "d1", "assistant", "Third way done."))
    list = browser

    shown = details(list)
    assert_includes shown, "Branches: 3"
    assert_includes shown, "> Try the third way"
    refute_includes shown, "Second way done."

    transcript(list)
    seen = whole(list)
    assert_includes seen, "Other branches, not shown here:"
    assert_includes seen, "first try"
    assert_includes seen, "Try the second way"
    assert_includes seen, "Third way done."
    refute_includes seen, "First way done."
    refute_includes seen, "Second way done."
    assert_includes rows(list)[-2], "2 other branches"
  end

  def test_a_summarized_session_shows_the_summary_and_what_came_before
    session("long", *talk("An old question", "An old answer."),
            entry("compaction", "s1", "a2", summary: "They talked about sorting.", tokensBefore: 90_000,
                                            firstKeptEntryId: "a2"),
            said("a3", "s1", "user", "Go on"))
    list = browser

    shown = details(list)
    assert_includes shown, "Summarized: once"
    assert_includes shown, "Messages: 3"
    transcript(list)
    seen = whole(list)
    ["An old question", "An old answer.", "Context distilled", "They talked about sorting.", "Go on"].each do |wanted|
      assert_includes seen, wanted
    end
  end

  def test_narrow_and_low_screens_keep_every_row_inside
    session("2026-01-01T00-00-00-000Z_wide", *talk("한글이 섞인 아주 긴 질문입니다 " * 8, "answer " * 60),
            gitBranch: "feature/a-very-long-branch-name-that-does-not-fit")
    12.times { |number| session("s#{number}", *talk("question #{number}", "answer"), ago: 100 + number) }
    list = browser
    cells = ->(row) { TLRuby::TUI::Cells.sum(row.grapheme_clusters) }

    [[20, 30], [30, 12], [44, 8], [100, 6], [100, 3], [12, 2], [1, 1]].each do |width, height|
      shown = rows(list, width, height)
      assert_operator shown.size, :<=, height, "#{width}x#{height}"
      shown.each { |row| assert_operator cells.call(row), :<=, width, "#{width}x#{height}: #{row.inspect}" }
      assert(shown.any? { |row| row.start_with?("→") }, "#{width}x#{height} hides the chosen row") if height > 2
    end
    transcript(list)
    [[20, 12], [30, 4], [100, 3], [12, 2], [1, 1]].each do |width, height|
      shown = rows(list, width, height)
      assert_operator shown.size, :<=, height, "view #{width}x#{height}"
      shown.each { |row| assert_operator cells.call(row), :<=, width, "view #{width}x#{height}: #{row.inspect}" }
    end
  end

  def test_the_transcript_has_the_mark_that_leads_to_the_bottom
    session("long", *talk("question", "line\n" * 90), ago: 100)
    list = browser

    transcript(list)
    press(list, :home, :ctrl)

    assert_includes screen(list), " ↓ Latest · Ctrl+End "
    press(list, :end, :ctrl)
    refute_includes screen(list), "↓ Bottom"
  end

  def test_closing_the_transcript_returns_to_the_same_place
    20.times { |number| session("s#{number}", *talk("question #{number}", "line\n" * 90), ago: 100 + number) }
    list = browser
    5.times { press(list, :down) }
    details(list)
    before = screen(list)

    transcript(list)
    assert_predicate list, :full?
    press(list, :page_up)
    press(list, :home, :ctrl)
    assert_equal :handled, press(list, :esc)

    refute_predicate list, :full?
    assert_equal before, screen(list)
    assert_equal "question 5", chosen(list)

    # The app keeps Esc and Ctrl+C for itself, and asks to close what is open.
    transcript(list)
    assert list.back, "the list must stay when its transcript is what closes"
    assert_equal before, screen(list)
    refute list.back, "with nothing over it, the list itself is what closes"
    assert_equal :cancelled, press(list, :esc)
  end

  def test_a_window_reads_the_session_it_was_opened_for_and_the_list_goes_on
    big = Array.new(4000) { |at| said("m#{at}", (at.zero? ? nil : "m#{at - 1}"), "user", "words " * 40) }
    session("big", *big, ago: 1)
    session("small", *talk("The small one", "Yes."))
    list = browser

    card = list.key(@keys.actions("e", %i[ctrl]), nil)
    card.step
    assert_predicate card, :busy?
    refute_predicate list, :busy?, "the list reads what its window shows"
    press(list, :down)

    assert_includes read(card), "Session:  id-big"
    assert_includes details(list), "Session:  id-small"
  end

  def test_a_session_another_program_writes_to_is_shown_as_it_was_and_says_so
    path = session("live", *talk("Before", "Old answer."))
    list = browser
    transcript(list)
    refute_includes screen(list), "Changed on disk"

    File.write(path, "#{JSON.generate(said("a3", "a2", "user", "Written meanwhile"))}\n{\"type\":\"mess", mode: "a")
    press(list, :page_up)
    assert_includes screen(list), "Changed on disk"
    refute_includes whole(list), "Written meanwhile"

    press(list, :esc)
    transcript(list)
    assert_includes whole(list), "Written meanwhile"
    press(list, :esc)
    card = press(list, "e", :ctrl)
    shown = read(card)
    assert_includes shown, "> Written meanwhile"
    refute_includes shown, "Damaged", "a line still being written is not damage"

    rest = "age\",\"id\":\"a4\",\"parentId\":\"a3\",\"message\":{\"role\":\"user\",\"content\":\"Now whole\"}}\n"
    File.write(path, rest, mode: "a")
    card.text
    assert_includes read(card), "> Now whole"
  end

  def test_no_window_of_the_list_shows_a_known_key
    key = "window-key-0123456789"
    TLRuby::KeyMask::SHARED.add(key)
    session("keyed", *talk("Use #{key} for it", "I will not repeat #{key}."),
            entry("session_info", "n1", "a2", name: "work with #{key}"),
            entry("message", "c1", "n1", message: { role: "bashExecution", command: "echo #{key}",
                                                    output: "#{key}\n", exitCode: 0 }),
            branch: "topic/#{key}")
    list = browser

    seen = [screen(list), details(list)]
    press(list, :esc)
    press(list, "d", :ctrl)
    seen << screen(list)
    press(list, :esc)
    press(list, "r", :ctrl)
    seen << screen(list)
    press(list, :esc)
    transcript(list)
    seen << whole(list)

    seen.each { |shown| refute_includes shown, "window-key" }
    assert_includes seen.join, "[redacted]"
  end

  def test_the_list_and_transcript_never_touch_the_running_conversation
    path = session("running", *talk("The task at hand", "Working on it."))
    session("other", *talk("Another talk", "Done."), ago: 600)
    main = TLRuby::TUI::Conversation.new(@effects)
    main.transcript.said(:user, "The task at hand\n")
    main.transcript.said(:assistant, "Working on it.\n")
    before = main.transcript.entries
    list = browser(current: path)
    assert_includes screen(list), "(current)"
    press(list, :down)

    transcript(list)
    main.transcript.said(:assistant, "New words of the running turn.\n")
    seen = whole(list)
    press(list, "f", :ctrl, :shift)
    press(list, "talk")
    press(list, :esc)
    press(list, :esc)

    assert_includes seen, "Another talk"
    refute_includes seen, "The task at hand"
    refute_includes seen, "New words of the running turn."
    assert_equal before, main.transcript.entries.first(before.size)
    refute_predicate main, :searching?
    refute_includes main.transcript.entries.map(&:last).join, "Another talk"
  end

  def test_damaged_session_files_are_skipped_or_counted
    File.write(File.join(@folder, "junk.jsonl"), "\x00\x01 not a session\n")
    path = session("hurt", said("a1", nil, "user", "Still here"))
    answer = JSON.generate(said("a2", "a1", "assistant", "Yes."))
    File.write(path, "{\"type\":\"message\",\"id\":\"zz\", broken\n#{answer}\n" \
                     "[1,2]\n#{JSON.generate(said("a3", "a2", "user", "Odd"))}\n" \
                     "#{JSON.generate(entry("message", "a4", "a3", message: { role: "assistant", content: 7,
                                                                              usage: { input: { a: 1 } } }))}\n",
               mode: "a")
    list = browser
    assert_includes screen(list), "1 broken session file skipped"

    shown = details(list)
    assert_includes shown, "Damaged:  2 lines skipped"
    assert_includes shown, "> Still here"
    transcript(list)
    assert_includes whole(list), "Still here"
    assert_includes whole(list), "Yes."
    press(list, :esc)

    File.write(path, "no header any more\n")
    assert_includes details(list), "This file is not a session"
    transcript(list)
    assert_includes screen(list), "This file is not a session"
  end

  def test_a_session_deleted_while_shown_says_so
    first = session("first", *talk("Gone soon", "Yes."), ago: 1)
    second = session("second", *talk("Gone while shown", "a\n" * 80))
    list = browser

    File.delete(first)
    assert_includes details(list), "This session file no longer exists"

    press(list, :down)
    transcript(list)
    File.delete(second)
    press(list, :page_up)
    assert_includes screen(list), "This session file no longer exists"
    press(list, :esc)

    assert_equal :handled, press(list, :enter), "a deleted session must not be opened"
    assert_includes screen(list), "That session file no longer exists"
    assert_equal ["Gone soon"], list.picker.items.map(&:title)
    refute_path_exists second
    assert_equal :handled, press(list, :enter)
    assert_empty list.picker.items
  end

  def test_a_session_folder_that_cannot_be_read_is_said
    file = File.join(@home, "not-a-folder")
    File.write(file, "x")
    broken = ->(_, order) { TLRuby::Session::List.new(file, order: order) }
    list = TLRuby::TUI::SessionBrowser.new(broken, effects: @effects, keys: @keys)
    assert_includes screen(list), "Cannot read the session folder"

    none = TLRuby::TUI::SessionBrowser.new(->(_, _) {}, effects: @effects, keys: @keys)
    refute_predicate none, :busy?
    assert_includes screen(none), "No sessions found"
    assert_equal :handled, press(none, :enter)
    assert_equal :handled, press(none, "e", :ctrl)
    assert_equal :handled, press(none, "t", :ctrl)
    assert_equal :cancelled, press(none, :esc)
  end

  def test_a_session_replaced_while_it_is_read_is_read_again
    records = Array.new(1500) { |at| said("m#{at}", (at.zero? ? nil : "m#{at - 1}"), "user", "words " * 40) }
    path = session("swapped", *records)
    details = TLRuby::Session::Details.new(path)
    details.step
    write_session("#{path}.new", header(@work, id: "id-after"), *talk("After the swap", "Yes."))
    File.rename("#{path}.new", path)
    details.step until details.done?

    assert_equal "id-after", details.report.id
    assert_equal 2, details.report.messages

    swaps = TLRuby::Session::Details.new(path)
    session("swapped", *records)
    8.times do
      swaps.step
      write_session("#{path}.new", header(@work), *records)
      File.rename("#{path}.new", path)
    end
    assert_equal "This session file keeps changing", swaps.error

    list = browser
    transcript(list)
    write_session("#{path}.new", header(@work), *talk("Replaced", "Yes."))
    File.rename("#{path}.new", path)
    press(list, :page_up)
    assert_includes screen(list), "Changed on disk"
  end

  def test_a_line_too_long_to_hold_is_left_out_and_counted
    path = session("fat", said("a1", nil, "user", "Before the long line"))
    File.open(path, "a") do |file|
      file.write("x" * (TLRuby::Session::Details::LINE_LIMIT + 10), "\n")
      file.puts(JSON.generate(said("a2", "a1", "assistant", "After the long line")))
    end
    details = TLRuby::Session::Details.new(path)
    details.step until details.done?

    assert_equal 1, details.report.damaged
    assert_equal [%w[user Before\ the\ long\ line], %w[assistant After\ the\ long\ line]], details.report.last
  end

  def test_a_long_or_many_lined_call_is_shown_whole
    command = "set -e\necho the second line of the command"
    path = "very/#{"long/" * 30}name_at_the_end.rb"
    session("calls", called("a1", nil, [["t1", "bash", { command: command }], ["t2", "read", { path: path }]]),
            result("a2", "a1", "t1", "ok"), result("a3", "a2", "t2", "ok"))
    list = browser
    transcript(list)

    seen = whole(list).delete(" \n")
    assert_includes seen, "echothesecondlineofthecommand"
    assert_includes seen, "name_at_the_end.rb"
  end

  def test_nothing_shown_carries_control_characters
    bad = "a\e[31mred\e]0;title\a\r\u009b2J\tz\u0000\nnext"
    session("bad", entry("session_info", "n1", nil, name: bad),
            said("a1", "n1", "user", bad), said("a2", "a1", "assistant", bad, model: bad, provider: bad),
            entry("message", "a3", "a2", message: { role: "assistant", provider: "p", model: "m",
                                                    content: [{ type: "thinking", thinking: bad },
                                                              { type: "toolCall", id: "t1", name: bad,
                                                                arguments: { bad => bad } }] }),
            result("a4", "a3", "t1", bad, name: bad),
            entry("message", "a5", "a4", message: { role: "bashExecution", command: bad, output: bad, exitCode: 1 }),
            entry("compaction", "a6", "a5", summary: bad),
            entry("custom_message", "a7", "a6", customType: "note", content: bad, display: true),
            entry("label", "l1", "a7", targetId: "a1", label: bad),
            said("b1", "a2", "user", bad),
            said("a8", "a7", "assistant", bad, stopReason: "error", errorMessage: bad),
            gitBranch: bad, id: bad, cwd: bad)
    list = browser
    press(list, :right)

    seen = [screen(list)]
    seen << details(list)
    transcript(list)
    seen << whole(list) << screen(list)

    assert_includes seen.join, "red"
    seen.each { |text| text.split("\n").each { |row| refute_match CONTROL, row } }
  end

  # A skill's or a template's text is the message: the details show what was
  # sent, as the conversation does.
  def test_a_skills_message_shows_what_was_sent
    sent = "<skill name=\"deploy\" location=\"/w/SKILL.md\">\nReferences are relative to /w.\n\n" \
           "Steps of deploy.\n</skill>\n\nnow"
    session("s", *talk(sent, "Deployed."))
    list = browser
    press(list, :right)

    assert_includes details(list), '> <skill name="deploy"'
    transcript(list)
    assert_includes whole(list), "Steps of deploy."
  end

  def test_a_folder_that_is_gone_is_said_to_be_gone
    gone = File.join(@home, "removed")
    session("lost", *talk("Where did it go", "Gone."), cwd: gone,
                                                       folder: TLRuby::Session::Store.folder(@home, gone))
    list = browser
    press(list, :right)

    assert_includes details(list), "Folder:   ~/removed (no longer there)"
    transcript(list)
    assert_includes whole(list), "Where did it go"
    press(list, :esc)
    assert_equal :chosen, press(list, :enter)
  end

  def test_the_details_of_a_10mb_session_show_within_500ms_without_holding_up_the_screen
    path = File.join(@folder, "huge.jsonl")
    File.open(path, "w") do |file|
      file.puts(JSON.generate(header(@work)))
      parent = nil
      at = 0
      while file.size < 10 * 1024 * 1024
        records = [called("c#{at}", parent, [["t#{at}", "bash", { command: "ls -l" }]]),
                   result("r#{at}", "c#{at}", "t#{at}", "a line of output, 한글\n" * 60),
                   said("m#{at}", "r#{at}", "assistant", "An answer. " * 20)]
        records.each { |record| file.puts(JSON.generate(record)) }
        parent = "m#{at}"
        at += 1
      end
    end

    script = File.expand_path("../support/details_times.rb", __dir__)
    lowest = Array.new(ROUNDS) do |round|
      root = File.expand_path("../..", __dir__)
      out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", script, @folder, chdir: root)
      assert_predicate status, :success?, err
      times = JSON.parse(out)
      [timing("details of 10 MB, CPU in all, round #{round + 1} of #{ROUNDS}", times.fetch("total")).p95,
       timing("details of 10 MB, CPU of the longest step, round #{round + 1} of #{ROUNDS}", times.fetch("step")).p95]
    end

    assert_operator lowest.map(&:first).min, :<, 500
    assert_operator lowest.map(&:last).min, :<, 50
  end

  def read_bytes
    before = File.read("/proc/self/io")[/^rchar: (\d+)/, 1].to_i
    yield
    File.read("/proc/self/io")[/^rchar: (\d+)/, 1].to_i - before
  end

  def test_blank_session_batches_extend_matches_without_rebuilding_earlier_rows
    picker = TLRuby::TUI::Picker.new
    items = Array.new(1000) do |i|
      title = i == 999 ? "the longest session name" : "entry #{i}"
      TLRuby::TUI::Picker::Item.new(value: i, title: title, description: "details")
    end
    picker.add(items.first(50))
    picker.select(2)
    pair = picker.instance_variable_get(:@matches).first
    column = lambda do
      picker.rows.map { |row| row.map(&:first).join }.find { |line| line.include?("details") }.index("details")
    end
    initial = column.call
    items.drop(50).each_slice(50) do |batch|
      picker.add(batch)
      assert_same pair, picker.instance_variable_get(:@matches).first
      assert_same items[2], picker.selected
    end
    # The column is that of the rows in sight, so a long name further down moves nothing.
    assert_equal initial, column.call
    assert_equal items, picker.items

    picker.type("z")
    assert_empty picker.items
    extra = TLRuby::TUI::Picker::Item.new(value: 1000, title: "z")
    picker.add([extra])
    assert_equal [extra], picker.items
    picker.perform("tui.editor.deleteCharBackward")
    assert_equal items + [extra], picker.items
    picker.replace(items.reverse)
    assert_equal items.reverse, picker.items
    assert_same items.first, picker.selected

    queries = []
    matcher = Object.new
    matcher.define_singleton_method(:filter) do |rows, query|
      queries << [rows.size, query.dup]
      []
    end
    list = TLRuby::TUI::Picker.new(finder: matcher)
    list.type(" ")
    list.add(items)
    assert_equal [1000, " "], queries.last
    assert_equal items, list.items
  end

  def test_resume_releases_the_closed_browser_and_its_sessions
    1000.times { |i| session("saved-#{i}", *talk("question #{i}", "answer")) }
    clocked = ClockedApp.new(cols: 100, rows: 40)
    app = clocked.app
    app.handle({ type: :paste, text: "unsent draft" })
    clocked.finish_answer("active conversation")
    folder = @folder
    live = Object.new
    live.define_singleton_method(:todo_panel?) { false }
    live.define_singleton_method(:policy) { nil }
    live.define_singleton_method(:tasks) { nil }
    live.define_singleton_method(:children) { nil }
    live.define_singleton_method(:saved) { |order:, everywhere:| TLRuby::Session::List.new(folder, order: order) }
    app.instance_variable_set(:@live, live)
    [true, false, false].each_with_index do |early, i|
      session("fresh-#{i}", *talk("fresh #{i}", "answer"), ago: i)
      refs = close_browser(clocked, early, 1001 + i)
      2.times { GC.start(full_mark: true, immediate_sweep: true) }
      refs.each { |ref| refute ref.weakref_alive? }
      assert_includes clocked.lines.join, "unsent draft"
      assert_includes clocked.lines.join, "active conversation"
    end
  end

  def close_browser(clocked, early, total)
    app = clocked.app
    Sync do |task|
      app.instance_variable_set(:@task, task)
      app.send(:open_sessions)
      list = app.instance_variable_get(:@window).picker
      clocked.draw
      assert_equal 50, list.picker.items.size
      assert_same list, app.instance_variable_get(:@browsing)
      task.with_timeout(10) do
        task.yield while !early && list.busy?
        assert_equal total, list.picker.items.size unless early
        app.handle({ type: :key, key: :esc, modifiers: [], kind: :press })
        assert_nil app.instance_variable_get(:@window)
        task.yield while app.instance_variable_get(:@browsing)
      end
      clocked.draw
      [WeakRef.new(list), WeakRef.new(list.instance_variable_get(:@known).each_value.first)]
    ensure
      app.instance_variable_set(:@task, nil)
    end
  end

  def test_a_list_of_1000_sessions_reads_only_what_it_shows
    skip "counts what was read in /proc" unless File.readable?("/proc/self/io")

    filler = "x" * 4000
    1000.times do |number|
      session(format("2026-01-01T00-00-%02d-%03dZ_%d", number / 100, number, number), *talk("q #{number}", filler),
              ago: 100 + number)
    end
    size = Dir[File.join(@folder, "*.jsonl")].sum { |path| File.size(path) }
    source = ->(_, order) { TLRuby::Session::List.new(@folder, order: order) }
    list = nil

    first = read_bytes do
      list = TLRuby::TUI::SessionBrowser.new(source, effects: @effects, keys: @keys, clock: -> { NOW })
      list.resize(100, 40)
      list.step
    end
    assert_equal 50, list.picker.items.size
    assert_operator first, :<, size / 10, "the first screen read more than it shows"
    settle(list)
    assert_equal 1000, list.picker.items.size

    one = read_bytes { details(list) }
    assert_operator one, :<, size / 100, "the details of one session read others"

    again = read_bytes do
      press(list, :tab)
      press(list, :right)
    end
    assert_equal 1000, list.picker.items.size
    assert_operator again, :<, size / 100, "sorting anew read the files again"
  end

  def test_the_keys_that_work_are_shown_below
    session("one", *talk("Hello", "Hi."))
    list = browser

    below = rows(list).last(2).join(" ")
    ["↑↓ move", "Enter open", "Ctrl+E details", "Ctrl+T transcript", "Tab ←→ folder, sort", "Esc close"].each do |key|
      assert_includes below, key
    end
    narrow = rows(list, 36, 20).last(2).join(" ")
    ["Enter open", "Esc close", "Ctrl+E details", "Ctrl+T transcript"].each { |key| assert_includes narrow, key }

    transcript(list)
    hint = rows(list).last
    ["PgUp/PgDn scroll", "Ctrl+Shift+F search", "Esc back to the list"].each { |key| assert_includes hint, key }

    rebound = TLRuby::TUI::Keybindings.new({ "app.session.expand" => "ctrl+o", "app.session.transcript" => [] })
    other = browser(keys: rebound)
    assert_includes screen(other), "Ctrl+O details"
    refute_includes screen(other), "transcript"
  end

  def test_reading_is_said_while_it_goes_on
    big = Array.new(4000) { |at| said("m#{at}", (at.zero? ? nil : "m#{at - 1}"), "user", "words " * 40) }
    session("big", *big)
    source = ->(_, order) { TLRuby::Session::List.new(@folder, order: order) }
    list = TLRuby::TUI::SessionBrowser.new(source, effects: @effects, keys: @keys, clock: -> { NOW })
    list.resize(100, 40)
    assert_includes screen(list), "loading…"
    settle(list)

    card = list.key(@keys.actions("e", %i[ctrl]), nil)
    card.step
    assert_match(/Reading… \d+%/, card.text)
    refute_includes read(card), "Reading"

    list.key(@keys.actions("t", %i[ctrl]), nil)
    list.step
    assert_match(/Reading… \d+%/, rows(list)[-2])
    settle(list)
    refute_includes screen(list), "Reading"
  end

  # A shell line as tlruby and Pi keep it.
  def shell(id, parent, command, output, **fields)
    entry("message", id, parent,
          message: { role: "bashExecution", command: command, output: output, exitCode: 0, cancelled: false,
                     truncated: false }.merge(fields))
  end

  def test_the_transcript_shows_shell_lines_and_pasted_images_as_the_conversation_does
    picture = entry("message", "a1", nil,
                    message: { role: "user", content: [{ type: "text", text: "look at [image #1]" },
                                                       { type: "image", data: "aGk=", mimeType: "image/png" }] })
    session("shell", picture, said("a2", "a1", "assistant", "Seen."),
            shell("a3", "a2", "false", "", exitCode: 2),
            shell("a4", "a3", "cat big", "tail of it", truncated: true, fullOutputPath: "/tmp/full.log"),
            shell("a5", "a4", "env", "private words", excludeFromContext: true))
    list = browser
    transcript(list)

    seen = whole(list)
    ["look at [image #1]", "$ false", "(exit 2)", "(no output)", "$ cat big", "tail of it",
     "Output cut. Full output: /tmp/full.log", "$ env", "private words"].each do |wanted|
      assert_includes seen, wanted
    end
    refute_match(/^\s*\[image\]/, seen)
  end

  def test_shell_lines_are_not_counted_as_messages
    session("counted", *talk("How?", "So."), shell("a3", "a2", "ls", "file"),
            shell("a4", "a3", "pwd", "/here", excludeFromContext: true))
    list = browser
    assert_includes details(list), "Messages: 2"
  end

  def test_the_transcript_shows_tool_calls_and_their_whole_results
    output = (1..60).map { |number| "output line #{number}" }.join("\n")
    session("tools", said("a1", nil, "user", "Look around"),
            called("a2", "a1", [["t1", "bash", { command: "ls -R" }], ["t2", "read", { path: "lib/x.rb" }],
                                ["t3", "bash", { command: "sleep 9" }]]),
            result("a3", "a2", "t1", output), result("a4", "a3", "t2", "no such file", name: "read", error: true),
            entry("message", "a5", "a4", message: { role: "bashExecution", command: "git status", output: "clean",
                                                    exitCode: 0 }),
            said("a6", "a5", "assistant", "All looked at."))
    list = browser
    transcript(list)

    seen = whole(list)
    ["Look around", "$ ls -R", "output line 1", "output line 30", "output line 60", "read lib/x.rb", "no such file",
     "$ sleep 9", "No result was saved", "$ git status", "clean", "All looked at."].each do |wanted|
      assert_includes seen, wanted
    end
    refute_includes seen, "more lines"
    assert_operator seen.index("output line 60"), :<, seen.index("read lib/x.rb"), "a result belongs to its call"
  end

  def test_the_transcript_scrolls_and_searches_as_the_conversation_does
    words = (1..200).map { |number| "row #{number}" }.join("\n\n")
    session("long", *talk("needle at the top", words))
    list = browser
    transcript(list)

    assert_includes screen(list), "row 200"
    press(list, :page_up)
    refute_includes screen(list), "row 200"
    press(list, :end, :ctrl)
    assert_includes screen(list), "row 200"
    press(list, :up)
    refute_includes screen(list), "row 200"

    press(list, "f", :ctrl, :shift)
    press(list, "needle")
    assert_includes screen(list), "Find: needle"
    assert_includes screen(list), "needle at the top"
    press(list, :esc)
    assert_predicate list, :full?, "Esc closes the search first"
    refute_includes screen(list), "Find:"
    press(list, :esc)
    refute_predicate list, :full?

    transcript(list)
    press(list, "c", :ctrl)
    refute_predicate list, :full?
  end

  def test_typing_in_the_list_searches_it_and_paste_goes_where_typing_goes
    session("a", *talk("apples", "x"))
    session("b", *talk("bananas", "y"), ago: 600)
    list = browser

    press(list, "ban")
    assert_equal ["bananas"], list.picker.items.map(&:title)
    assert_equal [5, 1], list.cursor, "after what was typed, under the row that says what is listed"
    transcript(list)
    assert_nil list.cursor
    assert_equal "y", press(list, "x", :ctrl).value, "the last answer can be copied"
    press(list, "f", :ctrl, :shift)
    list.type("banan")
    assert_includes screen(list), "Find: banan"
    assert_nil list.key(@keys.actions("z", %i[ctrl]), nil), "suspending is the program's"
  end
end

# The rename window starts with the name as the list shows it, with its keys
# masked: what it saves is what the user sees and changed.
class RenameKnownKeyTest < Minitest::Test
  include TUISession
  include SessionFiles

  KEY = "sk-ant-rename-window-0123456789"
  NAME = "work with #{KEY}".freeze
  CTRL_R = "\x12"

  def with_named_session
    ScreenFolder.make do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      FileUtils.mkdir_p([home, project])
      folder = TLRuby::Session::Store.folder(home, File.realpath(project))
      FileUtils.mkdir_p(folder)
      path = write_session(File.join(folder, "s.jsonl"), header(File.realpath(project), id: "s1"),
                           said("a1", nil, "user", "hi"), entry("session_info", "n1", "a1", name: NAME))
      with_screen(env: { "ANTHROPIC_API_KEY" => KEY }, home: home, project: project, rows: 30,
                  cols: 100) do |screen, _server|
        ready(screen)
        ask(screen, "/resume")
        screen.wait_for("work with [redacted]")
        yield screen, path
      end
    end
  end

  def names(path) = File.readlines(path).filter_map { |line| JSON.parse(line)["name"] }

  def test_enter_on_the_unchanged_line_saves_nothing
    with_named_session do |screen, path|
      before = File.binread(path)
      screen.type(CTRL_R)
      screen.wait_for("Rename session")
      screen.key(:enter)
      screen.wait_gone("Rename session")
      # A rename is written before the next key is read.
      screen.type("zz")
      screen.wait_for("> zz")

      assert_equal before, File.binread(path)
      refute_includes screen.text, "rename-window"
    end
  end

  def test_a_changed_line_saves_what_it_shows
    with_named_session do |screen, path|
      screen.type(CTRL_R)
      screen.wait_for("Rename session")
      screen.type(" now")
      screen.key(:enter)
      screen.wait_until("the new name was not saved") { names(path).size == 2 }

      assert_equal [NAME, "work with [redacted] now"], names(path)
    end
  end
end
