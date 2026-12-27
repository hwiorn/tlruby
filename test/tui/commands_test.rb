# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "support/clocked_app"
require "support/fake_host"
require "support/session_records"
require "support/timing"
require "support/tui_session"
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

    assert_equal %w[model tree thinking export copy name usage status skills hooks mcp theme fork rewind new compact resume
                    tasks bug goal loop quit],
                 listed, "the command list did not open"
    assert_includes @completion.picker.rows.first.map(&:first).join, "<provider/model> — Choose the model"
  end

  def test_mcp_is_protected_and_handles_both_forms_during_a_run
    assert run_line("/mcp")
    assert run_line("/mcp reconnect alpha", running: true)
    assert_equal [[:open_mcp, ""], [:open_mcp, "reconnect alpha"]], @host.calls
    refute @commands.open?("mcp", replaces: true)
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
    assert_equal "  (1/22)", rows.last
    assert_equal :handled, key("tui.select.up")
    assert_includes @completion.picker.rows.map { |row| row.map(&:first).join }.join("\n"), "→ quit"
    assert_equal :handled, key("tui.select.pageUp")
    assert_equal "resume", @completion.picker.selected.value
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

  def test_one_enter_sends_a_value_that_is_typed_in_full
    ["/thinking low", "/tlruby:thinking low", "/theme dark", "/model anthropic/claude-sonnet-5-6"].each do |line|
      @editor.replace("")
      type(line)

      refute_nil @completion.picker, line
      assert_equal :submit, key("tui.select.confirm"), line
      assert_equal line, @editor.text
      assert_nil @completion.picker
    end
  end

  def test_a_value_typed_in_part_is_completed_by_the_first_enter
    type("/thinking lo")

    assert_equal :handled, key("tui.select.confirm")
    assert_equal "/thinking low", @editor.text
  end

  def test_the_value_typed_in_full_is_chosen_though_another_is_listed_first
    items = %w[abc-long abc].map { |one| TLRuby::TUI::Picker::Item.new(value: one, title: one) }
    add("zzpick", completions: ->(_typed) { items }) { |_word| }
    type("/zzpick abc")

    assert_equal "abc", @completion.picker.selected.value
    assert_equal :submit, key("tui.select.confirm")
    assert_equal "/zzpick abc", @editor.text

    @completion.update(@editor)
    key("tui.select.up")

    assert_equal :handled, key("tui.select.confirm"), "another value is chosen than the one typed"
    assert_equal "/zzpick abc-long", @editor.text
  end

  def test_enter_within_a_longer_value_does_not_send_it
    type("/thinking lowest")
    3.times { @editor.perform("tui.editor.cursorLeft") }
    @completion.update(@editor)

    assert_equal :handled, key("tui.select.confirm")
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
    assert_raises(ArgumentError) { add("tasks", replaces: true) }
    assert run_line("/tasks", running: true)
    assert_equal [:open_tasks], @host.calls.last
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
    %w[/resume /new /fork /tree /rewind /quit /thinking /model].each { |line| assert run_line(line), line }
    run_line("/compact")
    run_line("/compact keep the file names")

    assert_equal [[:open_sessions], [:new_session], [:open_forks], [:open_branches], [:open_rewind], [:quit],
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
    assert_empty @host.notices, "how it went is said when the clipboard has answered"
  end

  # ledger: REQ-CMD-2 "답변이 없을 때 /copy"
  def test_copy_without_an_answer_says_so
    said("user", words("q"))
    run_line("/copy")

    assert_empty @host.calls
    assert_equal ["No agent messages to copy yet.", :error], @host.notices.last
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

  # ledger: REQ-CMD-2 "/fork 뒤에도 원래 세션이 그대로임"
  def test_fork_makes_a_new_session_and_leaves_the_first_as_it_was
    ScreenFolder.make do |folder|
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

class UsageStatusTest < Minitest::Test
  include CommandScene
  include SessionRecords
  include TUISession

  def reply(model, provider: "anthropic", cost: 0, **tokens)
    usage = { "input" => 0, "output" => 0, "cacheRead" => 0, "cacheWrite" => 0 }
            .merge(tokens.transform_keys(&:to_s)).merge("cost" => { "total" => cost })
    @host.session.append({ "type" => "message",
                           "message" => { "role" => "assistant", "content" => words("answer"), "provider" => provider,
                                          "model" => model, "stopReason" => "stop", "usage" => usage } })
  end

  # The lines of the window +line+ opens, which says nothing in the conversation.
  def shown_by(line, running: false)
    assert run_line(line, running: running), "#{line} was sent to the model"
    assert_empty @host.calls, "#{line} asked the program to do something"
    assert_empty @host.notices, "#{line} left something in the conversation"
    @host.popups.last.fetch(1).lines(chomp: true)
  end

  # ledger: REQ-CMD-3 "아직 답변이 없는 세션의 /usage"
  def test_usage_before_any_reply_says_that_nothing_is_used_yet
    assert_equal ["Usage of this session", "No tokens used yet.",
                  "Context: not counted before a reply, window 1,000,000 tokens"], shown_by("/usage")
  end

  # ledger: REQ-CMD-3 "모델을 바꿔 쓴 세션의 /usage"
  def test_usage_counts_each_model_and_the_whole_session
    reply("claude-opus-5-5", input: 1000, output: 200, cacheRead: 3000, cacheWrite: 500, cost: 0.0125)
    reply("gpt-6.2-sol", provider: "openai", input: 10, output: 5, cost: 0.25)
    reply("claude-opus-5-5", input: 2000, output: 100, cost: 0.01)

    assert_equal ["Usage of this session",
                  "anthropic/claude-opus-5-5: input 3,000 · output 300 · cache read 3,000 · cache write 500 · $0.022",
                  "openai/gpt-6.2-sol: input 10 · output 5 · cache read 0 · cache write 0 · $0.250",
                  "Total: input 3,010 · output 305 · cache read 3,000 · cache write 500 · $0.272",
                  "Context: 2,100 tokens (0.2%), window 1,000,000 tokens"], shown_by("/usage")
  end

  # ledger: REQ-CMD-3 "가격을 모르는 모델의 /usage"
  def test_usage_says_that_a_price_is_unknown_rather_than_nothing
    reply("local-unpriced", provider: "openai", input: 100, output: 50)

    shown = shown_by("/usage")

    assert_equal "openai/local-unpriced: input 100 · output 50 · cache read 0 · cache write 0 · cost unknown", shown[1]
    assert_equal "Total: input 100 · output 50 · cache read 0 · cache write 0 · cost unknown", shown[2]
    refute_includes shown.join, "$"

    reply("claude-opus-5-5", input: 10, cost: 0.5)
    reply("local-free", provider: "openai", input: 7)
    shown = shown_by("/usage")

    assert_includes shown, "openai/local-free: input 7 · output 0 · cache read 0 · cache write 0 · $0.000"
    assert_includes shown,
                    "Total: input 117 · output 50 · cache read 0 · cache write 0 · $0.500 and an unknown cost"
  end

  # ledger: REQ-CMD-3 "실행 중에 /usage"
  def test_usage_during_a_run_answers_at_once_and_sends_nothing
    reply("claude-opus-5-5", input: 10, output: 2, cost: 0.001)

    assert_includes shown_by("/usage", running: true).last, "Context: 12 tokens"
  end

  # ledger: REQ-CMD-3 "사용 한도로 기다리는 중이면 풀리는 시각을 함께 표시한다"
  def test_usage_while_a_limit_is_waited_out_says_when_it_lifts
    @host.limit_notice = "Usage limit reached. Resumes at 14:00 (in 59m)"

    assert_equal "Usage limit reached. Resumes at 14:00 (in 59m)", shown_by("/usage", running: true).last
  end

  # ledger: REQ-CMD-3 "사용 한도로 기다리는 중이면 풀리는 시각을 함께 표시한다"
  def test_usage_while_a_limit_is_waited_out_says_when_it_lifts
    @host.limit_notice = "Usage limit reached. Resumes at 14:00 (in 59m)"

    assert_equal "Usage limit reached. Resumes at 14:00 (in 59m)", shown_by("/usage", running: true).last
  end

  # ledger: REQ-CMD-3 "/rewind 뒤의 /usage가 되돌리기 전 비용도 센다"
  def test_usage_counts_what_a_rewind_left_behind
    @host.session.append({ "type" => "message", "message" => { "role" => "user", "content" => words("q") } })
    asked = @host.session.entries.last
    reply("claude-opus-5-5", input: 100, output: 10, cost: 0.1)
    @host.session.move_to(asked.fetch("parentId"))
    reply("claude-opus-5-5", input: 7, output: 3, cost: 0.02)

    shown = shown_by("/usage")

    assert_equal "Total: input 107 · output 13 · cache read 0 · cache write 0 · $0.120", shown[2]
    assert_equal "Context: 10 tokens (0.0%), window 1,000,000 tokens", shown[3]
  end

  # ledger: REQ-CMD-3 "문맥 크기를 모르는 모델"
  def test_usage_says_that_the_window_of_a_model_is_unknown
    @host.about = @host.about.with(context_window: nil)
    reply("claude-opus-5-5", input: 10, output: 2, cost: 0.001)

    assert_equal "Context: 12 tokens, window size unknown", shown_by("/usage").last
  end

  # ledger: REQ-CMD-3 "저장하지 않는 세션의 /status"
  def test_status_of_a_session_that_is_not_saved_says_so
    assert_equal ["tlruby #{TLRuby::VERSION}", "Provider: anthropic", "Model: claude-opus-5-5", "Thinking: high",
                  "API key: ANTHROPIC_API_KEY", "Folder: /work", "Theme: system (dark, from COLORFGBG)",
                  "Session name: none", "Session id: #{@host.session.id}", "Session file: not saved",
                  "Context files: /work/AGENTS.md"], shown_by("/status")
  end

  # ledger: REQ-CMD-3 "이름이 있는 세션의 /status"
  def test_status_of_a_named_session_gives_its_name_and_file
    ScreenFolder.make do |folder|
      path = write_records(File.join(folder, "one.jsonl"), head("one"), spoken("u1", nil, "user", words("q")))
      @host.session = TLRuby::Session::Store.open(path, cwd: "/work", warnings: $stderr)
      @host.session.rename("정리\e[31m 작업")
      @host.about = @host.about.with(instructions: nil)

      shown = shown_by("/status", running: true)

      assert_equal ["Session name: 정리 작업", "Session id: one", "Session file: #{path}", "Context files: none"],
                   shown.last(4)
      @host.session.close
    end
  end

  # ledger: REQ-CMD-3 "API 키는 읽은 곳만 보이고 값은 보이지 않는다"
  def test_status_in_the_program_names_where_the_key_came_from_and_never_the_key
    key = "sk-test-do-not-show"
    with_screen(env: { "ANTHROPIC_API_KEY" => key }) do |screen, server|
      ready(screen)
      ask(screen, "/status")
      screen.wait_until("the status never appeared") { screen.text.include?("Session id:") }

      assert_includes screen.text, "API key: ANTHROPIC_API_KEY"
      refute_includes screen.output, key
      assert_empty server.requests, "/status was sent to the model"
    end
  end
end

# /copy and the copy key as the program wires them, with a clipboard program or
# without one.
class CopyCommandTest < Minitest::Test
  include TUISession

  def copied_after_an_answer(env)
    with_screen(says("the last answer"), env: env) do |screen|
      ready(screen)
      ask(screen, "say something")
      answered(screen, "the last answer")
      ask(screen, "/copy")
      yield screen
    end
  end

  def test_copy_puts_the_last_answer_on_the_clipboard_and_says_so
    with_clipboard("cat > 'TAKEN'") do |env, taken|
      copied_after_an_answer(env) do |screen|
        screen.wait_for("Copied last agent message to clipboard")

        assert_equal "the last answer", File.read(taken)
      end
    end
  end

  # ledger: REQ-CMD-2 "클립보드 프로그램이 없으면 이유를 알림"
  def test_copy_without_a_clipboard_program_says_why
    copied_after_an_answer(NO_CLIPBOARD) do |screen|
      screen.wait_for("No clipboard program was found")
    end
  end

  def test_copy_says_why_the_clipboard_program_failed
    with_clipboard("exit 1") do |env, _taken|
      copied_after_an_answer(env) do |screen|
        screen.wait_for("Clipboard unavailable:")

        refute_includes screen.text, "Copied last agent message"
      end
    end
  end
end
