# frozen_string_literal: true

require "test_helper"
require "support/clocked_app"
require "support/fake_llm"
require "support/session_records"
require "support/timing"
require "json"
require "open3"
require "rbconfig"
require "stringio"
require "tlruby"
require "tlruby/agent/loop"
require "tlruby/session/list"
require "tlruby/session/store"
require "tlruby/tui/pickers"
require "tlruby/tui/session_details"

# The windows that choose a session, a model or a branch, and what choosing in
# them does.

module PickerScreen
  def drawn(picker) = picker.rows.map { |row| row.map(&:first).join }

  def titles(picker) = picker.items.map(&:title)

  def item(title, **fields) = TLRuby::TUI::Picker::Item.new(value: title, title: title, **fields)

  def picker(*titles, **options) = TLRuby::TUI::Picker.new(titles.map { |title| item(title) }, **options)

  def list(count, **options) = picker(*(1..count).map { |number| format("item %02d", number) }, **options)
end

class PickersTest < Minitest::Test
  include PickerScreen
  include SessionRecords
  include Timing

  NOW = Time.utc(2026, 1, 1, 12, 0, 0)

  LAB = { "lab" => { "baseUrl" => "http://localhost:1/v1", "api" => "openai-completions",
                     "models" => [{ "id" => "local", "maxTokens" => 1234 }] } }.freeze

  def completion(text)
    FakeLLM.completion([FakeLLM.chunk({ role: "assistant" }), FakeLLM.chunk({ content: text }),
                        FakeLLM.chunk(finish: "stop")])
  end

  # An agent with the bash tool that asks the fake server at +url+.
  def with_agent(url)
    Dir.mktmpdir("tlruby-picker") do |dir|
      kernel = TLRuby::CLI.boot({ "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url },
                                warnings: StringIO.new, tools: %w[bash], cwd: dir)
      spec = TLRuby::Models::Catalog.new.model("anthropic", "claude-opus-5-5")
      agent = TLRuby::Agent::Loop.new(client: kernel.service("llm"), pipeline: kernel.service("tools"),
                                      model: spec.id, spec: spec)
      yield agent, kernel, TLRuby::Session::Store.memory(cwd: dir)
    ensure
      kernel&.plugins&.reverse_each { |name| kernel.unload(name) }
    end
  end

  # ledger: REQ-TUI-12 "실행 중에 모델 변경"
  def test_a_run_takes_the_model_chosen_while_it_goes_on
    FakeLLM.run(FakeLLM.reply(FakeLLM.tool_events(["t1", "bash", { command: "true" }]))) do |url, server|
      FakeLLM.run(completion("done")) do |other_url, other|
        with_agent(url) do |agent, kernel, session|
          lab = TLRuby::Models::Catalog.new(LAB).model("lab", "local")
          agent.run([TLRuby::LLM::UserMessage.new(content: "go")]) do |event|
            session.record(event.message) if event.message && event.type == "message_end"
            next unless event.type == "tool_execution_start"

            client = kernel.service("llm_clients").build(provider: "lab", api: lab.api, key: "other-key",
                                                         base_url: "#{other_url}/v1")
            agent.change(client: client, model: lab.id, thinking: nil, spec: lab)
            session.change_model(provider: "lab", model: lab.id, thinking: nil)
          end

          assert_equal 1, server.requests.size
          sent = other.requests.fetch(0)
          assert_equal ["local", 1234, "Bearer other-key"],
                       [sent.json["model"], sent.json["max_completion_tokens"], sent.headers["authorization"]]
          assert_equal %w[lab local], session.model
        end
      end
    end
  end

  def test_a_change_of_model_records_the_level_only_when_it_changes
    session = TLRuby::Session::Store.memory(cwd: Dir.pwd)
    session.start(provider: "anthropic", model: "claude-opus-5-5", thinking: "high")
    session.change_model(provider: "anthropic", model: "claude-sonnet-5-6", thinking: "high")
    session.change_model(provider: "lab", model: "local", thinking: nil)
    types = session.entries.map { |entry| entry.values_at("type", "modelId", "thinkingLevel").compact }

    assert_equal [["model_change", "claude-opus-5-5"], %w[thinking_level_change high],
                  ["model_change", "claude-sonnet-5-6"], %w[model_change local], %w[thinking_level_change off]], types
  end

  def setup
    @folder = Dir.mktmpdir("tlruby-pickers")
  end

  def teardown
    FileUtils.remove_entry(@folder)
  end

  # The list of sessions of the folder of work, not read yet.
  def browser(current: nil)
    source = ->(_everywhere, _order) { TLRuby::Session::List.new(@folder, cwd: "/work") }
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "TERM" => "dumb" }))
    TLRuby::TUI::SessionBrowser.new(source, effects: effects, keys: TLRuby::TUI::Keybindings.new, current: current,
                                            clock: -> { NOW })
  end

  def sessions(current: nil)
    browser = browser(current: current)
    browser.step while browser.busy?
    browser.picker
  end

  # ledger: REQ-TUI-12 "목록이 비어 있음"
  def test_an_empty_list_says_so_and_chooses_nothing
    picker = sessions

    assert_equal ["> ", "  No sessions found"], drawn(picker)
    assert_nil picker.selected
    assert_equal :handled, picker.perform("tui.select.confirm")
    %w[up down pageUp pageDown].each { |way| picker.perform("tui.select.#{way}") }

    assert_nil picker.selected
    assert_equal :cancelled, picker.perform("tui.select.cancel")
  end

  def test_only_the_sessions_of_the_folder_of_work_are_listed
    write_talk(@folder, "mine", "mine", at: NOW)
    write_talk(@folder, "theirs", "theirs", cwd: "/elsewhere", at: NOW)

    assert_equal ["mine"], titles(sessions)
    assert_equal %w[mine theirs], TLRuby::Session::List.new(@folder).all.map(&:title).sort
  end

  def test_a_folder_that_cannot_be_read_says_why
    File.chmod(0o000, @folder)
    skip "this user reads everything" if File.readable?(@folder)

    error = assert_raises(TLRuby::Session::Error) { TLRuby::Session::List.new(@folder) }

    assert_includes error.message, "Cannot read the session folder #{@folder}"
  ensure
    File.chmod(0o700, @folder)
  end

  def test_a_folder_that_is_not_there_is_an_empty_list
    list = TLRuby::Session::List.new(File.join(@folder, "none"))

    assert_predicate list, :done?
    assert_empty list.all
  end

  # ledger: REQ-TUI-12 "검색어로 거르기"
  def test_typing_narrows_the_list_and_erasing_widens_it
    write_talk(@folder, "s1", "커밋 메시지를 고쳐 줘", at: NOW - 60)
    write_talk(@folder, "s2", "fix the flaky test", at: NOW - 120)
    write_talk(@folder, "s3", "read the config", name: "설정 정리", at: NOW - 180)
    picker = sessions

    assert_equal ["커밋 메시지를 고쳐 줘", "fix the flaky test", "설정 정리"], titles(picker)
    "설정".each_char { |char| picker.type(char) }

    assert_equal ["설정 정리"], titles(picker)
    assert_equal "설정 정리", picker.selected.title
    2.times { picker.perform("tui.editor.deleteCharBackward") }
    picker.type("flaky")

    assert_equal ["fix the flaky test"], titles(picker)
    picker.type("zzz")

    assert_empty picker.items
    assert_includes drawn(picker), "  No matches"
  end

  def test_the_matched_characters_are_marked
    picker = TLRuby::TUI::Picker.new([item("커밋 메시지", description: "git commit")])
    picker.type("커밋 git")
    row = picker.rows.fetch(1)

    assert_equal "커밋git", row.filter_map { |text, style| text if style == :match }.join
    assert_includes row, [" 메시지", :selected]
  end

  Model = TLRuby::TUI::Pickers::Model

  def test_models_are_cycled_forwards_and_backwards
    models = [Model.new("anthropic", "claude-opus-5-5"), Model.new("anthropic", "claude-sonnet-5-6"),
              Model.new("openai", "gpt-6.2-sol")]
    first, second, third = models

    assert_equal second, TLRuby::TUI::Pickers.cycle(models, first, 1)
    assert_equal first, TLRuby::TUI::Pickers.cycle(models, third, 1)
    assert_equal third, TLRuby::TUI::Pickers.cycle(models, first, -1)
    assert_equal first, TLRuby::TUI::Pickers.cycle(models, nil, 1)
    assert_nil TLRuby::TUI::Pickers.cycle([], nil, 1)
  end

  # ledger: REQ-TUI-12 "깨진 세션 파일이 섞여 있음"
  def test_broken_session_files_are_left_out_and_counted
    write_talk(@folder, "good", "좋은 세션", at: NOW - 30)
    File.write(File.join(@folder, "cut.jsonl"), "{")
    File.write(File.join(@folder, "empty.jsonl"), "")
    File.binwrite(File.join(@folder, "binary.jsonl"), "\xff\xfe\x00\n".b)
    File.write(File.join(@folder, "other.jsonl"), "{\"type\":\"message\"}\n")
    Dir.mkdir(File.join(@folder, "folder.jsonl"))
    picker = sessions

    assert_includes titles(picker), "좋은 세션", "broken session hid the others"
    assert_equal ["좋은 세션"], titles(picker)
    assert_equal "  5 broken session files skipped", drawn(picker).last
  end

  def test_a_torn_last_line_does_not_hide_a_session
    path = write_talk(@folder, "torn", "half written", at: NOW)
    File.write(path, "{\"type\":\"session_info\",\"id\":\"x", mode: "a")

    assert_equal ["half written"], titles(sessions)
  end

  def test_a_session_row_shows_how_many_messages_and_how_long_ago
    write_talk(@folder, "s1", "hello", at: NOW - (3 * 3600))
    picker = sessions(current: File.join(@folder, "s1.jsonl"))
    picker.resize(50, 10)

    assert_equal "→ hello (current)#{" " * 29}2 3h", drawn(picker).fetch(1)
  end

  def test_sessions_come_in_as_they_are_read
    1.upto(60) { |number| write_talk(@folder, "s#{number}", "talk #{number}", at: NOW - number) }
    browser = browser()
    picker = browser.picker

    assert_includes drawn(picker), "  loading…"
    browser.step

    assert_equal 50, picker.items.size
    assert_includes drawn(picker).last, "loading…"
    picker.perform("tui.select.down")
    browser.step

    assert_equal "talk 2", picker.selected.title, "the choice moved as more came in"
    assert_equal 60, picker.items.size
    refute_includes drawn(picker).join, "loading…"
  end

  def test_what_is_being_searched_for_holds_for_what_comes_in_later
    picker = picker("alpha", "beta", loading: true)
    picker.type("bet")
    picker.add([item("better")])

    assert_equal %w[beta better], titles(picker)
  end

  def test_up_and_down_wrap_around
    picker = list(3)
    picker.perform("tui.select.up")

    assert_equal "item 03", picker.selected.title
    picker.perform("tui.select.down")

    assert_equal "item 01", picker.selected.title
  end

  def test_a_page_goes_one_window_and_stops_at_the_ends
    picker = list(30, search: false)
    picker.resize(80, 6)
    picker.perform("tui.select.pageDown")

    assert_equal "item 06", picker.selected.title
    10.times { picker.perform("tui.select.pageDown") }

    assert_equal "item 30", picker.selected.title
    picker.perform("tui.select.pageUp")

    assert_equal "item 25", picker.selected.title
    10.times { picker.perform("tui.select.pageUp") }

    assert_equal "item 01", picker.selected.title
  end

  def test_home_and_end_go_to_the_first_and_the_last
    picker = list(30)
    picker.perform("tui.editor.cursorLineEnd")

    assert_equal "item 30", picker.selected.title
    picker.perform("tui.editor.cursorLineStart")

    assert_equal "item 01", picker.selected.title
  end

  def test_a_list_longer_than_the_window_shows_a_part_around_the_choice
    picker = list(30, search: false)
    picker.resize(80, 6)
    7.times { picker.perform("tui.select.down") }

    assert_equal ["  item 06", "  item 07", "→ item 08", "  item 09", "  item 10", "  (8/30)"], drawn(picker)
  end

  def test_no_window_is_higher_or_wider_than_it_was_given
    picker = TLRuby::TUI::Picker.new(
      (1..20).map { |number| item("한글 제목 #{number} " * 4, description: "설명 " * 30, marks: ["current"]) },
      heading: "아주 긴 질문 " * 20, note: "알림 " * 20, loading: true
    )
    picker.type("한")
    [1, 2, 3, 5, 9, 24].product([1, 3, 5, 12, 41, 80]).each do |height, width|
      picker.resize(width, height)
      rows = picker.rows

      assert_operator rows.size, :<=, height, "#{width}x#{height}"
      rows.each do |row|
        cells = row.sum { |text, _| TLRuby::TUI::Cells.sum(text.grapheme_clusters) }

        assert_operator cells, :<=, width, "#{width}x#{height}: #{row.inspect}"
      end
      assert_operator rows.join, :include?, "→", "#{width}x#{height} shows no choice" if width > 1
    end
  end

  def test_korean_titles_keep_the_descriptions_in_one_column
    picker = TLRuby::TUI::Picker.new([item("커밋", description: "first"), item("review-all", description: "second")],
                                     search: false)

    columns = drawn(picker).map { |row| TLRuby::TUI::Cells.sum(row[0, row.index(/first|second/)].grapheme_clusters) }

    assert_equal [14, 14], columns
  end

  def test_an_item_keeps_nothing_a_terminal_obeys
    picker = TLRuby::TUI::Picker.new([item("a\e[31mred\e[0m\r\nnext\tline\a", description: "\e]0;title\a설명")],
                                     heading: "\e[2Jheading")

    assert_equal ["ared next   line"], titles(picker)
    assert_equal "설명", picker.items.first.description
    refute_match(/[[:cntrl:]]/, drawn(picker).join)
  end

  def test_the_cursor_follows_the_search_line
    picker = picker("a", heading: "Pick")
    picker.type("한글")

    assert_equal [6, 1], picker.cursor
    assert_nil picker("a", search: false).cursor
  end

  def test_a_yes_or_no_question_is_a_small_list
    picker = TLRuby::TUI::Picker.yes_no("Trust this folder?\n/work/한글")

    assert_equal ["Trust this folder?", "/work/한글", "→ Yes", "  No"], drawn(picker)
    assert_equal :handled, picker.type("x")
    assert_equal :chosen, picker.type("N")
    assert_equal false, picker.selected.value
  end

  def test_a_question_of_several_choices_is_answered_or_dismissed
    choices = %w[once always never].map { |word| item(word) }
    picker = TLRuby::TUI::Picker.question("Allow?", choices, selected: 1)

    assert_equal "always", picker.selected.value
    assert_equal :chosen, picker.perform("tui.select.confirm")
    assert_equal :cancelled, picker.perform("tui.select.cancel")
    assert_nil picker.perform("tui.editor.yank")
  end

  # ledger: REQ-TUI-12 "세션 1,000개 목록이 500ms 이하"
  def test_a_thousand_sessions_are_listed_within_500_ms
    long = "도구가 읽은 긴 내용 " * 40
    1000.times do |number|
      talk = [head("s#{number}"), spoken("u0", nil, "user", words("talk number #{number}"))]
      49.times { |turn| talk << spoken("m#{turn}", "u#{turn}", "assistant", words(long), stopReason: "stop") }
      write_records(File.join(@folder, "s#{number}.jsonl"), *talk)
    end
    bytes = Dir.children(@folder).sum { |name| File.size(File.join(@folder, name)) }
    root = File.expand_path("../..", __dir__)
    script = File.join(root, "test/support/menu_times.rb")
    measured = Array.new(Timing::ROUNDS) do |round|
      out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Itest", script, "sessions", @folder, chdir: root)

      assert_predicate status, :success?, err
      figures = JSON.parse(out)

      assert_equal 1000, figures.fetch("listed")
      puts format("1,000 sessions (%.1f MB), round %d of %d: all %.0f ms, first 50 %.0f ms (CPU)",
                  bytes / 1e6, round + 1, Timing::ROUNDS, figures.fetch("all"), figures.fetch("first"))
      figures.fetch("all")
    end

    assert_operator measured.min, :<=, 500
  end
end
