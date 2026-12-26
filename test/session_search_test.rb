# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/note"
require "tlruby/session/list"
require "tlruby/session/store"
require "tlruby/skill_call"
require "tlruby/todo"
require "tlruby/tui/effects"
require "tlruby/tui/keybindings"
require "tlruby/tui/motion"
require "tlruby/tui/session_details"
require "support/session_files"
require "support/timing"
require "digest"
require "json"
require "open3"
require "rbconfig"

# REQ-SESSION-6: what is typed in the list /resume and -r open finds sessions by
# title, folder, id and by what was said in them.
class SessionSearchTest < Minitest::Test
  include SessionFiles
  include Timing

  NOW = Time.utc(2026, 12, 26, 12, 0, 0)
  CONTROL = /[\u0000-\u001f\u007f-\u009f]/

  def setup
    @home = File.realpath(Dir.mktmpdir("tlruby-search"))
    # A folder name with next to no letters, so that scattered ones match by
    # the titles alone. Nothing has to be there.
    @work = "/w"
    @folder = TLRuby::Session::Store.folder(@home, @work)
    FileUtils.mkdir_p(@folder)
    @keys = TLRuby::TUI::Keybindings.new
    @effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
  end

  def teardown = FileUtils.rm_rf(@home)

  # A session file of +records+ after its header, last used +ago+ seconds ago.
  def session(name, *records, ago: 60, cwd: @work, **fields)
    folder = TLRuby::Session::Store.folder(@home, cwd)
    FileUtils.mkdir_p(folder)
    head = header(cwd, **{ id: "id-#{name}" }.merge(fields))
    path = write_session(File.join(folder, "#{name}.jsonl"), head, *records)
    File.utime(NOW - ago, NOW - ago, path)
    path
  end

  # A talk of a question and an answer, as two records in a row.
  def talk(question, answer, tag: "a")
    [said("#{tag}1", nil, "user", question), said("#{tag}2", "#{tag}1", "assistant", answer)]
  end

  def browser(**options)
    source = lambda do |everywhere, order|
      TLRuby::Session::List.browse(@folder, cwd: @work, chosen: false, everywhere: everywhere, order: order)
    end
    made = TLRuby::TUI::SessionBrowser.new(source, effects: @effects, keys: @keys, home: @home,
                                                   clock: -> { NOW }, **options)
    made.resize(100, 40)
    settle(made)
  end

  # Does all the work that waits, one step at a time as the app would.
  def settle(browser)
    steps = 0
    while browser.busy?
      browser.step
      steps += 1
      flunk "the work never ends" if steps > 20_000
    end
    browser
  end

  def press(browser, name, *modifiers)
    typed = name if name.is_a?(String) && (modifiers - [:shift]).empty? && name.length == 1
    outcome = browser.key(@keys.actions(name, modifiers), typed)
    settle(browser)
    outcome
  end

  # Types +text+ at once, as a paste does, and lets the reading finish.
  def search(text, list = browser)
    list.type(text)
    settle(list)
  end

  def titles(browser) = browser.picker.items.map(&:title)

  def screen(browser, width = 100, height = 40)
    browser.resize(width, height)
    browser.rows.map { |row| row.map(&:first).join }
  end

  def shown(browser) = screen(browser).join("\n")

  # ledger: REQ-SESSION-6 "제목의 일부"
  def test_part_of_a_title_finds_the_session
    session("a", *talk("Refactor the billing job", "done"))
    session("b", *talk("Write the release notes", "done"))

    assert_equal ["Refactor the billing job"], titles(search("billing"))
    assert_equal ["Refactor the billing job"], titles(search("rfctr")), "scattered letters of a title find it"
    session("c", entry("session_info", "n1", nil, name: "Payment cleanup"), *talk("unrelated opening", "done"))

    assert_equal ["Payment cleanup"], titles(search("payment")), "a given name is the title"
  end

  # ledger: REQ-SESSION-6 "대화에만 있는 낱말"
  def test_a_word_only_in_the_conversation_finds_its_session
    session("a", *talk("hello there", "the zebra is striped"))
    session("b", *talk("other", "nothing"))
    session("c", *talk("third", "plain", tag: "c"), said("c3", "c2", "user", "look at the OKAPI"))

    list = search("zebra")

    assert_equal ["hello there"], titles(list), "the text of a session is not searched"
    assert_includes shown(list), "the zebra is striped", "where it matched is not shown"
    assert_equal ["third"], titles(search("okapi")), "what the user said is searched, whatever the case"
    assert_empty titles(search("zbr")), "scattered letters do not search what was said"
  end

  # ledger: REQ-SESSION-6 "폴더 이름"
  def test_a_folder_name_finds_the_sessions_of_that_folder
    other = "/billing-service"
    session("a", *talk("first", "one"))
    session("b", *talk("second", "two"), cwd: other)
    list = browser
    press(list, "right")

    assert_equal ["second"], titles(search("billing-service", list))
    list = browser
    press(list, "right")

    assert_equal ["second"], titles(search("blsrvc", list)), "scattered letters of a folder find it"
  end

  # The home folder is part of every path; its letters must not list everything.
  def test_scattered_letters_search_the_folder_as_the_screen_writes_it
    session("a", *talk("first", "one"), cwd: File.join(@home, "proj"))
    list = browser
    press(list, "right")

    assert_empty titles(search("tlrbsrch", list)), "letters of the home folder's name matched"
    { "prj" => "scattered letters of the folder", "~/pro" => "the folder as it is written",
      File.join(@home, "proj") => "the whole path" }.each do |typed, what|
      list = browser
      press(list, "right")

      assert_equal ["first"], titles(search(typed, list)), what
    end
  end

  # ledger: REQ-SESSION-6 "세션 ID의 앞부분"
  def test_the_start_of_a_session_id_finds_it
    session("a", *talk("first", "one"), id: "01a9f3c2-7d4e-7000-8000-000000000000")
    session("b", *talk("second", "two"), id: "02bb0000-0000-7000-8000-000000000000")

    assert_equal ["first"], titles(search("01a9f3c2"))
    assert_empty titles(search("19f3c2")), "scattered characters do not search an id"
  end

  # ledger: REQ-SESSION-6 "따옴표로 묶은 구절"
  def test_a_quoted_phrase_is_searched_as_it_is_written
    session("a", *talk("first", "the build fails on\n   the clean machine"))
    session("b", *talk("second", "the machine is clean and the build fails"))

    assert_equal ["first"], titles(search('"fails on the clean"'))
    assert_equal ["first"], titles(search('"BUILD FAILS" clean "on the"')), "every part must be there"
    assert_empty titles(search('"clean build"'))
    assert_equal %w[first second], titles(search('"" clean build')).sort, "an empty phrase asks for nothing"
  end

  # ledger: REQ-SESSION-6 "닫히지 않은 따옴표"
  def test_an_unclosed_quote_is_searched_as_plain_words
    session("a", *talk("first", 'he said "stop here'))
    session("b", *talk("second", "stop there"))

    assert_equal ["first"], titles(search('"stop')), "the quote is one of the characters"
    assert_equal ["first"], titles(search('"stop here')), "each word is looked for on its own"
  end

  # ledger: REQ-SESSION-6 "한글"
  def test_korean_is_found_in_titles_and_in_the_conversation
    session("a", *talk("결제 작업 정리", "끝"))
    session("b", *talk("다른 일", "빌드가 실패한 원인은 캐시입니다"))

    assert_equal ["결제 작업 정리"], titles(search("결제"))
    list = search("캐시")

    assert_equal ["다른 일"], titles(list)
    assert_includes shown(list), "원인은 캐시입니다"
  end

  # ledger: REQ-SESSION-6 "맞는 것이 없음"
  def test_nothing_that_matches_leaves_an_empty_list
    session("a", *talk("first", "one"))
    list = search("qqqqqq")

    assert_empty titles(list)
    assert_includes shown(list), "No matches"
  end

  def test_the_best_match_is_listed_first
    session("name", *talk("zebra crossing", "one"), ago: 500)
    session("said", *talk("about animals", "a zebra"), ago: 100)
    session("loose", *talk("zany eel brat", "two"), ago: 10)

    assert_equal ["zebra crossing", "about animals", "zany eel brat"], titles(search("zebra"))
  end

  def test_a_session_that_only_needs_a_title_match_is_not_read
    path = session("a", *talk("zebra crossing", "one"))
    list = browser(slice: 0.0)
    File.delete(path)
    list.type("zebra")

    assert_equal ["zebra crossing"], titles(list), "a title matches at once"
    refute_predicate list, :busy?
  end

  def test_nothing_is_read_before_something_is_typed
    session("a", *talk("first", "one"))
    list = browser

    refute_predicate list, :busy?
    list.type(" ")

    refute_predicate list, :busy?
  end

  def test_a_pattern_is_searched_with_re
    session("a", *talk("first", "error code 4711 in the log"))
    session("b", *talk("second", "error code none"))

    assert_equal ["first"], titles(search("re:code \\d{4}"))
    assert_equal ["second"], titles(search("re:^SECOND$")), "a pattern ignores the case and reads each text"
  end

  def test_a_bad_pattern_says_so_and_matches_nothing
    session("a", *talk("first", "one"))
    list = search("re:(")

    assert_empty titles(list)
    assert_includes shown(list), "Bad pattern"
    assert_includes shown(search("re:")), "Empty pattern"
  end

  def test_a_pattern_that_takes_too_long_does_not_freeze_the_screen
    session("a", *talk("first", "#{"a" * 64}!"))
    session("b", *talk("second", "#{"a" * 64}!"))
    list = browser
    took = timed { search("re:(a+)+\\1$", list) }

    assert_empty titles(list)
    assert_includes shown(list), "The pattern takes too long"
    assert_operator took, :<, 1000.0, "one match gave up, not every one"
    assert_equal %w[first second], titles(search("re:!$")).sort, "the next pattern is searched"
  end

  def test_what_the_program_added_tool_output_and_thinking_are_not_searched
    note = TLRuby::Note.about("platypus").entry
    notice = "#{TLRuby::Todo::Notice::OPENING}\nokapi\n</todo-list>"
    session("a", *talk("first", "one"),
            entry("message", "t1", "a2", message: { role: "toolResult", toolCallId: "c", toolName: "bash",
                                                    content: [{ type: "text", text: "giraffe" }], isError: false }),
            entry("message", "t2", "t1", message: { role: "assistant",
                                                    content: [{ type: "thinking", thinking: "walrus" }] }),
            entry("message", "t3", "t2", message: { role: "bashExecution", command: "gibbon", output: "ibex" }),
            entry("custom_message", "n1", "t3", customType: note["customType"], content: note["content"],
                                                display: note["display"]),
            entry("custom_message", "n2", "n1", customType: "x", content: notice, display: true),
            entry("custom_message", "n3", "n2", customType: "x", content: "lemur", display: false))

    %w[giraffe walrus gibbon ibex platypus okapi lemur].each do |word|
      assert_empty titles(search(word)), "#{word} was searched"
    end
  end

  def test_a_called_skill_is_searched_as_what_the_user_typed
    block = TLRuby::SkillCall.block("deploy", "/skills/deploy/SKILL.md", "Run the quokka checklist")
    session("a", said("u1", nil, "user", "#{block}\n\nship the tapir build"))
    session("b", said("u1", nil, "user", "opening words"), said("u2", "u1", "user", block))

    assert_empty titles(search("quokka")), "the skill's own text is not searched"
    assert_equal 1, titles(search("tapir")).size
    assert_equal 2, titles(search("deploy")).size, "the skill's name is what was typed"
  end

  def test_keys_are_masked_where_a_match_is_shown
    key = "sk-search-0123456789abcdef"
    TLRuby::KeyMask::SHARED.add(key)
    session("a", *talk("first", "the key is #{key} and the zebra"))
    list = search("zebra")

    assert_includes shown(list), "[redacted]"
    refute_includes shown(list), "0123456789abcdef"
    assert_empty titles(search("0123456789abcdef")), "a key is not searched"
  end

  def test_the_row_of_the_match_does_not_make_the_list_jump
    session("title", *talk("zebra title", "one"), ago: 10)
    session("said", *talk("animals", "a zebra"), ago: 20)
    session("other", *talk("zebra again", "two"), ago: 30)
    list = search("zebra")
    heights = 3.times.map do
      height = screen(list).size
      press(list, "down")
      height
    end

    assert_equal 1, heights.uniq.size, heights.inspect
  end

  def test_the_head_row_says_how_far_the_reading_is
    3.times { |number| session("s#{number}", *talk("talk #{number}", "zebra"), ago: number + 1) }
    list = browser(slice: 0.0)
    list.type("zebra")

    assert_includes screen(list).first, "searching 0/3"
    list.step while list.busy? && titles(list).empty?

    assert_match(%r{searching [12]/3}, screen(list).first)
    assert_includes screen(list, 80).first, "1/3" if titles(list).size == 1
    settle(list)

    refute_includes screen(list).first, "searching"
  end

  # ledger: REQ-SESSION-6 "읽는 중에 글자를 더 침"
  def test_more_typing_while_it_reads_searches_for_all_that_is_typed
    session("a", *talk("first", "zebra stripes"), ago: 10)
    session("b", *talk("second", "zebra crossing"), ago: 20)
    session("c", *talk("third", "nothing"), ago: 30)
    list = browser(slice: 0.0)
    list.type("zebra")
    list.step while list.busy? && titles(list).empty?

    assert_predicate list, :busy?, "the reading goes on"
    list.type(" crossing")
    settle(list)

    assert_equal ["second"], titles(list)
    " zebra".each_char { |char| press(list, char) }

    assert_equal ["second"], titles(list)
    press(list, "backspace")

    assert_equal ["second"], titles(list)
  end

  def test_the_first_row_stays_chosen_until_the_user_moves
    session("said", *talk("animals", "a zebra"), ago: 10)
    session("name", *talk("zebra crossing", "one"), ago: 20)
    list = search("zebra", browser(slice: 0.0))

    assert_equal "zebra crossing", list.selected.title
  end

  # ledger: REQ-SESSION-6 "현재 폴더와 모든 폴더를 바꿈"
  def test_switching_between_this_folder_and_all_folders_keeps_the_search
    other = "/other"
    session("a", *talk("here", "a zebra"), ago: 100)
    session("b", *talk("there", "a zebra"), ago: 10, cwd: other)
    session("c", *talk("here too", "nothing"), ago: 5)
    list = search("zebra")

    assert_equal ["here"], titles(list)
    press(list, "right")

    assert_equal %w[there here], titles(list)
    assert_equal "here", list.selected.title, "the chosen session stays chosen"
    press(list, "left")

    assert_equal ["here"], titles(list)
    assert_equal "here", list.selected.title
  end

  # ledger: REQ-SESSION-6 "찾은 뒤 순서를 바꿈"
  def test_changing_the_order_keeps_the_search_and_the_chosen_session
    made = ->(minutes) { { timestamp: (NOW - (minutes * 60)).iso8601(3) } }
    session("a", *talk("made first", "a zebra"), ago: 10, **made.call(90))
    session("b", *talk("made last", "a zebra"), ago: 100, **made.call(30))
    session("c", *talk("unrelated", "nothing"), ago: 1, **made.call(1))
    list = search("zebra")

    assert_equal ["made first", "made last"], titles(list)
    press(list, "down")

    assert_equal "made last", list.selected.title
    press(list, "tab")
    press(list, "right")

    assert_equal ["made last", "made first"], titles(list)
    assert_equal "made last", list.selected.title
  end

  def test_details_and_the_transcript_work_while_something_is_searched
    session("a", *talk("first", "a zebra"))
    session("b", *talk("second", "nothing"))
    list = search("zebra")
    card = press(list, "e", :ctrl)
    card.step while card.busy?

    assert_includes card.text, "Messages"
    assert_includes card.text, "a zebra"
    assert_includes shown(list), "> zebra", "the search was lost under the window"
    press(list, "t", :ctrl)

    assert_predicate list, :full?
    assert list.back
    assert_equal ["first"], titles(list)
    assert_includes shown(list), "> zebra"
  end

  # ledger: REQ-SESSION-6 "깨진 세션 파일"
  def test_broken_session_files_are_skipped
    path = session("a", *talk("first", "one"))
    File.open(path, "a") { |file| file.write("{\"type\":\"message\",\"role\":\"user\" broken\n\xff\xfe\n") }
    File.open(path, "a") { |file| file.puts(JSON.generate(said("z", "a2", "user", "after the zebra"))) }
    File.write(File.join(@folder, "junk.jsonl"), "not a session at all zebra\n")
    list = search("zebra")

    assert_equal ["first"], titles(list)
    assert_includes shown(list), "1 broken session file skipped"
  end

  # ledger: REQ-SESSION-6 "찾는 사이에 지워진 파일"
  def test_a_file_deleted_while_it_is_searched_does_no_harm
    session("a", *talk("first", "a zebra"), ago: 10)
    gone = session("b", *talk("second", "a zebra"), ago: 20)
    broken = session("c", *talk("third", "a zebra"), ago: 30)
    list = browser(slice: 0.0)
    list.type("zebra")
    File.delete(gone)
    File.delete(broken)
    Dir.mkdir(broken)
    settle(list)

    assert_equal ["first"], titles(list)
    press(list, "down")
    press(list, "enter")

    assert_equal "a", File.basename(list.selected.value, ".jsonl")
  end

  # ledger: REQ-SESSION-6 "세션 내용의 제어 문자가 화면에서 실행되지 않음"
  def test_control_characters_in_a_session_never_reach_the_screen
    session("a", *talk("first \e[31m", "before \e]0;pwned\a\e[2J zebra \u009b5A\r\t after"))
    list = search("zebra")
    lines = screen(list)

    assert(lines.any? { |line| line.include?("zebra") })
    lines.each { |line| refute_match CONTROL, line }
  end

  # ledger: REQ-SESSION-6 "찾은 내용이 다른 곳에 저장되지 않음"
  def test_searching_writes_nothing
    session("a", *talk("first", "a zebra"))
    session("b", *talk("second", "nothing"))
    before = snapshot
    list = search("zebra")
    shown(list)
    press(list, "right")

    assert_equal before, snapshot
  end

  def snapshot
    Dir.glob(File.join(@home, "**", "*"), File::FNM_DOTMATCH).sort.map do |path|
      [path, File.mtime(path), (Digest::SHA256.file(path).hexdigest if File.file?(path))]
    end
  end

  def test_pasted_text_starts_the_reading_again
    session("a", *talk("first", "a zebra"))
    woken = [] #: Array[Integer]
    list = browser(woken: ->(_) { woken << 1 })
    list.type("zebra")

    assert_equal [1], woken
    settle(list)
    list.type("")

    assert_equal [1], woken, "nothing waits, so nothing is woken"
  end

  def test_the_texts_kept_in_memory_have_a_bound
    first = session("a", *talk("first", "a" * 600))
    second = session("b", *talk("second", "b" * 600))
    texts = TLRuby::Session::Search::Texts.new(limit: 1000)
    read = ->(path) { texts.read(path, File.mtime(path), deadline: Float::INFINITY) }

    assert_includes read.call(first), "a" * 600
    assert_includes read.call(second), "b" * 600
    assert_operator texts.bytes, :<=, 1000
    assert_includes read.call(first), "a" * 600
    File.open(first, "a") { |file| file.puts(JSON.generate(said("z", "a2", "user", "newer words"))) }
    File.utime(NOW, NOW, first)

    assert_includes read.call(first), "newer words", "a changed file is read again"
    assert_operator texts.bytes, :<=, 1000
  end

  def test_a_large_file_is_read_in_several_steps
    path = session("a", *talk("first", "one"), *Array.new(50) { |turn| said("m#{turn}", "a2", "user", "line #{turn}") })
    texts = TLRuby::Session::Search::Texts.new
    steps = 0
    text = nil
    until text
      text = texts.read(path, File.mtime(path), deadline: 0.0)
      steps += 1
    end

    assert_operator steps, :>, 10
    assert_includes text, "line 49"
    assert_includes text, "one"
  end

  # 1,000 sessions, each with a talk and large tool output: what one key and one
  # step of the reading take, in CPU time of a process of its own.
  def test_keys_and_steps_stay_short_with_a_thousand_large_sessions
    write_many(1000)
    root = File.expand_path("..", __dir__)
    script = File.join(root, "test/support/search_times.rb")
    rounds = Array.new(Timing::ROUNDS) do |round|
      out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Itest", script, @folder, chdir: root)

      assert_predicate status, :success?, err
      figures = JSON.parse(out)
      puts format("search, round %d of %d: kept %.1f MB, resident +%.0f MB, first search %.0f ms (CPU)",
                  round + 1, Timing::ROUNDS, figures.fetch("kept") / 1e6, figures.fetch("grown") / 1024.0,
                  figures.fetch("whole"))

      assert_equal 1000, figures.fetch("found")
      assert_operator figures.fetch("kept"), :<=, TLRuby::Session::Search::Texts::LIMIT
      figures
    end

    assert_operator rounds.map { |figures| timing("search keys", figures.fetch("keys")).p95 }.min, :<=, 50.0
    assert_operator rounds.map { |figures| timing("search steps", figures.fetch("steps")).p95 }.min, :<=, 50.0
  end

  def write_many(count)
    said_at_length = "도구가 읽은 긴 내용 and more words " * 20
    output = "x" * 20_000
    count.times do |number|
      records = talk("talk number #{number}", said_at_length + "needle")
      records << entry("message", "t", "a2", message: { role: "toolResult", toolCallId: "c", toolName: "bash",
                                                       content: [{ type: "text", text: output }], isError: false })
      9.times { |turn| records << said("m#{turn}", "a2", "assistant", said_at_length) }
      session("s#{number}", *records, ago: number + 1)
    end
  end
end
