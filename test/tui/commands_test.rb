# frozen_string_literal: true

require "test_helper"
require "support/fake_host"
require "support/session_records"
require "support/timing"
require "open3"
require "rbconfig"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/completion"
require "tlruby/tui/editor"
require "tlruby/tui/pickers"
require "tlruby/session/branches"

module CommandScene
  def setup
    @host = FakeHost.new
    @commands = TLRuby::TUI::Commands.new { |text, kind| @host.notice(text, kind) }
    @disposer = TLRuby::TUI::BuiltinCommands.register(@commands, @host)
    @completion = TLRuby::TUI::Completion.new(@commands)
    @editor = TLRuby::TUI::Editor.new
  end

  def type(text)
    text.each_char do |char|
      @editor.type(char)
      @completion.update(@editor)
    end
  end

  def key(action) = @completion.perform(action, @editor)

  def listed = @completion.picker&.items&.map(&:title)

  def add(name, **options, &run)
    @commands.add(name, description: options.delete(:description) || "about #{name}", **options, &run || ->(_) {})
  end

  def run_line(line, running: false) = @commands.dispatch(line, running: running)
end

class CommandListTest < Minitest::Test
  include CommandScene
  include Timing

  def test_a_slash_in_an_empty_box_opens_the_list_of_all_commands
    type("/")

    assert_equal %w[model tree thinking copy name session hotkeys fork new compact resume quit], listed,
                 "the command list did not open"
    assert_includes @completion.picker.rows.first.map(&:first).join, "<provider/model> — Select model"
  end

  def test_commands_of_skills_templates_and_mods_are_in_the_same_list
    add("skill:deploy", source: :skill)
    add("review", source: :template)
    type("/")

    assert_equal %w[skill:deploy review], listed.last(2)
  end

  def test_what_is_typed_narrows_the_list_with_exact_and_prefix_matches_first
    add("skill:research-idea", source: :skill)
    add("renew")
    type("/ne")

    assert_equal "new", listed.first
    assert_includes listed, "renew"
    type("w")

    assert_equal %w[new renew], listed
    4.times { @editor.perform("tui.editor.deleteCharBackward") }
    @completion.update(@editor)
    type("/idea")

    assert_equal "skill:research-idea", listed.first
  end

  # The search alone would put a match near the start first.
  def test_a_name_that_starts_with_what_is_typed_comes_before_one_found_earlier_in_it
    add("a-dep")
    add("skill:deploy", source: :skill)
    add("dep-x-long-name-of-a-command")
    add("x-dep", source: :template)
    add("dep")
    type("/dep")

    assert_equal "dep", listed.first
    assert_equal %w[dep-x-long-name-of-a-command skill:deploy], listed[1, 2].sort
    assert_equal %w[a-dep x-dep], listed.last(2)
  end

  def test_a_skill_is_found_by_its_bare_name
    add("skill:deep-research", source: :skill)
    add("skill:research-idea", source: :skill)
    add("desert")
    type("/dee")

    assert_equal "skill:deep-research", listed.first
  end

  # ledger: REQ-CMD-1 "맞는 명령이 없음"
  def test_the_list_closes_when_nothing_matches_and_the_line_is_sent_as_text
    type("/zzz")

    assert_nil @completion.picker
    assert_nil key("tui.select.confirm")
    refute run_line(@editor.text)
  end

  # ledger: REQ-CMD-1 "글 중간의 /"
  def test_a_slash_inside_the_text_opens_nothing
    type("see /tmp")

    assert_nil @completion.picker
    @editor.replace("first line\n/mo")
    @completion.update(@editor)

    assert_nil @completion.picker
  end

  def test_space_before_the_slash_is_kept
    type("  /mod")
    key("tui.input.tab")

    assert_equal "  /model ", @editor.text
  end

  # ledger: REQ-CMD-1 "한글로 검색"
  def test_a_command_with_a_korean_name_is_found_by_korean_letters
    add("커밋-정리", source: :template, description: "커밋을 정리한다")
    add("요약", source: :template)
    type("/요")

    assert_equal ["요약"], listed
    2.times { @editor.perform("tui.editor.deleteCharBackward") }
    @completion.update(@editor)
    type("/정리")

    assert_equal ["커밋-정리"], listed
    assert_includes @completion.picker.rows.first, ["정리", :match]
    key("tui.input.tab")

    assert_equal "/커밋-정리 ", @editor.text
  end

  # ledger: REQ-CMD-1 "화면보다 긴 목록"
  def test_a_list_longer_than_its_window_scrolls
    type("/")
    @completion.resize(60, 6)
    rows = @completion.picker.rows.map { |row| row.map(&:first).join }

    assert_equal 6, rows.size
    assert_equal "  (1/12)", rows.last
    assert_equal :handled, key("tui.select.up")
    assert_includes @completion.picker.rows.map { |row| row.map(&:first).join }.join("\n"), "→ quit"
    assert_equal :handled, key("tui.select.pageUp")
    assert_equal "hotkeys", @completion.picker.selected.value
  end

  def test_no_window_is_taller_than_pi_shows_it
    type("/")
    @completion.resize(80, 30)

    assert_equal 6, @completion.picker.rows.size
  end

  # ledger: REQ-CMD-1 "목록을 Esc로 닫으면 입력한 글은 남음"
  def test_esc_closes_the_list_and_leaves_the_text
    type("/mo")

    assert_equal :handled, key("tui.select.cancel")
    assert_nil @completion.picker
    assert_equal "/mo", @editor.text
    @completion.update(@editor)

    assert_nil @completion.picker, "it came back though nothing was typed"
    type("d")

    assert_equal ["model"], listed
  end

  def test_tab_brings_a_closed_list_back
    type("/mo")
    key("tui.select.cancel")

    assert_equal :handled, key("tui.input.tab")
    assert_equal "model", listed.first
  end

  def test_tab_in_plain_text_is_left_to_the_caller
    type("plain")

    assert_nil key("tui.input.tab")
    assert_nil key("tui.select.up")
  end

  def test_enter_completes_a_command_name_and_asks_for_it_to_be_sent
    type("/res")

    assert_equal :submit, key("tui.select.confirm")
    assert_equal "/resume ", @editor.text
    assert_nil @completion.picker
  end

  def test_tab_completes_a_command_name_and_goes_on_to_its_arguments
    type("/mod")

    assert_equal :handled, key("tui.input.tab")
    assert_equal "/model ", @editor.text
    assert_nil @completion.picker
    type("s")

    assert_includes listed, "claude-sonnet-5-6"
    type("on")

    assert_equal "claude-sonnet-5-6", listed.first
    assert_equal :handled, key("tui.select.confirm")
    assert_equal "/model anthropic/claude-sonnet-5-6", @editor.text
    assert_nil @completion.picker
  end

  def test_the_text_after_the_cursor_stays
    @editor.replace("/mo tail")
    5.times { @editor.perform("tui.editor.cursorLeft") }
    @completion.update(@editor)
    key("tui.input.tab")

    assert_equal "/model  tail", @editor.text
    assert_equal [0, 7], @editor.cursor
  end

  def test_a_list_left_behind_by_another_change_of_the_text_does_nothing
    type("/res")
    @editor.replace("kept")

    assert_nil key("tui.select.confirm")
    assert_equal "kept", @editor.text
    assert_nil @completion.picker
  end

  def test_completions_that_fail_are_told_of_and_the_line_can_still_be_sent
    add("bad", completions: ->(_) { raise "no index" })
    type("/bad x")

    assert_nil @completion.picker
    assert_equal ["/bad could not complete: no index", :error], @host.notices.last
  end

  # ledger: REQ-CMD-1 "실행 중에 목록 열기"
  def test_the_list_opens_during_a_run_and_every_command_is_in_it
    add("later", during_run: false) { raise "ran during a run" }
    type("/")

    assert_includes listed, "later"
    assert run_line("/later", running: true)
    assert_equal ["/later cannot be used while a run is going on", :error], @host.notices.last
  end

  # ledger: REQ-CMD-1 "설명에 든 제어 문자"
  def test_control_characters_in_a_description_are_not_passed_on
    add("evil", description: "\e[2Jwipe\r\nnext\a", argument_hint: "\e]0;x\a<name>", source: :skill)
    type("/evil")
    text = @completion.picker.rows.flat_map { |row| row.map(&:first) }.join

    assert_includes text, "<name> — wipe next"
    refute_match(/[[:cntrl:]]/, text)
  end

  def test_a_name_that_could_not_be_typed_is_refused
    ["", "two words", "a\nb", "a\e[1mb"].each do |name|
      assert_raises(ArgumentError, name.inspect) { add(name) }
    end
  end

  def test_a_taken_name_is_refused_and_a_disposer_takes_back_only_its_own
    assert_raises(ArgumentError) { add("model") }
    first = add("mod:x")

    assert @commands.taken?("mod:x")
    assert_equal ["mod:x"], @commands.suggest("mod:").map(&:name)
    first.call
    second = add("mod:x", description: "again")
    first.call

    assert @commands.taken?("mod:x")
    second.call

    refute @commands.taken?("mod:x")
    assert_empty @commands.suggest("mod:")
    add("mod:y")

    assert_equal ["mod:y"], @commands.suggest("mod:").map(&:name)
  end

  def test_commands_that_are_not_wired_yet_can_be_left_out
    commands = TLRuby::TUI::Commands.new { |text, kind| @host.notice(text, kind) }
    TLRuby::TUI::BuiltinCommands.register(commands, @host, without: %w[compact tree])

    refute commands.taken?("compact")
    refute commands.taken?("tree")
    assert commands.taken?("new")
    refute commands.dispatch("/compact now"), "a command that is not there was taken as one"
  end

  def test_the_built_in_commands_can_be_taken_back
    @disposer.call
    type("/")

    assert_nil @completion.picker
    refute run_line("/new")
  end

  # ledger: REQ-CMD-1 "항목 500개에서 키당 10ms 이하"
  def test_a_key_among_500_commands_takes_at_most_10_ms
    root = File.expand_path("../..", __dir__)
    script = File.join(root, "test/support/menu_times.rb")
    best = best_p95("a key among 500 commands (CPU)") do
      out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Itest", script, "keys", chdir: root)

      assert_predicate status, :success?, err
      JSON.parse(out).fetch("times")
    end

    assert_operator best, :<=, 10
  end
end

class CommandRunTest < Minitest::Test
  include CommandScene
  include SessionRecords

  def said(role, content, **fields)
    message = { "role" => role, "content" => content }.merge(fields.transform_keys(&:to_s))
    @host.session.append({ "type" => "message", "message" => message })
  end

  def test_each_built_in_command_asks_for_its_own_thing
    %w[/resume /new /fork /tree /hotkeys /quit /thinking /model].each { |line| assert run_line(line), line }
    run_line("/compact")
    run_line("/compact keep the file names")

    assert_equal [[:open_sessions], [:new_session], [:open_forks], [:open_branches], [:show_hotkeys], [:quit],
                  [:open_thinking], [:open_models, ""], [:compact, nil], [:compact, "keep the file names"]], @host.calls
  end

  def test_space_around_a_command_does_not_hide_it
    assert run_line("  /quit \n")
    assert_equal [[:quit]], @host.calls
  end

  # ledger: REQ-CMD-2 "모르는 명령은 Pi처럼 글로 보냄"
  def test_a_line_that_is_no_command_is_text_to_send
    ["/nope", "/nope arguments", "/", "//", "/tmp/a.txt is broken", "/quit now", "/new\nsession", "/model\nx",
     "hello /new", "/NEW"].each do |line|
      refute run_line(line), line.inspect
    end

    assert_empty @host.calls
    assert_empty @host.notices
  end

  def test_skills_and_templates_take_their_arguments_as_pi_splits_them
    given = []
    add("skill:go", source: :skill) { |argument| given << argument }
    add("tpl", source: :template) { |argument| given << argument }

    assert run_line("/skill:go now please")
    assert run_line("/tpl\nsecond line")
    refute run_line("/skill:go\nnext")
    assert_equal ["now please", "second line"], given
  end

  # ledger: REQ-CMD-2 "인자가 없는 /name"
  def test_name_without_an_argument_shows_the_name_or_how_to_give_one
    run_line("/name")

    assert_equal ["Usage: /name <name>", :error], @host.notices.last
    @host.session.rename("정리 작업")
    run_line("/name")

    assert_equal ["Session name: 정리 작업", :note], @host.notices.last
  end

  def test_name_with_an_argument_renames_the_session
    run_line("/name  새 이름\e[31m ")

    assert_equal ["Session name set: 새 이름", :note], @host.notices.last
    assert_equal "새 이름", @host.session.entries.last.fetch("name")
  end

  # ledger: REQ-CMD-2 "인자가 있는 /model"
  def test_model_with_a_whole_name_changes_it_and_with_a_part_opens_the_search
    run_line("/model OpenAI/gpt-6.2-sol")
    run_line("/model claude-opus-5-5")
    run_line("/model sonnet")

    assert_equal [[:use_model, "openai/gpt-6.2-sol"], [:use_model, "anthropic/claude-opus-5-5"],
                  [:open_models, "sonnet"]], @host.calls
    assert_equal ["claude-sonnet-5-6"], @host.opened.fetch(0).items.map(&:title)
  end

  def test_thinking_with_a_level_changes_it_and_with_another_word_says_which_there_are
    run_line("/thinking HIGH")
    run_line("/thinking huge")

    assert_equal [[:use_thinking, "high"]], @host.calls
    assert_equal ["Unknown thinking level \"huge\". Available levels: off, minimal, low, medium, high.", :error],
                 @host.notices.last
  end

  def test_copy_gives_the_last_answer_to_the_clipboard
    said("user", words("q"))
    said("assistant", words("첫 답"), stopReason: "stop")
    said("assistant", [{ "type" => "text", "text" => " 마지막 " }, { "type" => "text", "text" => "답 " }],
         stopReason: "stop")
    said("assistant", [], stopReason: "aborted")
    run_line("/copy")

    assert_equal [[:copy, "마지막 답"]], @host.calls
    assert_equal ["Copied last agent message to clipboard", :note], @host.notices.last
  end

  # ledger: REQ-CMD-2 "답변이 없을 때 /copy"
  def test_copy_without_an_answer_says_so
    said("user", words("q"))
    run_line("/copy")

    assert_empty @host.calls
    assert_equal ["No agent messages to copy yet.", :error], @host.notices.last
  end

  # ledger: REQ-CMD-2 "클립보드 프로그램이 없으면 이유를 알림"
  def test_copy_says_why_the_clipboard_could_not_be_written
    said("assistant", words("answer"), stopReason: "stop")
    @host.copy_failure = IOError.new("no clipboard program: install wl-clipboard or xclip")

    assert run_line("/copy")
    assert_equal ["/copy failed: no clipboard program: install wl-clipboard or xclip", :error], @host.notices.last
  end

  # ledger: REQ-CMD-2 "실패한 명령의 이유를 화면에 표시"
  def test_a_command_that_fails_shows_the_reason_on_one_clean_line
    add("boom") { raise "the disk is\n\e[31mfull\e[0m" }

    assert run_line("/boom"), "the line of a failed command was sent as text"
    assert_equal ["/boom failed: the disk is full", :error], @host.notices.last
  end

  # ledger: REQ-CMD-2 "실행 중에 /new"
  def test_new_during_a_run_is_carried_out_and_not_sent_to_the_model
    assert run_line("/new", running: true)
    assert_equal [[:new_session]], @host.calls
    assert_empty @host.notices
  end

  def test_session_tells_what_the_session_holds
    said("user", words("q"))
    said("assistant", [{ "type" => "text", "text" => "a" }, { "type" => "toolCall", "id" => "c", "name" => "read",
                                                            "arguments" => {} }],
         usage: { "input" => 1000, "output" => 250, "cacheRead" => 3000, "cacheWrite" => 500,
                  "cost" => { "total" => 0.0126 } })
    said("toolResult", words("r"))
    @host.session.rename("이름")
    run_line("/session")

    assert_equal(<<~TEXT.chomp, @host.notices.last.first)
      Session Info

      Name: 이름
      File: In-memory
      ID: #{@host.session.id}

      Messages
      Total: 3
      User: 1
      Assistant: 1
      Tools: 1 calls, 1 results

      Tokens
      Input: 4,500
        Cached: 3,000 (66.7%)
        Uncached: 1,500 (500 written to cache)
      Output: 250
      Total: 4,750

      Cost
      Total: $0.013
    TEXT
  end

  # ledger: REQ-CMD-2 "/fork 뒤에도 원래 세션이 그대로임"
  def test_fork_makes_a_new_session_and_leaves_the_first_as_it_was
    Dir.mktmpdir("tlruby-fork") do |folder|
      path = write_records(File.join(folder, "one.jsonl"), head("one"),
                           spoken("u1", nil, "user", words("첫 질문")),
                           spoken("a1", "u1", "assistant", words("답"), stopReason: "stop"),
                           spoken("u2", "a1", "user", words("둘째 질문")),
                           spoken("a2", "u2", "assistant", words("또 답"), stopReason: "stop"))
      before = File.binread(path)
      @host.session = TLRuby::Session::Store.open(path, cwd: "/work", warnings: $stderr)

      assert run_line("/fork")
      assert_equal [[:open_forks]], @host.calls
      picker = TLRuby::TUI::Pickers.forks(TLRuby::Session::Branches.user_messages(@host.session.entries))

      assert_equal "둘째 질문", picker.selected.title
      fork, text = TLRuby::Session::Branches.fork(@host.session, picker.selected.value,
                                                  cwd: "/work", warnings: $stderr, folder: folder)

      assert_equal "둘째 질문", text
      assert_equal %w[u1 a1], fork.entries.map { |entry| entry.fetch("id") }
      fork.record(TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new("다르게")]))

      assert_equal before, File.binread(path), "the first session changed"
      assert_equal path, JSON.parse(File.foreach(fork.path).first).fetch("parentSession")
      assert_equal 4, File.readlines(fork.path).size
      fork.close
      @host.session.close
    end
  end
end
