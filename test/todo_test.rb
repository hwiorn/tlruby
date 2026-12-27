# frozen_string_literal: true

require "test_helper"
require "stringio"
require "tmpdir"
require "tlruby"
require "tlruby/todo"
require "tlruby/tools/todo"
require "tlruby/agent/todo_guard"
require "tlruby/tui/todo_panel"
require "tlruby/tui/todo_command"
require "support/timing"
require "support/fake_llm"
require "support/tui_session"
require "support/acp_app"

# One test per ledger case of REQ-TODO-1 to REQ-TODO-3 that needs no screen.
class TodoTest < Minitest::Test
  include Timing

  MODEL = "claude-opus-5-5"

  # What the /todo command needs of the screen.
  class Host
    attr_reader :notices, :opened, :todo_board

    def initialize(board)
      @todo_board = board
      @notices = []
    end

    def notice(text, kind = :note) = @notices << [text, kind]

    def open_todos(editor)
      @opened = editor
    end
  end

  def setup
    @session = TLRuby::Session::Store.memory(cwd: Dir.pwd)
    @board = TLRuby::Todo::Board.new
    @board.attach(@session)
    @pipeline = pipeline(@board)
    @guard = TLRuby::Agent::TodoGuard.new(@board)
    @calls = 0
  end

  # REQ-TODO-1: the model registers and updates the list.

  def test_an_empty_list_has_no_rows_and_is_saved_when_the_model_empties_it
    assert_empty rows(@board.list)
    write(item("a"), item("b"))
    result = write

    refute result.is_error
    assert_equal "The to-do list is empty now.\nRemoved while unfinished: #1 [pending] a, #2 [pending] b", text(result)
    assert_empty @board.list.items
    assert_empty rows(@board.list)
    assert_empty reopened(@session.branch).list.items
  end

  def test_a_write_with_two_items_in_progress_is_refused
    write(item("a", "in_progress"), item("b"))
    result = write(item("a", "in_progress", id: 1), item("b", "in_progress", id: 2))

    assert result.is_error
    assert_includes text(result), "Only one item can be in_progress, but #1 and #2 are."
    assert_equal %w[in_progress pending], @board.list.items.map(&:status)
  end

  # A model that numbers its new items itself is not sent back to try again.
  def test_an_item_with_a_text_and_a_number_no_item_has_is_a_new_item
    first = write(item("a", "in_progress", id: 1), item("b", id: 2))
    second = write(item("a", "completed", id: 1), item("b", id: 2), item("c", id: 7))

    refute first.is_error, text(first)
    refute second.is_error, text(second)
    assert_includes text(second), "Ids in list order: 1, 2, 3."
    assert_equal [%w[a completed], %w[b pending], %w[c pending]], states
  end

  def test_a_write_that_names_a_missing_item_is_refused_with_the_list
    write(item("a"), item("b"))
    result = write(item("a", id: 1), { "id" => 9, "status" => "completed" })

    assert result.is_error
    assert_includes text(result), "There is no item #9."
    assert_includes text(result), "#1 [pending] a\n#2 [pending] b"
    assert_equal %w[a b], @board.list.items.map(&:text)
  end

  def test_a_very_long_item_is_refused_with_the_limit
    result = write(item("x" * 201))

    assert result.is_error
    assert_includes text(result), "Item 1 is 201 characters long; the limit is 200."
    assert_empty @board.list.items
    refute write(item("x" * 200)).is_error
    error = assert_raises(TLRuby::Todo::Error) { @board.add("y" * 100_000) }
    assert_includes error.message, "the limit is 200"

    many = write(*Array.new(101) { |number| item("step #{number}") })
    assert many.is_error
    assert_includes text(many), "101 items; the limit is 100"
  end

  def test_korean_items_keep_their_text_and_fit_by_width
    long = "한글 항목의 화면 너비를 확인하는 아주 긴 설명" * 3
    write(item("테스트 작성", "in_progress"), item(long))

    assert_equal ["테스트 작성", long], @board.list.items.map(&:text)
    assert_equal ["테스트 작성", long], reopened(@session.branch).list.items.map(&:text)
    shown = rows(@board.list, width: 30)
    assert_includes shown.join("\n"), "테스트 작성"
    assert(shown.all? { |row| cells(row) <= 30 })
    assert_includes shown.last, "…"
  end

  def test_a_reopened_session_has_the_same_list
    ScreenFolder.make do |folder|
      session = TLRuby::Session::Store.create(folder, cwd: folder, warnings: StringIO.new)
      session.record(TLRuby::LLM::UserMessage.new(content: "do the three things"))
      written = Dir.children(folder)
      board = TLRuby::Todo::Board.new
      board.attach(session)
      board.write([item("a", "completed"), item("b", "in_progress")])
      board.add("c")
      session.close

      again = TLRuby::Session::Store.open(session.path, cwd: folder, warnings: StringIO.new)
      resumed = TLRuby::Todo::Board.new
      resumed.attach(again)

      assert_equal board.list.record, resumed.list.record
      assert_equal %w[c], resumed.list.news.map { |change| resumed.list.find(change.id).text }
      assert_equal ["a", "b", "c"], resumed.list.items.map(&:text)
      assert_equal written.sort, Dir.children(folder).sort, "the list made no file of its own"
    end
  end

  def test_a_branch_has_the_list_of_that_moment
    ScreenFolder.make do |folder|
      session = TLRuby::Session::Store.create(folder, cwd: folder, warnings: StringIO.new)
      session.record(TLRuby::LLM::UserMessage.new(content: "first"))
      board = TLRuby::Todo::Board.new
      board.attach(session)
      board.write([item("a")])
      earlier = session.entries.size
      board.write([item("a", "completed", id: 1), item("b")])

      branch = TLRuby::Session::Entry.branch(session.entries.take(earlier))
      board.restore(branch)
      assert_equal [["a", "pending"]], board.list.items.map { |one| [one.text, one.status] }

      board.restore(TLRuby::Session::Entry.branch(session.entries.take(1)))
      assert_empty board.list.items

      fork = TLRuby::Session::Store.fork(session.path, cwd: folder, warnings: StringIO.new)
      forked = TLRuby::Todo::Board.new
      forked.attach(fork)
      assert_equal [["a", "completed"], ["b", "pending"]], forked.list.items.map { |one| [one.text, one.status] }
    end
  end

  def test_the_panel_is_gone_when_every_item_is_finished
    write(item("a", "in_progress"), item("b"))
    refute_empty rows(@board.list)

    result = write(item("a", "completed", id: 1), item("b", "cancelled", id: 2))

    assert_includes text(result), "all items are finished"
    assert_empty rows(@board.list)
    assert_empty rows(@board.list, collapsed: true)
  end

  def test_the_list_works_in_a_session_that_is_not_saved
    ScreenFolder.make do |folder|
      Dir.chdir(folder) do
        session = TLRuby::Session::Store.memory(cwd: folder)
        board = TLRuby::Todo::Board.new
        board.attach(session)
        pipeline = pipeline(board)
        result = pipeline.call(call("items" => [item("a", "in_progress")]))

        assert_nil session.path
        refute result.is_error
        assert_equal %w[a], reopened(session.branch).list.items.map(&:text)
        assert_empty Dir.children(folder), "no file in the project"
      end
    end
  end

  def test_control_characters_are_removed_from_items
    nasty = "a\e[31mred\e[0m\nb\u0007\u202Eevil\t!"
    write(item(nasty))
    @board.add("\e]0;title\u0007plain\r\n")

    assert_equal ["ared b evil !", "plain"], @board.list.items.map(&:text)
    assert(write(item("\e[2J\u0000 \n")).is_error)

    forged = TLRuby::Session::Entry.custom("tlruby.todo", "items" => [
                                             { "id" => 1, "text" => nasty, "status" => "pending" },
                                             { "id" => "2", "text" => "bad id", "status" => "pending" },
                                             { "id" => 3, "text" => "bad status", "status" => "\e[2J" },
                                             "not an item"
                                           ], "news" => "nonsense", "nextId" => "x")
    board = TLRuby::Todo::Board.new
    board.restore([forged])
    assert_equal ["ared b evil !"], board.list.items.map(&:text)
    assert_empty board.list.news
    assert_equal 2, board.add("next").id
  end

  def test_a_frame_with_100_items_stays_under_8ms
    root = File.expand_path("..", __dir__)
    script = File.join(__dir__, "support", "todo_frames.rb")
    paths = $LOAD_PATH.map(&:to_s).reject { |path| path.start_with?(RbConfig::CONFIG["prefix"]) }
    options = paths.flat_map { |path| ["-I", path] }
    best = best_p95("whole screen with 100 Korean to-do items, 120x40 (CPU time)") do
      out, err, status = Open3.capture3(RbConfig.ruby, *options, script, chdir: root)
      assert_predicate status, :success?, err
      JSON.parse(out).fetch("times")
    end

    assert_operator best, :<=, 8.0
  end

  def test_the_panel_shows_what_is_left_and_the_item_in_progress
    write(item("read", "completed"), item("write", "in_progress"), item("test"), item("drop", "cancelled"))

    shown = rows(@board.list)

    assert_equal "To-do  2 left · 1/3 done", shown[0]
    assert_equal ["  ✓ read", "  ♦ write", "  ○ test", "  ✗ drop"], shown.drop(1)
    assert_equal ["To-do  2 left · 1/3 done · ♦ write"], rows(@board.list, collapsed: true)
  end

  # REQ-TODO-2: the user edits the list.

  def test_slash_todo_with_text_adds_an_item
    host, commands = command

    assert commands.dispatch("/todo   문서 고치기 ", running: false)

    assert_equal [["문서 고치기", "pending", :user]], @board.list.items.map { |one| [one.text, one.status, one.by] }
    assert_equal [["Added #1: 문서 고치기", :note]], host.notices
    assert_nil host.opened

    commands.dispatch("/todo #{'x' * 300}", running: true)
    assert_equal :error, host.notices.last[1]
    assert_includes host.notices.last[0], "the limit is 200"
    assert_equal 1, @board.list.items.size
  end

  def test_slash_todo_on_an_empty_list_says_so
    host, commands = command

    assert commands.dispatch("/todo", running: false)

    assert_equal [["The to-do list is empty. Add an item with /todo <text>.", :note]], host.notices
    assert_nil host.opened

    @board.add("a")
    commands.dispatch("/todo", running: false)
    assert_instance_of TLRuby::TUI::TodoEditor, host.opened
  end

  def test_a_change_made_while_the_model_works_survives_its_next_write
    write(item("a", "in_progress"), item("b"))
    @board.add("from the user")
    @board.remove(2)

    result = write(item("a", "completed", id: 1), item("b", "in_progress", id: 2))

    refute result.is_error
    assert_equal [["a", "completed"], ["from the user", "pending"]], states
    assert_includes text(result), "The user changed the list while you worked"
    assert_includes text(result), "added #3: from the user"
    assert_includes text(result), "removed #2: b"
    assert_includes text(result), "#3 [pending] from the user"
    assert_nil @board.news, "the result told the model"
  end

  def test_the_user_wins_when_both_changed_the_same_item
    write(item("a", "in_progress"), item("b"), item("c"))
    @board.edit(2, "b, as the user wants it")
    @board.mark(3, "in_progress")
    @board.move(3, -2)

    result = write(item("a", "in_progress", id: 1), item("b", "completed"), item("c", "pending", id: 3))

    refute result.is_error
    assert_equal [["c", "in_progress"], ["a", "pending"], ["b, as the user wants it", "completed"]], states
    assert_equal [3, 1, 2], @board.list.items.map(&:id)

    write(item("c", "completed", id: 3), item("a", "in_progress", id: 1), item("b again", "completed", id: 2))
    assert_equal ["c", "a", "b again"], @board.list.items.map(&:text), "once told, the model may change it"
  end

  def test_the_model_is_told_that_the_user_made_the_change
    write(item("a", "in_progress"), item("b"))
    assert_nil @board.news, "the model's own changes are no news to it"

    @board.edit(2, "b2")
    @board.mark(1, "completed")
    @board.add("c")
    notice = @board.news

    assert_kind_of TLRuby::LLM::UserMessage, notice
    assert_equal <<~TOLD.chomp, notice.content
      <todo-list>
      The user changed the to-do list:
      - rewrote #2: b2
      - set #1 to completed
      - added #3: c
      It is now:
      #1 [completed] a
      #2 [pending] b2
      #3 [pending] c
      Keep these changes in your next todo call.
      </todo-list>
    TOLD
    assert_equal({ "type" => "custom_message", "customType" => "tlruby.todo", "content" => notice.content,
                   "display" => true }, notice.entry)
    assert_nil @board.news, "told once"
    assert_nil reopened(@session.branch).news

    @session.append(notice.entry)
    context, = TLRuby::Session::Entry.context(@session.branch)
    assert_equal [notice.content], context.map(&:content), "Pi and tlruby read it back as a user message"
  end

  # REQ-TODO-3: the run goes on while items remain.

  def test_nothing_goes_on_when_no_item_is_left
    decision = @guard.after(reply("done"))
    assert_nil decision.message
    assert_equal :done, decision.verdict.kind

    write(item("a", "completed"))
    decision = @guard.after(reply("done"))
    assert_nil decision.message
    assert_equal :done, decision.verdict.kind
  end

  def test_nothing_goes_on_when_every_item_is_cancelled
    write(item("a", "cancelled"), item("b", "cancelled"))

    decision = @guard.after(reply("I dropped both."))

    assert_nil decision.message
    assert_equal :done, decision.verdict.kind
    assert_empty rows(@board.list)
  end

  def test_after_a_compaction_the_reminder_names_the_open_items
    session = compacted_session
    board = TLRuby::Todo::Board.new
    guard = TLRuby::Agent::TodoGuard.new(board)
    board.attach(session)
    guard.prompted
    board.write([item("read the code", "completed"), item("write it", "in_progress"), item("test it")])
    session.append(compaction(session))

    again = reopened(session.branch)
    assert_equal board.list.record, again.list.record
    context, = TLRuby::Session::Entry.context(session.branch)
    refute_includes context.map { |message| message.content.to_s }.join, "write it"
    decision = guard.after(reply("I have summarized what I did."))

    assert_equal :continue, decision.verdict.kind
    assert_includes decision.message.content, "#2 [in_progress] write it\n#3 [pending] test it"
    assert_equal "Open to-do items:\n- #2 [in_progress] write it\n- #3 [pending] test it", board.list.remaining
  end

  def test_a_failed_compaction_keeps_the_list
    session = compacted_session
    board = TLRuby::Todo::Board.new
    board.attach(session)
    board.write([item("a", "in_progress"), item("b")])
    failed = TLRuby::LLM::AssistantMessage.new(model: MODEL, stop_reason: "error")
    session.record(failed)
    session.omit_failed_reply

    assert_equal board.list.record, reopened(session.branch).list.record
    assert_equal "Open to-do items:\n- #1 [in_progress] a\n- #2 [pending] b", board.list.remaining
  end

  def test_two_stops_without_progress_end_as_blocked
    @guard.prompted
    write(item("a", "in_progress"), item("b"))
    assert_equal :continue, @guard.after(reply("I wrote the list.")).verdict.kind

    assert_equal :continue, @guard.after(reply("Looking at it.")).verdict.kind, "the first stop without progress"
    decision = @guard.after(reply("Still looking."))

    assert_equal :blocked, decision.verdict.kind
    assert_nil decision.message
    assert_includes decision.verdict.reason, "stopped 2 times without progress; still open: #1 a, #2 b"
    assert @guard.blocked
    @guard.prompted
    refute @guard.blocked
  end

  def test_an_interrupted_run_is_not_pushed
    @guard.prompted
    write(item("a", "in_progress"))

    [@guard.after(reply("stopping"), cancelled: true), @guard.after(reply("", stop_reason: "aborted"))].each do |told|
      assert_equal :cancelled, told.verdict.kind
      assert_nil told.message
    end
  end

  def test_a_question_to_the_user_is_not_pushed
    @guard.prompted
    write(item("a", "in_progress"))
    asking = ["Which database should I use?", "**Should I delete it?**",
              "Two ways are possible:\n\n- keep it\n- drop it\n\nLet me know which you prefer.",
              "Which one do you want?\n\n1. SQLite\n2. Postgres", "Please confirm before I push.",
              "어느 쪽으로 할까요?", "설정 파일의 위치를 알려 주세요.", "진행해도 될까요."]
    asking.each do |said|
      decision = @guard.after(reply(said))
      assert_nil decision.message, said
      assert_equal :done, decision.verdict.kind
      assert_includes decision.verdict.reason, "asked", said
    end

    refute @guard.asked?(reply("Done with the parser. The URL is /a?b=1 and `x ? y : z` stays."))
    refute @guard.asked?(reply("```ruby\nputs \"why?\"\n```\nThe script is written."))

    @guard.prompted
    write(item("a", "completed", id: 1), item("b", "in_progress"))
    @guard.observe([called("bash", { "command" => "rm -r x" }, output: "Not run: the user did not approve it.",
                                                               error: true)])
    decision = @guard.after(reply("I will leave the folder."))
    assert_nil decision.message, "the user said no to a call"
  end

  def test_a_reached_token_limit_is_not_pushed
    @guard.prompted
    write(item("a", "in_progress"))
    controller = TLRuby::Agent::Controller.new(limits: TLRuby::Agent::Limits.new(tokens: 10))
    used = TLRuby::LLM::Usage.new
    used.input = 20
    spent = TLRuby::Usage::Tally.new
    spent.add(used)

    decision = @guard.after(reply("more to do"), refused: controller.admit(spent: spent, seconds: 0.0))

    assert_equal :limit, decision.verdict.kind
    assert_includes decision.verdict.reason, "token limit of 10 reached"
    assert_nil decision.message
    assert_nil @guard.after(reply("cut off", stop_reason: "length")).message
  end

  def test_changing_the_list_keeps_the_start_of_the_request
    prefix = TLRuby::LLM::PrefixGuard.new
    sent = [{ role: "user", content: "do it" }]

    assert_nil prefix.sent(payload(sent.dup))
    write(item("a", "in_progress"), item("b"))
    sent += [{ role: "assistant", content: "ok" }]
    assert_nil prefix.sent(payload(sent.dup))
    @board.add("c")
    sent += [{ role: "user", content: @board.news.content }]
    assert_nil prefix.sent(payload(sent.dup)), "the change is at the end"
    @guard.prompted
    write(item("a", "completed", id: 1), item("b", "in_progress", id: 2))
    sent += [{ role: "user", content: @guard.after(reply("so far")).message.content }]
    assert_nil prefix.sent(payload(sent.dup))
  end

  def test_going_on_comes_with_the_reason_to_show
    @guard.prompted
    write(item("a", "in_progress"), item("b"))

    decision = @guard.after(reply("I made a start."))

    assert_equal :continue, decision.verdict.kind
    assert_equal "going on: 2 to-do items are open", decision.verdict.reason
    assert_equal <<~TOLD.chomp, decision.message.content
      <todo-list>
      The to-do list is not finished. Open items:
      #1 [in_progress] a
      #2 [pending] b
      Go on with them and keep the list up to date with the todo tool. Mark an item you will not do as cancelled.
      If you cannot go on without the user, ask and stop.
      </todo-list>
    TOLD
  end

  private

  def pipeline(board)
    kernel = TLRuby::Kernel.new
    kernel.load(TLRuby::Tools::Pipeline::Plugin.new)
    kernel.load(TLRuby::Tools::Todo::Plugin.new(board: board))
    kernel.service("tools")
  end

  def call(arguments) = TLRuby::LLM::ToolCall.new(id: "t#{@calls += 1}", name: "todo", arguments: arguments)

  def item(text, status = "pending", id: nil) = { "id" => id, "text" => text, "status" => status }.compact

  def write(*items) = @pipeline.call(call("items" => items))

  def text(result) = result.content.map(&:text).join

  def states = @board.list.items.map { |one| [one.text, one.status] }

  def reopened(branch)
    board = TLRuby::Todo::Board.new
    board.restore(branch)
    board
  end

  def rows(list, width: 80, room: 12, collapsed: false)
    TLRuby::TUI::TodoPanel.rows(list, width: width, room: room, collapsed: collapsed)
                          .map { |runs| runs.map(&:first).join }
  end

  def cells(row) = TLRuby::TUI::Cells.sum(row.grapheme_clusters)

  def command
    host = Host.new(@board)
    commands = TLRuby::TUI::Commands.new { |line, kind| host.notice(line, kind) }
    TLRuby::TUI::TodoCommand.register(commands, host)
    [host, commands]
  end

  def reply(said, stop_reason: "stop")
    TLRuby::LLM::AssistantMessage.new(model: MODEL, content: [TLRuby::LLM::Text.new(said)], stop_reason: stop_reason)
  end

  def called(name, arguments, output: "ok", error: false)
    TLRuby::Agent::Turn::Call.new(name: name, arguments: arguments, output: output, error: error)
  end

  def payload(messages)
    tools = @pipeline.tools.map do |tool|
      { name: tool.name, description: tool.description, input_schema: tool.parameters }
    end
    { model: MODEL, system: "You are a coding agent.", tools: tools, messages: messages }
  end

  def compacted_session
    session = TLRuby::Session::Store.memory(cwd: Dir.pwd)
    session.record(TLRuby::LLM::UserMessage.new(content: "old request"))
    session
  end

  def compaction(session)
    { "type" => "compaction", "summary" => "Earlier work.", "firstKeptEntryId" => session.leaf_id,
      "tokensBefore" => 1000 }
  end
end

# The to-do list in the running program, against the fake server.
class TodoWiringTest < Minitest::Test
  include TUISession

  TWO = [{ text: "write the parser", status: "in_progress" }, { text: "write its test", status: "pending" }].freeze
  WINDOW = { "providers" => { "anthropic" => { "modelOverrides" => {
    "claude-opus-5-5" => { "contextWindow" => 40_000 }
  } } } }.freeze

  def writes(items, tokens: 12)
    FakeLLM.reply([FakeLLM.message_start({ input_tokens: tokens, output_tokens: 1 }),
                   *FakeLLM.tool_block(0, "toolu_1", "todo", { items: items }), *FakeLLM.message_end("tool_use")])
  end

  def in_home(settings = nil, models: nil)
    ScreenFolder.make do |home|
      agent = File.join(home, ".tlruby/agent")
      FileUtils.mkdir_p(agent)
      File.write(File.join(agent, "settings.json"), JSON.generate(settings)) if settings
      File.write(File.join(agent, "models.json"), JSON.generate(models)) if models
      yield home, File.join(home, "project").tap { |folder| FileUtils.mkdir_p(folder) }
    end
  end

  def print_run(replies, *args, home:, project:)
    FakeLLM.run(*replies) do |url, server|
      out, err, status = FakeLLM.tlruby(url, *args, home: home, chdir: project)
      yield out, err, status.exitstatus, server
    end
  end

  def records(home)
    File.readlines(Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].first).map { |line| JSON.parse(line) }
  end

  def offered(request) = request.json.fetch("tools", []).map { |tool| tool["name"] }

  def told(request) = JSON.generate(request.json.fetch("messages"))

  def assert_told(request, words)
    assert told(request).include?(words), "the request does not say #{words.inspect}"
  end

  def test_the_model_is_offered_the_to_do_list_and_no_file_is_made_in_the_project
    in_home do |home, project|
      finished = [{ text: "one", status: "completed" }]
      print_run([writes(finished), says("done")], "-p", "work", home: home, project: project) do |out, err, status, server|
        assert_includes offered(server.requests.first), "todo", "the to-do list is missing: #{err}"
        assert_equal ["done\n", 0], [out, status], err
        assert_empty Dir.children(project)
        assert(records(home).any? { |one| one["customType"] == "tlruby.todo" })
      end
    end
  end

  # allium:todo-request-efficiency
  def test_open_items_keep_the_run_going_until_it_stands_still
    in_home do |home, project|
      replies = [writes(TWO), says("stopping"), says("stopping again"), says("still stopping"), says("never")]
      print_run(replies, "-p", "work", home: home, project: project) do |_out, err, status, server|
        assert_equal [4, 1], [server.requests.size, status], err
        assert_includes err, "going on: 2 to-do items are open"
        assert_includes err, "the to-do list is stuck"
        assert_told server.requests[2], "The to-do list is not finished"
        assert_equal(1, server.requests.map { |request| JSON.generate(request.json.values_at("system", "tools")) }.uniq.size)
      end
    end
  end

  def test_the_setting_todo_continue_off_ends_with_the_first_stop
    in_home({ "todo" => { "continue" => false } }) do |home, project|
      print_run([writes(TWO), says("stopping")], "-p", "work", home: home, project: project) do |out, err, status, server|
        assert_equal [2, "stopping\n", 0], [server.requests.size, out, status], err
        assert_includes offered(server.requests.first), "todo"
      end
    end
  end

  def test_the_setting_todo_tool_off_takes_the_tool_away
    in_home({ "todo" => { "tool" => false } }) do |home, project|
      print_run([says("hello")], "-p", "work", home: home, project: project) do |_out, err, status, server|
        assert_equal [%w[read bash edit write ask timer subagent ptc], 0], [offered(server.requests.first), status], err
      end
    end
  end

  def test_a_summary_made_by_the_program_holds_the_open_items_and_the_run_goes_on
    in_home({ "compaction" => { "keepRecentTokens" => 5 } }, models: WINDOW) do |home, project|
      replies = [writes(TWO, tokens: 37_000), says("a summary without the items"),
                 writes(TWO.map { |item| item.merge(status: "completed") }), says("all done")]
      print_run(replies, "-p", "work #{"word " * 2_000}", home: home, project: project) do |_out, err, _status, server|
        summary = records(home).find { |one| one["type"] == "compaction" }

        refute_nil summary, "no summary was made: #{err[0, 500]}"
        assert_includes summary["summary"], "<open-todos>"
        assert_includes summary["summary"], "write its test"
        assert_told server.requests[1], "Open to-do items"
      end
    end
  end

  def test_a_summary_that_failed_leaves_the_list
    in_home({ "compaction" => { "keepRecentTokens" => 5 } }, models: WINDOW) do |home, project|
      refused = FakeLLM.raw('{"type":"error","error":{"message":"refused"}}', status: 400)
      replies = [writes(TWO, tokens: 37_000), refused, says("Shall I go on?")]
      print_run(replies, "-p", "work #{"word " * 2_000}", home: home, project: project) do |_out, err, _status, _server|
        assert_includes err, "Auto-compaction failed"
        saved = records(home).reverse.find { |one| one["customType"] == "tlruby.todo" }
        assert_equal(["write the parser", "write its test"], saved.dig("data", "items").map { |item| item["text"] })
      end
    end
  end

  def test_an_editor_gets_the_list_as_its_plan
    in_home do |home, project|
      FakeLLM.run(writes(TWO), says("Shall I go on?")) do |url, server|
        app = ACPApp.new(url, home)
        begin
          app.call("initialize", { protocolVersion: 1 })
          session = app.new_session(project)
          app.response_to(app.prompt(session, "work"))
          plan = app.updates(session).reverse.find { |update| update["sessionUpdate"] == "plan" }

          refute_nil plan, "no plan was sent: #{app.errors}"
          assert_equal [["write the parser", "in_progress"], ["write its test", "pending"]],
                       plan["entries"].map { |entry| entry.values_at("content", "status") }
          assert_equal 2, server.requests.size
          assert_empty app.violations
        ensure
          app.close
        end
      end
    end
  end

  def test_the_panel_shows_the_list_above_the_input_box_and_folds
    in_home do |home, project|
      with_screen(writes(TWO), says("Shall I go on?"), home: home, project: project, rows: 40) do |screen, _server, _|
        ready(screen)
        ask(screen, "work")
        screen.wait_for("To-do  2 left · 0/2 done")
        screen.wait_for("write its test")
        screen.type("\et")
        screen.wait_gone("write its test")

        assert_includes screen.text, "To-do  2 left"
        assert_includes screen.text, "write the parser"
      end
    end
  end

  def test_the_user_adds_and_edits_items_and_the_model_is_told
    in_home do |home, project|
      with_screen(says("noted"), home: home, project: project, rows: 40) do |screen, server, _|
        ready(screen)
        ask(screen, "/todo")
        screen.wait_for("The to-do list is empty")
        ask(screen, "/todo buy milk")
        screen.wait_for("Added #1: buy milk")
        ask(screen, "/todo")
        screen.wait_for("space status · a add")
        screen.type("a")
        screen.wait_for("New item")
        screen.type("feed the cat")
        screen.key(:enter)
        screen.wait_for("○ feed the cat")
        screen.type("e")
        screen.wait_for("Edit #1")
        screen.key(:esc)
        screen.wait_for("space status · a add")
        screen.type(" ")
        screen.wait_for("♦ buy milk")
        screen.key(:esc)
        screen.wait_gone("space status · a add")
        ask(screen, "go")
        answered(screen, "noted")

        assert_told server.requests.first, "The user changed the to-do list"
        assert_told server.requests.first, "feed the cat"
        assert_includes screen.text, "To-do: the model was told of your changes"
        refute_includes screen.text, "<todo-list>"
      end
    end
  end

  def test_a_reopened_and_a_rewound_session_have_the_list_of_that_moment
    in_home do |home, project|
      one = [{ text: "first item", status: "pending" }]
      two = [{ id: 1, text: "first item", status: "pending" }, { text: "second item", status: "pending" }]
      replies = [writes(one), says("Shall I go on?"), writes(two), says("Shall I go on?")]
      with_screen(*replies, home: home, project: project, rows: 40) do |screen, _server, _|
        ready(screen)
        ask(screen, "alpha")
        screen.wait_for("1 left · 0/1 done")
        screen.wait_until("the first answer never came") { screen.text.scan("Shall I go on?").size == 1 }
        ask(screen, "beta")
        screen.wait_for("2 left · 0/2 done")
        screen.wait_until("the second answer never came") { screen.text.scan("Shall I go on?").size == 2 }
      end
      with_screen(says("unused"), args: ["--continue"], home: home, project: project, rows: 40) do |screen, _, _|
        ready(screen)
        screen.wait_for("2 left · 0/2 done")
        ask(screen, "/rewind")
        screen.wait_for("Rewind to before a message")
        screen.key(:enter)
        screen.wait_for("1 left · 0/1 done")

        refute_includes screen.text, "second item"
      end
    end
  end

  # REQ-FOLLOW-10: a to-do update goes with independent work, and no result is lost.

  def prompt_of(request)
    Array(request.json.fetch("system")).map { |block| block.is_a?(Hash) ? block.fetch("text") : block }.join
  end

  def todo_rules(request)
    prompt_of(request)[%r{<rules>\n(.*?)\n</rules>}m, 1].to_s.lines.grep(/to-?do/i).join
  end

  def assert_pairing_advice(request)
    advice = todo_rules(request)
    [/same (reply|response|turn)/i, /\bindependent\b/i, /progress/i, /permitted|allowed|approved/i,
     /complete/i, /final|last/i, /question/i, /pause|wait/i, /\bdepend(s|ing|ency|encies)?\b/i].each do |said|
      assert_match said, advice, "the default rules do not say when a to-do update goes with other work"
    end
  end

  # allium:todo-request-efficiency
  def test_the_default_prompt_pairs_a_todo_update_only_with_independent_work
    default = nil
    in_home do |home, project|
      print_run([says("hello")], "-p", "work", home: home, project: project) do |_out, err, status, server|
        assert_equal 0, status, err
        default = server.requests.first
        assert_empty %w[todo read] - offered(default)
        assert_includes todo_rules(default), "not for small requests"
      end
    end
    in_home({ "todo" => { "tool" => false } }) do |home, project|
      print_run([says("hello")], "-p", "work", home: home, project: project) do |_out, err, status, server|
        assert_equal 0, status, err
        refute_includes offered(server.requests.first), "todo"
        assert_empty todo_rules(server.requests.first)
      end
    end
    in_home do |home, project|
      print_run([says("hello")], "-p", "--system-prompt", "Only this prompt.", "work",
                home: home, project: project) do |_out, err, status, server|
        assert_equal 0, status, err
        request = server.requests.first
        assert_includes prompt_of(request), "Only this prompt."
        assert_includes offered(request), "todo"
        assert_empty todo_rules(request)
      end
    end
    assert_pairing_advice default
  end

  def calls_and_results(request)
    blocks = request.json.fetch("messages").flat_map do |message|
      Array(message["content"]).grep(Hash).map { |block| block.merge("role" => message["role"]) }
    end
    [blocks.select { |block| block["type"] == "tool_use" },
     blocks.select { |block| block["type"] == "tool_result" }]
  end

  def todo_only_replies(request)
    request.json.fetch("messages").count do |message|
      names = Array(message["content"]).grep(Hash).filter_map { |block| block["name"] if block["type"] == "tool_use" }
      message["role"] == "assistant" && !names.empty? && names.all?("todo")
    end
  end

  def saved_states(home)
    saved = records(home).reverse.find { |record| record["customType"] == "tlruby.todo" }
    saved.fetch("data").fetch("items").map { |one| one.values_at("text", "status") }
  end

  def traced(replies)
    in_home do |home, project|
      File.write(File.join(project, "notes.txt"), "the parser reads one line\n")
      print_run(replies, "-p", "work", home: home, project: project) do |out, err, status, server|
        assert_equal 0, status, err
        calls, results = calls_and_results(server.requests.last)
        read = results.find { |result| result["tool_use_id"] == "toolu_read" }
        return { out: out, requests: server.requests.size, calls: calls.map { |call| call["id"] },
                 results: results.map { |result| result["tool_use_id"] }, read: read.values_at("content", "is_error"),
                 states: saved_states(home), todo_only: todo_only_replies(server.requests.last),
                 prefixes: server.requests.map { |request| JSON.generate(request.json.values_at("system", "tools")) }.uniq.size }
      end
    end
  end

  # allium:todo-request-efficiency
  def test_paired_and_separate_todo_traces_preserve_results_and_count_transport_requests
    finished = TWO.each_with_index.map { |one, index| one.merge(id: index + 1, status: "completed") }
    start = ["toolu_start", "todo", { items: TWO }]
    read = ["toolu_read", "read", { path: "notes.txt" }]
    final = FakeLLM.reply(FakeLLM.tool_events(["toolu_final", "todo", { items: finished }]))
    split = traced([FakeLLM.reply(FakeLLM.tool_events(start)), FakeLLM.reply(FakeLLM.tool_events(read)),
                    final, says("done")])
    paired = traced([FakeLLM.reply(FakeLLM.tool_events(start, read)), final, says("done")])

    assert_equal [4, 3], [split[:requests], paired[:requests]]
    assert_equal [2, 1], [split[:todo_only], paired[:todo_only]]
    [split, paired].each do |trace|
      assert_equal %w[toolu_start toolu_read toolu_final], trace[:calls]
      assert_equal %w[toolu_start toolu_read toolu_final], trace[:results]
      assert_equal 1, trace[:prefixes]
      assert_equal TWO.map { |one| [one[:text], "completed"] }, trace[:states]
    end
    assert_includes JSON.generate(split[:read]), "the parser reads one line"
    assert_equal split[:read], paired[:read]
    assert_equal ["done\n", "done\n"], [split[:out], paired[:out]]
  end

  # allium:todo-request-efficiency
  def test_a_failed_companion_result_is_not_hidden_by_a_todo_update
    paired = FakeLLM.reply(FakeLLM.tool_events(["toolu_start", "todo", { items: TWO }],
                                               ["toolu_read", "read", { path: "missing.txt" }]))
    in_home do |home, project|
      print_run([paired, says("Which file should I read?")], "-p", "work",
                home: home, project: project) do |_out, err, status, server|
        assert_equal [2, 0], [server.requests.size, status], err
        _, results = calls_and_results(server.requests.last)
        assert_equal %w[toolu_start toolu_read], results.map { |result| result["tool_use_id"] }
        assert_equal [false, true], results.map { |result| result["is_error"] == true }
        assert_includes JSON.generate(results.last["content"]), "missing.txt"
        assert_equal TWO.map { |one| one.values_at(:text, :status) }, saved_states(home)
      end
    end
  end

  # allium:todo-request-efficiency
  def test_a_pause_question_or_refusal_does_not_trigger_an_extra_todo_turn
    paused = FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "todo", { items: TWO, paused: "the user said to wait" }]))
    asked = []
    { paused => "Waiting.", writes(TWO) => "Which parser do you mean?" }.each do |listed, said|
      in_home do |home, project|
        print_run([listed, says(said), says("never")], "-p", "work",
                  home: home, project: project) do |_out, err, _status, server|
          asked << server.requests.first
          assert_equal 2, server.requests.size, err
        end
      end
    end

    board = TLRuby::Todo::Board.new
    board.attach(TLRuby::Session::Store.memory(cwd: Dir.pwd))
    guard = TLRuby::Agent::TodoGuard.new(board)
    guard.prompted
    board.write(TWO.map { |one| one.transform_keys(&:to_s) })
    stopped = TLRuby::LLM::AssistantMessage.new(model: "claude-opus-5-5", stop_reason: "stop",
                                                content: [TLRuby::LLM::Text.new("I will leave it.")])
    assert_equal :continue, guard.after(stopped).verdict.kind, "open items alone are pushed"

    guard.prompted
    board.write([{ "text" => "remove the folder", "status" => "in_progress" }])
    guard.observe([TLRuby::Agent::Turn::Call.new(name: "bash", arguments: { "command" => "rm -r x" },
                                                 output: "Not run: the user did not approve it.", error: true)])
    assert_nil guard.after(stopped).message, "the user said no to a call"
    asked.each { |request| assert_pairing_advice request }
  end
end
