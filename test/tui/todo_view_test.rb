# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/todo"
require "tlruby/tools/todo"
require "tlruby/agent/todo_guard"
require "tlruby/tui/todo_panel"
require "tlruby/tui/todo_command"

# The tool's shapes, the guard's bounds, the panel's cutting and the list the
# user edits.
class TodoViewTest < Minitest::Test
  def setup
    @board = TLRuby::Todo::Board.new
    @guard = TLRuby::Agent::TodoGuard.new(@board)
    @editor = TLRuby::TUI::TodoEditor.new(@board)
    @editor.resize(60, 20)
  end

  def test_the_tool_takes_the_names_other_agents_use
    kernel = TLRuby::Kernel.new
    kernel.load(TLRuby::Tools::Pipeline::Plugin.new)
    kernel.load(TLRuby::Tools::Todo::Plugin.new(board: @board))
    todos = [{ "content" => "a", "status" => "done" }, { "step" => "b", "status" => "in-progress" }]
    result = kernel.service("tools").call(TLRuby::LLM::ToolCall.new(id: "t", name: "todo",
                                                                    arguments: { "todos" => todos }))

    refute result.is_error
    assert_equal [%w[a completed], %w[b in_progress]], @board.list.items.map { |one| [one.text, one.status] }
    assert_equal "Saved: 1 of 2 done, in progress #2. Ids in list order: 1, 2.", result.content.first.text
    assert_same @board, kernel.service("todo")
  end

  def test_the_tool_is_described_in_few_words_and_does_not_change_with_the_list
    tool = TLRuby::Tools::Todo.new(@board)
    before = [tool.description, tool.parameters]
    @board.add("a")

    assert_equal before, [tool.description, tool.parameters]
    assert_operator tool.description.length, :<, 700
    assert_includes tool.description, "three or more steps"
    assert_nil tool.changed_path({})
  end

  def test_an_item_keeps_its_id_and_status_when_only_its_id_is_sent
    @board.write([{ "text" => "a", "status" => "in_progress" }, { "text" => "b" }])
    @board.write([{ "id" => 1, "status" => "completed" }, { "id" => 2 }, { "text" => "c" }])

    assert_equal [[1, "a", "completed"], [2, "b", "pending"], [3, "c", "pending"]], @board.list.signature
  end

  def test_an_id_listed_twice_is_refused
    @board.write([{ "text" => "a" }])
    error = assert_raises(TLRuby::Todo::Error) { @board.write([{ "id" => 1 }, { "id" => 1 }]) }

    assert_equal "Item #1 is listed twice.", error.message
  end

  def test_an_item_the_user_touched_is_not_dropped_by_a_write_that_did_not_know
    @board.write([{ "text" => "a" }, { "text" => "b" }, { "text" => "c" }])
    @board.edit(2, "b2")
    @board.mark(3, "in_progress")
    @board.write([{ "id" => 1, "status" => "completed" }])

    assert_equal [[1, "a", "completed"], [2, "b2", "pending"], [3, "c", "in_progress"]], @board.list.signature
  end

  def test_a_write_that_the_users_items_take_past_the_limit_is_refused
    @board.write([{ "text" => "a" }])
    @board.add("from the user")
    full = Array.new(100) { |number| { "text" => "step #{number}" } }
    error = assert_raises(TLRuby::Todo::Error) { @board.write(full) }

    assert_includes error.message, "101 items; the limit is 100"
    assert_equal ["a", "from the user"], @board.list.items.map(&:text)
  end

  def test_a_watcher_may_change_the_list
    @board.watch { |list| @board.add("second") if list.items.size == 1 }
    @board.add("first")

    assert_equal %w[first second], @board.list.items.map(&:text)
  end

  def test_a_list_that_cannot_be_saved_is_not_changed
    refusing = Object.new
    def refusing.branch = []
    def refusing.append(*) = raise(TLRuby::Session::Error, "disk full")
    @board.attach(refusing)

    assert_raises(TLRuby::Session::Error) { @board.add("a") }
    assert_empty @board.list.items
  end

  def test_watchers_see_every_change_until_they_leave
    seen = []
    leave = @board.watch { |list| seen << list.items.map(&:text) }
    @board.add("a")
    leave.call
    @board.add("b")

    assert_equal [%w[a]], seen
  end

  def test_going_on_ends_after_a_fixed_number_of_pushes
    @guard.prompted
    decisions = Array.new(TLRuby::Agent::TodoGuard::MOST_PUSHES + 1) do |number|
      @board.add("item #{number}")
      @guard.after(reply("more"))
    end

    assert_equal [:continue] * TLRuby::Agent::TodoGuard::MOST_PUSHES, decisions[0...-1].map { |one| one.verdict.kind }
    assert_equal :blocked, decisions.last.verdict.kind
    assert_includes decisions.last.verdict.reason, "went on 25 times"
    assert_operator decisions.last.verdict.reason.length, :<, 400
  end

  def test_a_tool_that_does_something_new_is_progress_and_a_repeat_is_not
    @guard.prompted
    @board.add("a")
    @guard.after(reply("start"))
    3.times do |number|
      @guard.observe([called("read", { "path" => "f#{number}" })])
      assert_equal :continue, @guard.after(reply("read one more")).verdict.kind
    end

    2.times do
      @guard.observe([called("read", { "path" => "f0" }), called("todo", { "items" => [] }),
                      called("bash", { "command" => "false" }, error: true)])
      @last = @guard.after(reply("read it again"))
    end
    assert_equal :blocked, @last.verdict.kind
  end

  def test_changing_a_status_back_and_forth_is_not_progress
    @guard.prompted
    @board.add("a")
    kinds = %w[pending in_progress pending in_progress].map do |status|
      @board.mark(1, status)
      @guard.after(reply("hm")).verdict.kind
    end

    assert_equal %i[continue continue continue blocked], kinds
  end

  def test_a_list_left_from_an_earlier_prompt_is_not_pushed
    @board.add("a")
    @guard.prompted

    decision = @guard.after(reply("The function returns nil."))

    assert_nil decision.message
    assert_includes decision.verdict.reason, "not changed since the last prompt"
  end

  def test_the_guard_can_be_turned_off_and_still_passes_on_changes
    guard = TLRuby::Agent::TodoGuard.new(@board, on: false)
    @board.add("a")

    assert_nil guard.after(reply("done")).message
    assert_includes guard.news.content, "added #1: a"
  end

  def test_the_panel_cuts_a_long_list_around_the_item_in_progress
    @board.write(Array.new(20) { |number| { "text" => "step #{number + 1}", "status" => number < 9 ? "completed" : "pending" } })
    @board.mark(10, "in_progress")

    assert_equal ["◆ To-do  11 left · 9/20 gems", "  ▸ … 8 above", "  ◆ step 9", "  ◈ step 10", "  ◇ step 11",
                  "  ▸ … 9 below"], rows(room: 6)
    assert_equal ["◆ To-do  11 left · 9/20 gems", "  ▸ … 9 above", "  ◈ step 10", "  ▸ … 10 below"], rows(room: 4)
    assert_equal ["◆ To-do  11 left · 9/20 gems", "  ◈ step 10", "  ▸ … 19 more"], rows(room: 3)
    assert_equal ["◆ To-do  11 left · 9/20 gems", "  ◈ step 10"], rows(room: 2)
    assert_equal ["◆ To-do  11 left · 9/20 gems · ◈ step 10"], rows(room: 1)
    assert_empty rows(room: 0)
  end

  def test_every_height_shows_the_current_item_and_counts_what_is_cut
    (1..8).each do |size|
      (0...size).each do |current|
        board = TLRuby::Todo::Board.new
        board.write(Array.new(size) { |number| { "text" => "s#{number}" } })
        board.mark(current + 1, "in_progress")
        (2..10).each do |room|
          shown = TLRuby::TUI::TodoPanel.rows(board.list, width: 40, room: room).map { |runs| runs.map(&:first).join }
          context = "size #{size}, current #{current}, room #{room}: #{shown.inspect}"
          assert_operator shown.size, :<=, room, context
          assert_includes shown, "  ◈ s#{current}", context
          items = shown.count { |row| row.match?(/\A  [◈◇] /) }
          cut = shown.filter_map { |row| row[/… (\d+)/, 1] }.sum(&:to_i)
          assert_equal size, items + cut, context if room > 2
        end
      end
    end
  end

  def test_the_panel_never_passes_its_width
    @board.write([{ "text" => "한글 항목 " * 10, "status" => "in_progress" }])

    (1..24).each do |width|
      [false, true].each do |collapsed|
        TLRuby::TUI::TodoPanel.rows(@board.list, width: width, room: 5, collapsed: collapsed).each do |runs|
          assert_operator TLRuby::TUI::Cells.sum(runs.map(&:first).join.grapheme_clusters), :<=, width
        end
      end
    end
    assert_empty TLRuby::TUI::TodoPanel.rows(@board.list, width: 0, room: 5)
  end

  def test_the_gem_takes_the_place_of_the_stone_run
    @board.write([{ "text" => "a", "status" => "in_progress" }])
    gem = Ratatui::Span.raw("*")
    rows = TLRuby::TUI::TodoPanel.rows(@board.list, width: 40, room: 5)

    assert_includes rows.fetch(1), ["◈", :stone]
    terminal = Ratatui::Terminal.test(40, 2)
    lines = TLRuby::TUI::TodoPanel.lines(rows, stone: gem)
    terminal.draw do |frame|
      lines.each_with_index { |line, y| frame.render_widget(line, Ratatui::Rect.new(0, y, 40, 1)) }
    end
    assert_equal "  * a", terminal.line(1).rstrip
  end

  def test_the_list_is_edited_with_single_keys
    @board.write([{ "text" => "a" }, { "text" => "b" }])
    assert_equal ["◆ To-do", "→ ◇ a", "  ◇ b"], screen[0..2]
    assert_nil @editor.cursor

    @editor.perform("tui.select.down")
    @editor.type(" ")
    assert_equal "in_progress", @board.list.find(2).status
    assert_equal "→ ◈ b", screen[2]
    @editor.type("K")
    assert_equal %w[b a], @board.list.items.map(&:text)
    assert_equal "→ ◈ b", screen[1]
    @editor.type("J")
    assert_equal %w[a b], @board.list.items.map(&:text)
    @editor.type("d")
    assert_equal %w[a], @board.list.items.map(&:text)
    assert_equal :closed, @editor.perform("tui.select.cancel")
    assert_nil @editor.perform("app.model.cycleForward")
  end

  def test_the_list_takes_new_and_rewritten_items
    @editor.type("a")
    assert_equal :add, @editor.mode
    "새 일x".each_char { |character| @editor.type(character) }
    @editor.perform("tui.editor.deleteCharBackward")
    assert_equal ["New item", "> 새 일"], screen[0..1]
    assert_equal [7, 1], @editor.cursor
    @editor.perform("tui.input.submit")
    assert_equal :list, @editor.mode
    assert_equal ["새 일"], @board.list.items.map(&:text)

    @editor.type("e")
    @editor.paste(" 두 번째\n줄")
    assert_equal "Edit #1", screen[0]
    @editor.perform("tui.select.confirm")
    assert_equal ["새 일 두 번째 줄"], @board.list.items.map(&:text)

    @editor.type("e")
    assert_equal :handled, @editor.perform("tui.select.cancel")
    assert_equal :list, @editor.mode
  end

  def test_a_refused_edit_keeps_the_input_and_says_why
    @editor.type("a")
    @editor.paste("x" * 300)
    @editor.perform("tui.input.submit")

    assert_equal :add, @editor.mode
    assert_includes screen.join(" "), "the limit is 200"
    assert(screen.all? { |row| TLRuby::TUI::Cells.sum(row.grapheme_clusters) <= 60 })
    assert_empty @board.list.items
  end

  def test_the_editor_follows_changes_the_model_makes_meanwhile
    @board.write([{ "text" => "a" }, { "text" => "b" }])
    @editor.perform("tui.select.down")
    @board.write([{ "text" => "new" }, { "id" => 2 }, { "id" => 1 }])

    assert_equal ["→ ◇ b"], screen.grep(/→/)
    @editor.type("e")
    @board.write([{ "id" => 1 }])
    @editor.perform("tui.input.submit")

    assert_includes screen.join(" "), "There is no item #2."
    assert_equal %w[a], @board.list.items.map(&:text)
  end

  def test_an_empty_list_has_nothing_to_edit_but_takes_items
    assert_includes screen.join(" "), "No stones yet"
    [" ", "e", "d", "K", "J", "z"].each { |key| assert_equal :handled, @editor.type(key) }
    assert_equal :handled, @editor.perform("tui.select.confirm")
    assert_equal :list, @editor.mode
  end

  def test_todo_panel_toggles_more_row_into_full_expanded_list
    items = (1..5).map do |i|
      TLRuby::Todo::Item.new(id: i.to_s, text: "task #{i}", status: i == 2 ? "in_progress" : "pending", by: "agent")
    end
    list = TLRuby::Todo::List.new(items: items)

    folded = TLRuby::TUI::TodoPanel.rows(list, width: 60, room: 3).map { |r| r.map(&:first).join }
    assert(folded.any? { |line| line.include?("▸ … 4 more") }, folded.inspect)

    expanded = TLRuby::TUI::TodoPanel.rows(list, width: 60, room: 10, expanded: true).map { |r| r.map(&:first).join }
    (1..5).each { |i| assert(expanded.any? { |line| line.include?("task #{i}") }, expanded.inspect) }
    assert_includes expanded.last, "▾ show less"
  end

  def test_todo_mouse_only_toggles_on_more_or_show_less_rows
    require "tlruby"
    require "tlruby/tui/app"
    motion = TLRuby::TUI::Motion.new({})
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    items = (1..12).map do |i|
      { "text" => "task #{i}", "status" => i == 2 ? "in_progress" : "pending" }
    end
    app.todo_board.write(items)
    frame = Object.new
    def frame.render_widget(_widget, _rect); end

    app.send(:draw_todo, frame, 80, 20, 0.0)
    top = app.instance_variable_get(:@todo_top)
    toggle_rows = app.instance_variable_get(:@todo_toggle_rows)
    refute_nil top
    refute_empty toggle_rows

    # Clicking the header or a todo item row must NOT expand/collapse.
    app.send(:handle_todo_mouse, top, :down, :left)
    refute app.instance_variable_get(:@todo_expanded)
    item_row = toggle_rows.any? { |r| r == top + 1 } ? top + 2 : top + 1
    refute_includes toggle_rows, item_row
    app.send(:handle_todo_mouse, item_row, :down, :left)
    refute app.instance_variable_get(:@todo_expanded)

    # Clicking a more/below/above row toggles expansion.
    app.send(:handle_todo_mouse, toggle_rows.last, :down, :left)
    assert app.instance_variable_get(:@todo_expanded)

    app.send(:draw_todo, frame, 80, 20, 0.0)
    expanded_toggles = app.instance_variable_get(:@todo_toggle_rows)
    refute_empty expanded_toggles
    app.send(:handle_todo_mouse, expanded_toggles.last, :down, :left)
    refute app.instance_variable_get(:@todo_expanded)
  end

  def test_todo_panel_and_editor_strip_leading_status_emojis_and_checkboxes
    @board.write([
                   { "text" => "✅ [x] Done step", "status" => "completed" },
                   { "text" => "🏗️ [-] Build parser", "status" => "in_progress" },
                   { "text" => "⏳ [ ] Run tests", "status" => "pending" },
                   { "text" => "- [ ] Check [x] inline marker", "status" => "pending" }
                 ])
    shown = rows(room: 10).drop(1)
    assert_equal "  ◆ Done step", shown[0]
    assert_equal "  ◈ Build parser", shown[1]
    assert_equal "  ◇ Run tests", shown[2]
    assert_equal "  ◇ Check [x] inline marker", shown[3]

    assert_includes screen.join("\n"), "◆ Done step"
    assert_includes screen.join("\n"), "◈ Build parser"
    assert_includes screen.join("\n"), "◇ Run tests"
  end

  private

  def screen = @editor.rows.map { |runs| runs.map(&:first).join }

  def rows(room:)
    TLRuby::TUI::TodoPanel.rows(@board.list, width: 80, room: room).map { |runs| runs.map(&:first).join }
  end

  def reply(said)
    TLRuby::LLM::AssistantMessage.new(model: "claude-opus-5-5", content: [TLRuby::LLM::Text.new(said)],
                                      stop_reason: "stop")
  end

  def called(name, arguments, error: false)
    TLRuby::Agent::Turn::Call.new(name: name, arguments: arguments, output: "ok", error: error)
  end
end
