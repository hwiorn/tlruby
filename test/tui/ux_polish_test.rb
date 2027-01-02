# frozen_string_literal: true

require_relative "../test_helper"

require "minitest/autorun"
require "tlruby"
require "tlruby/tui/conversation"
require "tlruby/tui/effects"
require "tlruby/tui/keybindings"
require "tlruby/tui/motion"
require "tlruby/tui/popup"
require "tlruby/tui/theme"
require "tlruby/tui/todo_panel"
require "tlruby/tui/transcript"
require "tlruby/tui/waiting"

class UxPolishTest < Minitest::Test
  def setup
    @effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
  end

  def test_ruby_cutting_todo_marks_and_steering_labels
    assert_equal "◇", TLRuby::TUI::TodoPanel::MARKS["pending"]
    assert_equal "◈", TLRuby::TUI::TodoPanel::MARKS["in_progress"]
    assert_equal "◆", TLRuby::TUI::TodoPanel::MARKS["completed"]
    assert_equal "✕", TLRuby::TUI::TodoPanel::MARKS["cancelled"]

    item_cls = Struct.new(:status, :text)
    list = Struct.new(:items, :open, :done, :total, :paused, :current).new(
      [item_cls.new("pending", "raw"), item_cls.new("in_progress", "cutting"), item_cls.new("completed", "gem")],
      [item_cls.new("pending", "raw"), item_cls.new("in_progress", "cutting")],
      1, 3, false, item_cls.new("in_progress", "cutting")
    )
    rows = TLRuby::TUI::TodoPanel.rows(list, width: 60, room: 5)
    assert_includes rows[1], ["◇", :muted]
    assert_includes rows[2], ["◈", :stone]
    assert_includes rows[3], ["◆", :ruby]

    assert_equal "◈ Queued", TLRuby::TUI::Waiting::STEERING
    assert_equal "◇ Queued (next)", TLRuby::TUI::Waiting::FOLLOW_UP
  end

  def test_thinking_is_folded_by_default_and_toggles_with_expand
    tr = TLRuby::TUI::Transcript.new(@effects)
    tr.expand_hint = "Ctrl+O"
    entry = tr.said(:thinking, "")
    entry.update("first line of reasoning\nsecond line of reasoning\nthird line")
    tr.settle

    folded_rows = tr.shown(100, 20).map { |r| r.runs.map(&:first).join }
    assert folded_rows.any? { |l| l.include?("◇Thought") && l.include?("3 lines") }, "expected folded thinking: #{folded_rows.inspect}"
    refute folded_rows.any? { |l| l.include?("second line of reasoning") }, "expected reasoning body hidden when folded"

    tr.toggle_expanded
    opened_rows = tr.shown(100, 20).map { |r| r.runs.map(&:first).join }
    assert opened_rows.any? { |l| l.include?("second line of reasoning") }, "expected expanded thinking: #{opened_rows.inspect}"

    tr.toggle_expanded
    refolded_rows = tr.shown(100, 20).map { |r| r.runs.map(&:first).join }
    assert refolded_rows.any? { |l| l.include?("◇Thought") }
    refute refolded_rows.any? { |l| l.include?("second line of reasoning") }
  end

  def test_popup_reports_reserved_height_for_push_up_layout
    keys = TLRuby::TUI::Keybindings.new({})
    popup = TLRuby::TUI::Popup::Question.new(
      "Question",
      "Line 1\nLine 2",
      [TLRuby::TUI::Picker::Item.new(value: :a, title: "Yes"),
       TLRuby::TUI::Picker::Item.new(value: :b, title: "No")],
      safe: :b, keys: keys, effects: @effects
    ) {}

    tall = popup.height_for(80, 24)
    assert_operator tall, :>, 0
    assert_operator tall, :<=, 24
  end

  def test_bottom_wine_shades_deepen_with_scroll_height
    theme = TLRuby::TUI::Theme.of(:dark, :truecolor)
    (1..5).each { |n| assert theme.key?(:"bottom_wine_#{n}"), "missing :bottom_wine_#{n}" }

    keys = TLRuby::TUI::Keybindings.new({})
    conv = TLRuby::TUI::Conversation.new(@effects, mouse: true, keys: keys)
    400.times { |i| conv.transcript.said(:assistant, "line #{i}\n") }
    conv.rows(80, 10)

    # Scroll up slightly -> shallow wine
    conv.transcript.view.page_up(10)
    rows_shallow = conv.rows(80, 10)
    shallow_role = rows_shallow.last.find { |t, _| t.include?("↓") }&.last
    assert_equal :bottom_wine_1, shallow_role

    # Scroll to very top -> deepest wine (darker background than shallow scroll)
    conv.transcript.view.top
    rows_deep = conv.rows(80, 10)
    deep_role = rows_deep.last.find { |t, _| t.include?("↓") }&.last
    assert_equal :bottom_wine_5, deep_role
    shallow_r = theme.fetch(:bottom_wine_1).bg.to_s[1, 2].to_i(16)
    deep_r = theme.fetch(:bottom_wine_5).bg.to_s[1, 2].to_i(16)
    assert_operator deep_r, :<, shallow_r, "deeper scroll should produce darker aged wine"
  end

  def test_tool_title_row_is_responsive_between_narrow_and_wide
    runs = [["$ echo hello world", :warning], ["  ", :text], ["◈", :mark_running], [" running", :word_running]]

    narrow = TLRuby::TUI::Cells.title_row(runs, 50).map(&:first).join
    assert narrow.start_with?(" $ echo hello"), "narrow screen should keep title left: #{narrow.inspect}"
    assert narrow.end_with?("◈ running"), "narrow screen should put status at right end: #{narrow.inspect}"

    wide = TLRuby::TUI::Cells.title_row(runs, 120).map(&:first).join
    assert wide.start_with?(" ◈ running $ echo hello world"), "wide screen should put status on left: #{wide.inspect}"
  end

  def test_running_status_includes_tool_command_detail_and_shortens_on_narrow
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test/m", thinking: nil, keys: TLRuby::TUI::Keybindings.new({}))
    app.send(:calling, "c1", "bash", { "command" => "git grep -l 'f0_hz' HEAD -- scripts" })
    phrase = app.send(:busy_phrase)
    assert_equal "Running bash · git grep -l 'f0_hz' HEAD -- scripts", phrase
    assert_equal [phrase, "Running bash"], app.send(:wait_words, phrase)

    app.send(:calling, "c2", "bash", { "command" => "ls -la" })
    assert_match(/\ARunning 2 bash · /, app.send(:busy_phrase))

    app.send(:called, "c1", nil, false)
    assert_equal "Running bash · ls -la", app.send(:busy_phrase)
  end

  def test_approval_rows_applies_semantic_colors
    call = TLRuby::LLM::ToolCall.new(
      id: "a1", name: "bash",
      arguments: { "command" => "echo hi\nls -la", "timeout" => 30 }
    )
    question = "Reason: this call can change files.\nProgram: \"/bin/bash\"\nWorking folder: /tmp/proj\nScope: this call."
    rows = TLRuby::TUI::Popup::Approval.rows(question, call)

    assert_equal [["Reason: ", :warning_strong], ["this call can change files.", :warning]], rows[0]
    assert_equal [["Program: ", :muted], ["\"/bin/bash\"", :inline]], rows[1]
    assert_equal [["Working folder: ", :muted], ["/tmp/proj", :bullet]], rows[2]
    assert_equal [["Scope: ", :muted], ["this call.", :dim]], rows[3]
    assert_equal [["bash", :ruby_strong]], rows[5]
    assert_equal [["command: ", :accent_strong], ["echo hi", :code]], rows[6]
    assert_equal [["ls -la", :code]], rows[7]
    assert_equal [["timeout: ", :accent_strong], ["30", :bullet]], rows[8]
    exact_row = rows[9]
    assert_equal ["Exact command: ", :muted], exact_row.first
    assert exact_row.any? { |text, role| text == "\\u0020" && role == :warning }, "expected escaped space highlighted in warning"
  end

  def test_subagent_child_ruby_and_graph_view_follow_ruby_cutting_glyphs
    ruby_ind = TLRuby::TUI::ChildRuby.new(graphics_supported: false, effects_enabled: false)
    assert_equal "◇", ruby_ind.frame(state: :queued, elapsed: 0.0).glyph
    assert_equal "◈", ruby_ind.frame(state: :running, elapsed: 0.0).glyph
    assert_equal "◆", ruby_ind.frame(state: :completed, elapsed: 0.0).glyph
    assert_equal "✕", ruby_ind.frame(state: :failed, elapsed: 0.0).glyph

    snap = TLRuby::TUI::GraphView::Snapshot.new(
      nodes: [
        TLRuby::TUI::GraphView::Item.new(id: "s1", title: "Wait", state: :pending, depends_on: []),
        TLRuby::TUI::GraphView::Item.new(id: "s2", title: "Work", state: :running, depends_on: ["s1"]),
        TLRuby::TUI::GraphView::Item.new(id: "s3", title: "Done", state: :verified, depends_on: ["s2"]),
        TLRuby::TUI::GraphView::Item.new(id: "s4", title: "Fail", state: :failed, depends_on: ["s2"])
      ],
      visible: true, paused: false
    )
    rendered = TLRuby::TUI::GraphView.new(effects_enabled: false).render(snap, width: 50, elapsed: 0.0)
    assert rendered[0].start_with?("◇ ")
    assert rendered[1].start_with?("◈ ")
    assert rendered[2].start_with?("◆ ")
    assert rendered[3].start_with?("✕ ")
  end

  def test_esc_interrupts_when_working_and_dequeues_when_idle
    escape = TLRuby::TUI::Escape.new(clock: -> { 10.0 })
    assert_equal :close_menu, escape.next_action(TLRuby::TUI::Escape::State.new(menu: true, queued: true, working: true))
    assert_equal :interrupt, escape.next_action(TLRuby::TUI::Escape::State.new(queued: true, working: true))
    # Once idle/stopped, Esc pulls queued messages into the editor for editing.
    idle_escape = TLRuby::TUI::Escape.new(clock: -> { 12.0 })
    assert_equal :dequeue, idle_escape.next_action(TLRuby::TUI::Escape::State.new(queued: true, working: false))

    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    waiting = app.instance_variable_get(:@waiting)
    editor = app.instance_variable_get(:@editor)
    cancel = TLRuby::Agent::Cancel.new
    app.instance_variable_set(:@running, true)
    app.instance_variable_set(:@cancel, cancel)

    waiting.follow("first queued note")
    waiting.follow("second queued note")
    editor.replace("current draft")

    app.send(:interrupt)
    assert cancel.aborted?, "Esc while running should interrupt the active run first"
    assert waiting.queued?, "Queued messages stay queued during interrupt so they can proceed"

    # Once idle/stopped, Esc pulls queued messages into the editor for editing.
    app.instance_variable_set(:@running, false)
    app.instance_variable_get(:@escape).forget
    app.send(:interrupt)
    refute waiting.queued?
    assert_equal "first queued note\n\nsecond queued note\n\ncurrent draft", editor.text

    # Up arrow on an empty editor also pulls queued messages for editing.
    editor.replace("")
    waiting.follow("edit via up")
    app.send(:perform, "tui.editor.cursorUp", :up, [])
    refute waiting.queued?
    assert_equal "edit via up", editor.text
  end

  def test_interrupted_outcome_is_recorded_and_reported
    assert_equal %i[failed Interrupted], TLRuby::TUI::App::OUTCOMES["aborted"]

    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    cancel = TLRuby::Agent::Cancel.new
    cancel.abort!
    app.send(:stopped, cancel, nil)

    assert_equal %i[failed Interrupted], app.instance_variable_get(:@outcome)
    assert_equal [:failed, "Interrupted", nil], app.send(:doing)
  end

  def test_mouse_wheel_scrolls_prompt_editor_and_scrollback_separately
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    editor = app.instance_variable_get(:@editor)
    editor.resize(40, 20)
    editor.replace((1..15).map { |i| "prompt line #{i}" }.join("\n"))
    rows, _cursor = editor.window(5)
    assert_equal "prompt line 15", rows.last

    app.instance_variable_set(:@box_top, 18)
    app.instance_variable_set(:@box_bottom, 25)

    # Scrolling wheel inside prompt box (row 20) scrolls editor upward without scrolling conversation.
    conv = app.instance_variable_get(:@conversation)
    conv_mouse_called = false
    conv.define_singleton_method(:mouse) { |_ev, _now| conv_mouse_called = true; nil }

    app.send(:point, { type: :mouse, action: :scroll_up, row: 20, column: 5, modifiers: [] })
    refute conv_mouse_called, "Wheel inside prompt input box should not scroll conversation scrollback"
    scrolled_rows, _ = editor.window(5)
    assert_equal "prompt line 13", scrolled_rows.last
    assert_equal [9, 13, 15], editor.scroll_indicator(5)

    # Scrolling wheel above prompt box (row 5) routes to conversation scrollback only.
    app.send(:point, { type: :mouse, action: :scroll_up, row: 5, column: 5, modifiers: [] })
    assert conv_mouse_called, "Wheel above prompt input box should scroll conversation scrollback"
    still_rows, _ = editor.window(5)
    assert_equal "prompt line 13", still_rows.last

    # Typing resets prompt viewport back to the cursor line.
    editor.type("!")
    after_type, _ = editor.window(5)
    assert_equal "prompt line 15!", after_type.last
  end

  def test_bottom_subagent_tray_inline_session_steering_and_status_sync
    steered = []
    fake_children = Object.new
    fake_row = Struct.new(:ticket_id, :state, :assignment, :effective_model, :thinking, :elapsed, :tokens, :reason)
                     .new("t-sub1", :running, "Refactor DSML parser", "deepseek/deepseek-v3.2", "high", 12.4, 4200, nil)
    fake_children.define_singleton_method(:rows) { [fake_row] }
    fake_children.define_singleton_method(:journal_entries) do |_id|
      [{ "state" => "running", "inFlightCommand" => "ruby test.rb", "text" => "step 1: parsed DSML" }]
    end
    fake_children.define_singleton_method(:steer) { |id, msg| steered << [id, msg] }

    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "claude-opus-4-6", thinking: "medium")
    tray = TLRuby::TUI::SubagentTray.new(children: -> { fake_children })
    app.instance_variable_set(:@subagents, tray)
    assert tray.any?
    refute tray.focused?
    refute tray.viewing?

    compact = tray.rows(100, effects_enabled: false)
    assert_equal 1, compact.size
    compact_text = compact.first.spans.map(&:content).join
    assert_includes compact_text, "1 subagent"
    assert_includes compact_text, "Refactor DSML parser"
    assert_includes compact_text, "↓ inspect"

    # Pressing Down at the bottom of the prompt moves focus down into the subagent tray.
    app.send(:perform, "tui.editor.cursorDown", :down, [])
    assert tray.focused?
    expanded = tray.rows(100, effects_enabled: false)
    assert_equal 2, expanded.size
    assert_includes expanded.first.spans.map(&:content).join, "Subagents · 1 gem"
    assert_includes expanded[1].spans.map(&:content).join, "deepseek/deepseek-v3.2"

    # Pressing Enter opens the subagent session INLINE (NO overlay popup!) and returns focus to prompt.
    app.send(:subagent_tray_key, :enter, [], nil)
    assert_nil app.send(:popup), "Subagent view must be inline (Claude style), not an overlay popup"
    assert tray.viewing?
    refute tray.focused?, "Focus should return to prompt box so user can type to the subagent"

    # Footer status line updates to the selected subagent's model and context/tokens.
    status = app.instance_variable_get(:@status)
    footer_text = status.line(120).spans.map(&:content).join
    assert_includes footer_text, "deepseek/deepseek-v3.2"
    assert_includes footer_text, "4.2k tok"

    # Inline session view renders live journal entries.
    inline_text = tray.session_rows(100, 10, effects_enabled: false).map { |r| r.map(&:first).join }.join("\n")
    assert_includes inline_text, "Refactor DSML parser"
    assert_includes inline_text, "step 1: parsed DSML"

    # Typing in the prompt box while viewing a subagent steers that subagent directly!
    editor = app.instance_variable_get(:@editor)
    editor.replace("also check ASCII DSML pipe")
    app.send(:submit)
    assert_equal [["t-sub1", "also check ASCII DSML pipe"]], steered
    assert_equal "", editor.text
    inline_after = tray.session_rows(100, 12, effects_enabled: false).map { |r| r.map(&:first).join }.join("\n")
    assert_includes inline_after, "› also check ASCII DSML pipe"

    # Pressing Esc leaves inline subagent view back to main session and restores parent model.
    app.send(:interrupt)
    refute tray.viewing?
    restored_footer = status.line(120).spans.map(&:content).join
    assert_includes restored_footer, "claude-opus-4-6"
    refute_includes restored_footer, "deepseek/deepseek-v3.2"
  end

  def test_esc_in_focused_subagent_tray_returns_to_main_and_closes_list
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "claude-opus-4-6", thinking: "high", motion: motion)
    tray = app.instance_variable_get(:@subagents)
    tray.record_start("t-sub1", { "assignment" => "Audit parser" }, at: 1.0)
    app.send(:open_subagent_log, tray.find("t-sub1", at: 2.0))
    assert tray.viewing?

    # Re-focus the expanded subagent list while viewing a subagent, then press Esc.
    tray.focus!
    assert tray.focused?
    app.send(:subagent_tray_key, :esc, [], nil)

    refute tray.viewing?, "Esc in focused subagent list must leave subagent session back to main"
    refute tray.focused?, "Esc in focused subagent list must close/blur the subagent list"
    restored_footer = app.instance_variable_get(:@status).line(120).spans.map(&:content).join
    assert_includes restored_footer, "claude-opus-4-6"
  end

  def test_parallel_and_nested_tools_and_protocol_cost_in_status_line
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    app.send(:calling, "p1", "read", { "path" => "/tmp/a.rb" })
    app.send(:calling, "p2", "grep", { "pattern" => "foo" })
    assert_equal "Running 2 tools · read, grep", app.send(:busy_phrase)

    # Nested tool call under p1 gets tree indentation (└─).
    app.send(:calling, "c1", "bash", { "command" => "ls" }, parent_id: "p1")
    nested_tool = app.instance_variable_get(:@tools)["c1"]
    header_text = nested_tool.header(nil).runs.map(&:first).join
    assert_includes header_text, "└─ "

    # Protocol-reported billed cost displays cleanly in the footer StatusLine.
    usage = TLRuby::LLM::Usage.new
    usage.input = 1500
    usage.output = 300
    usage.billed = 0.0042
    status = app.instance_variable_get(:@status)
    status.add(usage)
    line_text = status.line(120).spans.map(&:content).join
    assert_includes line_text, "$0.0042"
  end

  def test_session_log_persists_subagent_interrupt_billed_cost_and_compaction
    store = TLRuby::Session::Store.memory(cwd: Dir.pwd)

    # 1. Protocol billed cost persists in Usage#to_h and restores via Entry.count_usage / Usage.of_entries.
    reply = TLRuby::LLM::AssistantMessage.new(
      content: [TLRuby::LLM::Text.new("hello")],
      api: "openai-completions", provider: "custom", model: "deepseek-v3.2",
      stop_reason: "stop"
    )
    reply.usage.input = 1000
    reply.usage.output = 250
    reply.usage.billed = 0.0075
    store.record(TLRuby::LLM::UserMessage.new(content: "hi"))
    store.record(reply)

    tally = TLRuby::Usage.of_entries(store.entries)
    assert_in_delta 0.0075, tally.cost, 1e-6

    # 2. Subagent lifecycle + steering + interrupt events persist in session JSONL & replay cleanly.
    store.record_subagent(action: :start, id: "sub-log-1", assignment: "Inspect logs", model: "deepseek-v3.2")
    store.record_subagent(action: :steer, id: "sub-log-1", assignment: "Inspect logs", text: "focus on compaction")
    store.record_subagent(action: :end, id: "sub-log-1", assignment: "Inspect logs", state: :completed,
                          model: "deepseek-v3.2", text: "Found 2 issues")
    store.record_interrupted(reason: "Operation aborted")

    # 3. Multiple compactions: Entry.context_entries keeps only the latest compaction summary (no stale duplicates).
    first_id = store.entries.first["id"]
    store.append({ "type" => "compaction", "summary" => "Old summary", "firstKeptEntryId" => first_id,
                   "tokensBefore" => 50_000, "details" => { "tokensAfter" => 8000 } })
    store.record(TLRuby::LLM::UserMessage.new(content: "after first compaction"))
    kept_id = store.entries.last["id"]
    store.append({ "type" => "compaction", "summary" => "Latest summary\nKey decision kept",
                   "firstKeptEntryId" => kept_id,
                   "tokensBefore" => 90_000, "details" => { "tokensAfter" => 12_000 } })
    store.record(TLRuby::LLM::UserMessage.new(content: "continue work"))

    ctx_entries = TLRuby::Session::Entry.context_entries(store.branch)
    compactions = ctx_entries.select { |e| e["type"] == "compaction" }
    assert_equal 1, compactions.size
    assert_includes compactions.first["summary"], "Latest summary"

    # 4. App#replay restores subagents, steering messages, and compaction summary cleanly.
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    app.send(:replay, store.branch)
    tray = app.instance_variable_get(:@subagents)
    entry = tray.find("sub-log-1")
    refute_nil entry
    assert_equal :completed, entry.state
    assert_includes entry.lines.join("\n"), "Found 2 issues"
    assert_includes entry.lines.join("\n"), "› focus on compaction"
  end

  def test_elapsed_seconds_show_even_when_motion_is_off_and_narrow_picker_keeps_descriptions
    # 1. Elapsed seconds still show when motion is "off" (e.g., Reduce Motion enabled).
    motion = TLRuby::TUI::Motion.new({ "TERM" => "xterm-256color" }, strength: "off")
    effects = TLRuby::TUI::Effects.new(motion)
    activity = TLRuby::TUI::Effects::Activity.new(phase: :working, phrase: "Composing", key: "esc to interrupt",
                                                  since: 10.0, changed: 10.0, before: nil, late: false)
    spans = effects.frame(activity, at: 15.2, icon: false, timed: true)
    assert_includes spans.map(&:content).join, "5s"

    # 2. Narrow picker with long skill names still renders descriptions beside short commands.
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    cmds = app.instance_variable_get(:@commands)
    cmds.add("omnia-media-gen-video-production", description: "Produces multi-scene videos", source: :skill)
    app.send(:key, "/", [])
    rows = app.send(:suggestion_rows, 44, 15)
    first_row = rows.first.spans.map(&:content).join
    assert_includes first_row, "model"
    assert_includes first_row, "Switch"

    # 3. CommandHooks allows extended hookSpecificOutput fields and Policy plain commands allow git status.
    require "tlruby/command_hooks"
    require "tlruby/tools/policy"
    hook = TLRuby::CommandHooks.new("PreToolUse", "true", 5, "*", Dir.pwd, "test")
    json = JSON.generate({ "hookSpecificOutput" => { "hookEventName" => "PreToolUse", "permissionDecision" => "allow",
                                                     "additionalContext" => "ok" } })
    assert_nil hook.send(:verdict, json)
    assert_match TLRuby::Tools::Policy::PLAIN_COMMAND, "git status"
    assert_match TLRuby::Tools::Policy::PLAIN_COMMAND, "ls -la lib"
  end

  def test_wine_shell_prompt_mouse_scroll_boundary_and_click_auto_fold
    # 1. Shell (!) and private shell (!!) use ruby wine prompt box & top badge.
    dark = TLRuby::TUI::Theme.of(:dark, :truecolor)
    assert_equal "#561226", dark.fetch(:shell_box).bg.to_s
    assert_equal "#421222", dark.fetch(:private_shell_box).bg.to_s

    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    editor = app.instance_variable_get(:@editor)
    editor.replace("!ls -la")
    lines, _ = app.send(:input_rows, 50, 20)
    assert_equal 50, lines.first.spans.sum { |s| s.content.length }
    assert_equal "!", lines.first.spans.first.content
    assert_equal "#8B1E3F", lines.first.spans.first.style.bg.to_s
    assert_equal "#561226", lines.first.spans[1].style.bg.to_s
    rule = app.send(:prompt_top_rule, 50, app.send(:shell_style))
    assert_includes rule.spans.map(&:content).join, "◈ ! Shell"

    # Private shell (!!) also highlights the leading sigil distinctly.
    editor.replace("!!pwd")
    priv_lines, _ = app.send(:input_rows, 50, 20)
    assert_equal "!!", priv_lines.first.spans.first.content
    assert_equal "#6E1A38", priv_lines.first.spans.first.style.bg.to_s
    assert_equal "#421222", priv_lines.first.spans[1].style.bg.to_s

    # Normal overflowing prompt also gets the scroll indicator on top rule (style = nil).
    editor.replace((1..12).map { |i| "line #{i}" }.join("\n"))
    app.send(:input_rows, 50, 20)
    normal_rule = app.send(:prompt_top_rule, 50, nil)
    refute_nil normal_rule
    assert_includes normal_rule.spans.map(&:content).join, "↑↓"

    # 2. Mouse wheel below conversation area does NOT scroll conversation scrollback.
    scrollback = TLRuby::TUI::Scrollback.new(->(line, _w) { [line.runs] })
    30.times { |i| scrollback.append([TLRuby::TUI::Scrollback::Line.new(runs: [["row #{i}", :text]])]) }
    scrollback.resize(40, 10)
    scrollback.shown
    mouse = TLRuby::TUI::Mouse.new(scrollback, width: 40, enabled: true)
    areas = TLRuby::TUI::Mouse::Areas.new(conversation: 10, columns: 40)
    mouse.draw(scrollback.shown, areas)
    assert_nil mouse.handle({ type: :mouse, action: :scroll_up, row: 14, column: 5, modifiers: [] }, 1.0)

    # 3. Tool results & long messages auto-fold when crowded and toggle on mouse click.
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }))
    transcript = TLRuby::TUI::Transcript.new(effects)
    conv = TLRuby::TUI::Conversation.new(transcript, mouse: true)

    tools = []
    5.times do |i|
      t = transcript.tool("bash", { "command" => "echo #{i}" })
      t.finish(TLRuby::Tools::Result.text((1..12).map { |n| "out #{i}-#{n}" }.join("\n")), false)
      tools << t
    end
    # Older completed tool auto-collapsed to header when crowded.
    assert transcript.crowded?
    first_tool = tools.first
    collapsed_text = first_tool.lines.map { |l| l.runs.map(&:first).join }.join("\n")
    assert_includes collapsed_text, "▸ "
    refute_includes collapsed_text, "out 0-12"

    # Clicking the tool block expands it; clicking again folds it back.
    assert transcript.toggle_block(first_tool.block)
    expanded_text = first_tool.lines.map { |l| l.runs.map(&:first).join }.join("\n")
    assert_includes expanded_text, "▾ "
    assert_includes expanded_text, "out 0-12"

    assert transcript.toggle_block(first_tool.block)
    refolded_text = first_tool.lines.map { |l| l.runs.map(&:first).join }.join("\n")
    refute_includes refolded_text, "out 0-12"

    # Clean click through Mouse/Conversation toggles the clicked block.
    conv.rows(80, 20)
    conv_mouse = conv.instance_variable_get(:@mouse)
    rows_places = conv_mouse.instance_variable_get(:@rows)
    target_row = rows_places.index { |p| p.block == first_tool.block }
    if target_row
      conv.mouse({ type: :mouse, action: :down, button: :left, row: target_row, column: 2, modifiers: [] }, 2.0)
      res = conv.mouse({ type: :mouse, action: :up, button: :left, row: target_row, column: 2, modifiers: [] }, 2.1)
      refute_nil res
      assert_includes first_tool.lines.map { |l| l.runs.map(&:first).join }.join("\n"), "out 0-12"
    end
  end

  def test_vs16_normalization_prevents_ghost_drift_and_auto_session_title_updates
    # 1. Standalone VS16 (⚙️ / 🛠️ / ⚠️) normalized to deterministic 1-cell width while preserving ZWJ/keycap.
    assert_equal "⚙", TLRuby::TUI::Cells.terminal_text("⚙️")
    assert_equal 1, TLRuby::TUI::Cells.width("⚙️")
    assert_equal "🛠", TLRuby::TUI::Cells.terminal_text("🛠️")
    assert_equal 1, TLRuby::TUI::Cells.width("🛠️")
    assert_equal "🏳️‍🌈", TLRuby::TUI::Cells.terminal_text("🏳️‍🌈")
    assert_equal 2, TLRuby::TUI::Cells.width("🏳️‍🌈")
    assert_equal "1️⃣", TLRuby::TUI::Cells.terminal_text("1️⃣")
    rendered = TLRuby::TUI::Cells.line([["📊 [ACP] · 🛠️ Tool · ⚙️ SysPrompt", :dim]])
    refute_includes rendered.spans.first.content, "\uFE0F"

    # 2. Auto session title generation & updates as messages accumulate, respecting manual /name.
    Dir.mktmpdir do |dir|
      store = TLRuby::Session::Store.memory(cwd: dir)
      motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
      app = TLRuby::TUI::App.new(cwd: dir, model: "test-model", thinking: "off", motion: motion)
      app.instance_variable_set(:@session, store)

      store.append({ "type" => "message", "message" => { "role" => "user", "content" => "보코더 mel 규약 점검해줘" } })
      app.send(:auto_name_session)
      first_title = store.name
      assert_equal "보코더 mel 규약 점검해줘", first_title

      store.append({ "type" => "message", "message" => { "role" => "user", "content" => "계속" } })
      store.append({ "type" => "message", "message" => { "role" => "user", "content" => "마크다운 코드 펜스 렌더링 고쳐줘" } })
      app.send(:auto_name_session)
      second_title = store.name
      refute_equal first_title, second_title
      assert_includes second_title, "·"

      # 4 substantive prompts refresh the title with opening -> latest focus.
      store.append({ "type" => "message", "message" => { "role" => "user", "content" => "VS16 이모지 잔상 제거" } })
      store.append({ "type" => "message", "message" => { "role" => "user", "content" => "세션 타이틀 자동 업데이트 추가" } })
      app.send(:auto_name_session)
      fourth_title = store.name
      refute_equal second_title, fourth_title
      assert_includes fourth_title, "→"

      # Manual /name must never be overwritten by subsequent auto-naming.
      store.rename("수동 지정 타이틀")
      4.times do |i|
        store.append({ "type" => "message", "message" => { "role" => "user", "content" => "추가 요청 #{i + 1} 상세 내용" } })
      end
      app.send(:auto_name_session)
      assert_equal "수동 지정 타이틀", store.name
    end
  end

  # Naming reads every prompt: done for each message, a long session took minutes to open.
  def test_a_reopened_conversation_is_named_once_however_long_it_is
    Dir.mktmpdir do |dir|
      store = TLRuby::Session::Store.memory(cwd: dir)
      20.times do |number|
        store.append({ "type" => "message", "message" => { "role" => "user", "content" => "fix the parser #{number}" } })
        store.append({ "type" => "message", "message" => { "role" => "assistant", "stopReason" => "stop", "model" => "m",
                                                           "content" => [{ "type" => "text", "text" => "done #{number}" }] } })
      end
      named = 0
      store.define_singleton_method(:auto_name!) { (named += 1) && super() }
      app = TLRuby::TUI::App.new(cwd: dir, model: "m", thinking: "off", motion: TLRuby::TUI::Motion.new({}))
      app.instance_variable_set(:@session, store)
      app.send(:replay, store.branch)

      assert_equal 1, named
      assert_includes store.name, "fix the parser 19"
    end
  end

  def test_mouse_basic_and_extended_protocols_and_full_click_support
    # 1. Screen enables both basic (?1000/?1002) and extended (?1015/?1006) mouse protocols.
    assert_includes TLRuby::TUI::Screen::MOUSE_ON, "\e[?1000h"
    assert_includes TLRuby::TUI::Screen::MOUSE_ON, "\e[?1002h"
    assert_includes TLRuby::TUI::Screen::MOUSE_ON, "\e[?1015h"
    assert_includes TLRuby::TUI::Screen::MOUSE_ON, "\e[?1006h"
    assert_includes TLRuby::TUI::Screen::MOUSE_OFF, "\e[?1006l"
    assert_includes TLRuby::TUI::Screen::MOUSE_OFF, "\e[?1000l"

    # 2. Editor click places cursor accurately (including Korean 2-cell width & multi-line).
    editor = TLRuby::TUI::Editor.new
    editor.resize(40, 10)
    editor.replace("hello world\n가나다라")
    editor.window(4)
    assert editor.click(6, 0)
    assert_equal [0, 6], editor.cursor
    assert editor.click(4, 1) # "가나" = 4 cells -> col 2
    assert_equal [1, 2], editor.cursor

    # 3. Picker click_row selects exact item skipping heading & search rows.
    items = [
      TLRuby::TUI::Picker::Item.new(value: :a, title: "Alpha"),
      TLRuby::TUI::Picker::Item.new(value: :b, title: "Beta"),
      TLRuby::TUI::Picker::Item.new(value: :c, title: "Gamma")
    ]
    picker = TLRuby::TUI::Picker.new(items, heading: "Pick one", search: true)
    picker.resize(40, 10)
    picker.rows # row 0=heading, row 1=search, row 2=Alpha, row 3=Beta, row 4=Gamma
    assert_nil picker.click_row(0)
    assert_nil picker.click_row(1)
    assert_equal :chosen, picker.click_row(3)
    assert_equal :b, picker.selected.value

    # 4. Popup::Question clicks confirm choice directly and wheel moves selection.
    picked = nil
    keys = TLRuby::TUI::Keybindings.new
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
    q = TLRuby::TUI::Popup::Question.new(
      "Approve?", "Run command?", items, safe: :a, keys: keys, effects: effects, mouse: true
    ) { |v| picked = v }
    t = Ratatui::Terminal.test(60, 20)
    t.draw { |f| q.draw(f, 20) }
    foot_top = q.instance_variable_get(:@foot_top)
    refute_nil foot_top
    res = q.mouse({ type: :mouse, action: :down, button: :left, column: 4, row: foot_top + 2, modifiers: [] }, 1.0)
    assert_equal :close, res
    q.closed
    assert_equal :c, picked

    # 5. Basic X10 release (button: nil) works for bottom indicator click.
    sb = TLRuby::TUI::Scrollback.new(->(line, w) { TLRuby::TUI::Cells.layout(line, w, :dark) })
    sb.append(Array.new(40) { |i| TLRuby::TUI::Scrollback::Line.new(runs: [["line #{i}", :text]], kind: :text) })
    sb.resize(40, 10)
    sb.page_up(10)
    refute sb.following?
    mouse = TLRuby::TUI::Mouse.new(sb, enabled: true, width: ->(c) { TLRuby::TUI::Cells.width(c) })
    areas = TLRuby::TUI::Mouse::Areas.new(conversation: 10, columns: 40, indicator: [9, 20..38])
    mouse.draw(sb.shown, areas)
    mouse.handle({ type: :mouse, action: :down, button: :left, column: 25, row: 9, modifiers: [] }, 1.0)
    res_up = mouse.handle({ type: :mouse, action: :up, button: nil, column: 25, row: 9, modifiers: [] }, 1.1)
    refute_nil res_up
    assert sb.following?
  end

  def test_streamed_table_draws_progressively_and_replaces_in_place_on_finalize
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
    conv = TLRuby::TUI::Conversation.new(effects, mouse: true)
    entry = conv.transcript.said(:assistant)

    # Stream chunk by chunk: table grows progressively without closing bottom border
    chunks = [
      "Result:\n| Name | Val |\n",
      "| --- | ---: |\n",
      "| A | 1 |\n",
      "| LongerName | 42"
    ]
    buf = +""
    chunks.each do |c|
      buf << c
      entry.update(buf.dup)
    end

    streaming_text = conv.rows(80, 20).map { |r| r.map(&:first).join }.join("\n")
    assert_includes streaming_text, "┌─"
    assert_includes streaming_text, "LongerName"
    refute_includes streaming_text, "└─"

    # Final completed message replaces the streamed block in-place cleanly
    final_msg = "Result:\n| Name | Val |\n| --- | ---: |\n| A | 1 |\n| LongerName | 42 |\n"
    entry.finalize(final_msg)
    conv.transcript.finish_reply { final_msg }

    final_text = conv.rows(80, 20).map { |r| r.map(&:first).join }.join("\n")
    assert_includes final_text, "┌─"
    assert_includes final_text, "└─"
    assert_includes final_text, "│ Name       │ Val │"
    assert_includes final_text, "│ LongerName │  42 │"
  end

  def test_active_user_processing_state_prompt_drag_and_file_drop_references
    # 1. Active user message shows processing indicator ONCE (first line only) & settles cleanly on finish_reply.
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
    conv = TLRuby::TUI::Conversation.new(effects, mouse: true)
    conv.transcript.said(:user, "질문 처리 테스트\n두 번째 줄\n세 번째 줄\n", processing: true)
    active_text = conv.rows(80, 12).map { |r| r.map(&:first).join }.join("\n")
    assert_equal 1, active_text.scan(/[◈◇]/).size
    refute_includes active_text, "processing"
    assert_includes active_text, "두 번째 줄"
    assert_includes active_text, "세 번째 줄"

    conv.transcript.said(:assistant, "답변 완료\n")
    conv.transcript.finish_reply { "답변 완료" }
    settled_text = conv.rows(80, 12).map { |r| r.map(&:first).join }.join("\n")
    refute_match(/[◈◇]/, settled_text)
    assert_includes settled_text, "질문 처리 테스트"
    assert_includes settled_text, "답변 완료"

    # 2. Prompt box supports drag selection & cell highlight range.
    editor = TLRuby::TUI::Editor.new
    editor.resize(40, 10)
    editor.replace("alpha beta gamma")
    editor.window(4)
    assert editor.drag_start(6, 0)
    assert editor.drag_move(10, 0)
    assert_equal [6, 10], editor.selected_cells(0)
    assert_equal "beta", editor.drag_end

    # 3. Codex-style drag-and-drop attaches both non-image files (as @ref) and images.
    Dir.mktmpdir do |dir|
      code_file = File.join(dir, "sample.rb")
      spaced_file = File.join(dir, "my notes.md")
      File.write(code_file, "puts 1\n")
      File.write(spaced_file, "# hi\n")

      dropped = TLRuby::TUI::Paste.dropped_paths("#{code_file}\nfile://#{spaced_file.gsub(" ", "%20")}", cwd: dir)
      refute_nil dropped
      assert_equal 2, dropped.size
      assert_equal :file, dropped[0][0]
      assert_equal "sample.rb", dropped[0][2]
      assert_equal "my notes.md", dropped[1][2]

      taken = TLRuby::TUI::Paste.load_dropped(dropped)
      TLRuby::TUI::Paste.put(editor, taken)
      editor.window(4)
      assert_equal 2, editor.files.size
      expanded = editor.expanded(editor.text)
      assert_includes expanded, "@sample.rb"
      assert_includes expanded, "@my notes.md"
    end
  end

  def test_bypass_permissions_env_flows_through_config_choice_and_policy
    require "tlruby/cli/args"
    require "tlruby/cli/choice"
    require "tlruby/config"
    require "tlruby/tools/policy"

    Dir.mktmpdir do |dir|
      cfg_env = TLRuby::Config.load(home: dir, cwd: dir, env: { "TLRUBY_BYPASS_PERMISSIONS" => "1" }, folder: dir)
      assert_equal true, cfg_env.bypass_permissions

      File.write(File.join(dir, "settings.json"), '{"bypassPermissions": true}')
      cfg_file = TLRuby::Config.load(home: dir, cwd: dir, env: {}, folder: dir)
      assert_equal true, cfg_file.bypass_permissions

      cfg_override_off = TLRuby::Config.load(home: dir, cwd: dir, env: { "TLRUBY_BYPASS_PERMISSIONS" => "0" }, folder: dir)
      assert_equal false, cfg_override_off.bypass_permissions

      args = TLRuby::CLI::Args.parse([])
      choice = TLRuby::CLI::Choice.new(args, config: cfg_env, cwd: dir, tools: [], warnings: StringIO.new)
      policy = choice.policy(Object.new, session: nil, notice: ->(_) {}, confirm: nil)
      assert_equal true, policy.bypass?

      prev = ENV["TLRUBY_BYPASS_PERMISSIONS"]
      begin
        ENV["TLRUBY_BYPASS_PERMISSIONS"] = "1"
        direct = TLRuby::Tools::Policy.new(cwd: dir, folder: dir, session_id: -> { "s1" })
        assert_equal true, direct.bypass?
        explicit_off = TLRuby::Tools::Policy.new(cwd: dir, folder: dir, session_id: -> { "s1" }, bypass: false)
        assert_equal false, explicit_off.bypass?
      ensure
        ENV["TLRUBY_BYPASS_PERMISSIONS"] = prev
      end
    end
  end

  def test_expanded_tool_avoids_duplicate_command_when_header_fits_and_fills_more_bg
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
    conv = TLRuby::TUI::Conversation.new(effects, mouse: true)
    cmd = "cd /Users/gglee/project && ls -la && echo hello_world_from_long_command"
    conv.rows(200, 20)
    tool = conv.transcript.tool("bash", { "command" => cmd })
    tool.finish(TLRuby::Tools::Result.text("out_line\n"), false)
    conv.transcript.toggle_block(tool.block) # expand

    rendered = tool.lines.map { |l| l.runs.map(&:first).join }
    occurrences = rendered.count { |line| line.include?(cmd) }
    assert_equal 1, occurrences, "command fitting in header must not be duplicated in whole_call"

    # Continuation :more rows inherit the terminal background (no forced tool fill).
    more_line = TLRuby::TUI::Scrollback::Line.new(runs: [["continued", :output]], kind: :more, indent: 2)
    laid = TLRuby::TUI::Cells.layout(more_line, 40, :dark)
    assert laid.first.all? { |_, style| !style.is_a?(Ratatui::Style) || style.bg.nil? }
  end

  def test_wide_status_line_right_aligns_model_and_cache_steadily
    status = TLRuby::TUI::StatusLine.new(cwd: "/tmp/project", model: "claude-opus-4-6", thinking: "high")
    usage = TLRuby::LLM::Usage.new
    usage.input = 12_000
    usage.output = 800
    usage.cache_read = 9500
    status.add(usage)

    width = 120
    idle_text = status.line(width, []).spans.map(&:content).join
    short_lead = [Ratatui::Span.raw("Thinking 2s")]
    long_lead = [Ratatui::Span.raw("Running bash · echo hello_world")]
    short_text = status.line(width, short_lead).spans.map(&:content).join
    long_text = status.line(width, long_lead).spans.map(&:content).join

    # All three rows span the full width and end with the exact same right-aligned suffix.
    assert_equal width, TLRuby::TUI::Cells.of(idle_text)
    assert_equal width, TLRuby::TUI::Cells.of(short_text)
    assert_equal width, TLRuby::TUI::Cells.of(long_text)
    assert idle_text.end_with?("R9.5k")
    assert short_text.end_with?("R9.5k")
    assert long_text.end_with?("R9.5k")
    assert_equal idle_text.index("claude-opus-4-6"), short_text.index("claude-opus-4-6")
    assert_equal idle_text.index("claude-opus-4-6"), long_text.index("claude-opus-4-6")

    # On narrow screens, idle stays left-aligned as before.
    narrow_idle = status.line(60, []).spans.map(&:content).join
    refute narrow_idle.start_with?(" ")
  end

  def test_assistant_messages_never_fold_or_toggle_on_click_while_tools_and_thinking_do
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "TERM" => "xterm-256color" }))
    transcript = TLRuby::TUI::Transcript.new(effects)

    # Long assistant message (30 lines) must NEVER be foldable or folded, even when crowded.
    assistant = transcript.said(:assistant)
    long_text = (1..30).map { |i| "Assistant line #{i}" }.join("\n")
    assistant.update(long_text)
    transcript.finish_reply { long_text }

    4.times do |i|
      t = transcript.tool("bash", { "command" => "echo #{i}" })
      t.finish(TLRuby::Tools::Result.text((1..12).map { |n| "out #{i}-#{n}" }.join("\n")), false)
    end

    assert transcript.crowded?
    refute assistant.foldable?, "Assistant messages must not be foldable"
    refute assistant.folded?, "Assistant messages must not auto-fold when crowded"
    refute transcript.toggle_block(assistant.block), "Clicking/dragging an assistant message must not collapse it"
    assert_includes assistant.lines.map { |l| l.runs.map(&:first).join }.join("\n"), "Assistant line 30"

    # Thinking blocks remain foldable and toggleable.
    thinking = transcript.said(:thinking)
    thinking.update("step 1\nstep 2")
    assert thinking.foldable?
    assert thinking.folded?
    assert transcript.toggle_block(thinking.block)
    refute thinking.folded?
  end

  def test_thinking_and_tool_elapsed_time_displays
    assert_equal "0.4s", TLRuby::TUI::Effects.format_duration(0.42, precise: true)
    assert_equal "4s", TLRuby::TUI::Effects.format_duration(4.0, precise: true)
    assert_equal "4.2s", TLRuby::TUI::Effects.format_duration(4.2, precise: true)
    assert_equal "12s", TLRuby::TUI::Effects.format_duration(12.4, precise: true)
    assert_equal "1m 05s", TLRuby::TUI::Effects.format_duration(65.0, precise: true)
    assert_equal "5s", TLRuby::TUI::Effects.format_duration(5.9, precise: false)
    assert_equal "1m 05s", TLRuby::TUI::Effects.format_duration(65.9, precise: false)

    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "TERM" => "xterm-256color" }))
    transcript = TLRuby::TUI::Transcript.new(effects)

    # 1. Thinking shows live elapsed time while streaming, then "Thought for Xs" when finalized.
    transcript.shown(100, 24, at: 13.4)
    thinking = transcript.said(:thinking, began: 10.0)
    thinking.update("checking options\ncomparing paths")
    live_text = thinking.lines.map { |l| l.runs.map(&:first).join }.join("\n")
    assert_includes live_text, "◇Thinking 3s…"

    thinking.finalize("checking options\ncomparing paths", ended: 14.2)
    done_text = thinking.lines.map { |l| l.runs.map(&:first).join }.join("\n")
    assert_includes done_text, "◇Thought for 4.2s"

    # Expanded thinking keeps the duration heading visible too.
    assert transcript.toggle_block(thinking.block)
    expanded_text = thinking.lines.map { |l| l.runs.map(&:first).join }.join("\n")
    assert_includes expanded_text, "◇Thought for 4.2s"

    # 2. Tool header shows running seconds (integer) and completed duration (precise).
    tool = transcript.tool("bash", { "command" => "sleep 2" }, began: 20.0)
    assert tool.moving?(21.5)
    assert_includes tool.header(24.8).runs.map(&:first).join, "run 4s"

    tool.finish(TLRuby::Tools::Result.text("ok"), false, ended: 22.3)
    assert_includes tool.header(23.0).runs.map(&:first).join, "ran 2.3s"
  end

  def test_stale_todo_is_detected_flagged_in_panel_and_resurfaced_to_model
    store = TLRuby::Session::Store.memory(cwd: Dir.pwd)
    board = TLRuby::Todo::Board.new
    board.attach(store)
    board.write([
      { "text" => "first step", "status" => "completed" },
      { "text" => "second step", "status" => "in_progress" }
    ])
    assert_equal 0, TLRuby::Todo.prompts_since_update(store.branch)
    refute board.stale?

    # Two user prompts without updating the list (ignoring system-note wrappers).
    store.record(TLRuby::LLM::UserMessage.new(content: "first follow-up"))
    store.record(TLRuby::Note.about("Work is open"))
    store.record(TLRuby::LLM::UserMessage.new(content: "second follow-up"))
    assert_equal 2, TLRuby::Todo.prompts_since_update(store.branch)

    # Reopening the session detects the stale list and flags TodoPanel header.
    reopened = TLRuby::Todo::Board.new
    reopened.attach(store)
    assert reopened.stale?
    assert_equal 2, reopened.stale_prompts
    header = TLRuby::TUI::TodoPanel.rows(reopened.list, width: 80, room: 6, stale: reopened.stale?).first.map(&:first).join
    assert_includes header, "· stale"

    # Notes#behind sends the stale reconciliation reminder ONCE (when the model
    # has not yet been warned about the stale list), then stays quiet on later
    # turns to avoid wasting tokens.
    pipeline = Struct.new(:tools).new([TLRuby::Tools::Todo.new(reopened)])
    guard = TLRuby::Agent::TodoGuard.new(reopened)
    notes = TLRuby::Agent::Notes.new(pipeline: pipeline, todo: guard, session: store)
    msg = TLRuby::LLM::UserMessage.new(content: "continue")
    prior_work = TLRuby::Note.about("Work is open. The to-do list:\n- #2 [in_progress] second step")
    first_note = notes.behind([msg], [prior_work], midway: false)
    refute_nil first_note
    assert_includes first_note.content, "not been updated for 2 user prompts"
    assert_includes first_note.content, TLRuby::Agent::Notes::STALE_MARKER

    # Once the stale warning is already in history, do not repeat it within 15 minutes.
    assert_nil notes.behind([msg], [prior_work, first_note], midway: false)

    # After 15 minutes with no todo update, send a periodic reminder again.
    old_ts = (Time.now - (TLRuby::Todo::STALE_REMIND_INTERVAL + 60)).utc.iso8601
    store.entries.each do |entry|
      entry["timestamp"] = old_ts if entry["customType"] == TLRuby::Todo::KIND
    end
    notes.instance_variable_set(:@last_stale_remind_at, Time.now - (TLRuby::Todo::STALE_REMIND_INTERVAL + 60))
    periodic = notes.behind([msg], [prior_work, first_note], midway: false)
    refute_nil periodic
    assert_includes periodic.content, TLRuby::Agent::Notes::STALE_MARKER
    assert_includes periodic.content, "unchanged)"

    # Updating the list clears the stale flag immediately.
    reopened.mark(2, "completed")
    refute reopened.stale?
  end

  def test_nested_and_multi_backtick_inline_code_rendering
    cases = [
      ["**`bottom_non_empty_lines(n)`**", [["bottom_non_empty_lines(n)", :inline]]],
      ["*`bottom_non_empty_lines(n)`*", [["bottom_non_empty_lines(n)", :inline]]],
      ["~~`bottom_non_empty_lines(n)`~~", [["bottom_non_empty_lines(n)", :inline]]],
      ["[`bottom_non_empty_lines(n)`](file:///a.rb)",
       [["bottom_non_empty_lines(n)", :inline], [" (file:///a.rb)", :dim]]],
      ["**이것은 `bottom_non_empty_lines(n)` 함수입니다**",
       [["이것은 ", :strong], ["bottom_non_empty_lines(n)", :inline], [" 함수입니다", :strong]]],
      ["`` `bottom_non_empty_lines(n)` ``", [["`bottom_non_empty_lines(n)`", :inline]]]
    ]
    cases.each do |input, expected|
      runs, _indent = TLRuby::TUI::Markdown.render_lines([input]).first
      assert_equal expected, runs, "input: #{input}"
    end
  end

  def test_tool_lists_are_sorted_deterministically_for_prompt_caching
    require "tlruby/llm/anthropic"
    require "tlruby/llm/openai_responses"
    require "tlruby/llm/openai_completions"
    fake = Struct.new(:name, :description, :parameters)
    unsorted = [fake.new("mcp__z__run", "z", {}), fake.new("read", "r", {}), fake.new("bash", "b", {}),
                fake.new("mcp__a__ping", "a", {})]
    expected_names = %w[bash mcp__a__ping mcp__z__run read]

    anthropic_tools = TLRuby::LLM::Anthropic::Payload.send(:tools, unsorted)
    assert_equal expected_names, anthropic_tools.map { |t| t[:name] }
    assert_equal [nil, nil, nil, { type: "ephemeral" }],
                 anthropic_tools.map { |t| t[:cache_control] }

    responses = TLRuby::LLM::OpenAIResponses.allocate
    assert_equal expected_names, responses.send(:tools, unsorted).map { |t| t[:name] }

    completions = TLRuby::LLM::OpenAICompletions.allocate
    assert_equal expected_names, completions.send(:tools, unsorted).map { |t| t[:function][:name] }

    pipeline = TLRuby::Tools::Pipeline.new(Struct.new(:tools).new(unsorted))
    assert_equal expected_names, pipeline.tools.map(&:name)
  end

  def test_processing_user_row_shows_orange_block_and_settled_omits_it
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    active_rows = TLRuby::TUI::Cells.user_rows([["hello", :text]], 40, :dark, active: true, badge: true, at: 0.0)
    first_active = active_rows.first.map(&:first).join
    assert_includes first_active, "▌"
    assert_includes first_active, "◈"
    refute_includes first_active, "processing"

    pulsed_rows = TLRuby::TUI::Cells.user_rows([["hello", :text]], 40, :dark, active: true, badge: true, at: 0.8)
    assert_includes pulsed_rows.first.map(&:first).join, "◇"

    settled_rows = TLRuby::TUI::Cells.user_rows([["hello", :text]], 40, :dark, active: false, badge: false)
    refute_includes settled_rows.first.map(&:first).join, "▌"

    settled_plain = TLRuby::TUI::Cells.user_rows([["hello", :text]], 40, nil, active: false, badge: false)
    refute_includes settled_plain.first.map(&:first).join, "▌"

    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }))
    done_marker = effects.marker(:done, at: nil, began: nil, ended: nil)
    assert_equal ["◆", " ", "ran"], done_marker.map(&:content)
    assert_equal 5, effects.marker_width(:done)
    refute effects.marker_moves?(:done, at: 1.1, began: 1.0, ended: 1.05)
    assert_equal "◆ run", effects.marker(:running, at: nil, began: nil, ended: nil).map(&:content).join
    refute_nil TLRuby::TUI::Theme.fetch(:word_done).bg
    refute_nil TLRuby::TUI::Theme.fetch(:word_running).bg
    # Done pill uses settled wine (distinct from green), with static wine gem.
    assert_match(/#4A1224/i, TLRuby::TUI::Theme.fetch(:word_done).bg.inspect)
    assert_match(/#CC4A60/i, done_marker.first.style.fg.inspect)
  end

  def test_gem_icon_small_uses_matching_geometric_diamond
    assert_equal "◆", TLRuby::TUI::GemIcon::SMALL.symbol
    assert_equal 1, Ratatui::Span.raw(TLRuby::TUI::GemIcon::SMALL.symbol).width
  end

  def test_subagent_tray_stays_expanded_while_viewing_and_includes_main_row
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    tray = TLRuby::TUI::SubagentTray.new
    tray.record_start("t1", { "assignment" => "investigate cache", "model" => "MiniMax-M3.1-Flash" }, at: 10.0)

    # Collapsed 1-line strip in main session.
    main_rows = tray.rows(100, at: 11.0, effects_enabled: false)
    assert_equal 1, main_rows.size

    # Entering a subagent keeps the tray expanded and puts Main at row 0.
    assert tray.open_session("t1")
    assert tray.viewing?
    viewing_rows = tray.rows(100, at: 12.0, effects_enabled: false)
    assert_operator viewing_rows.size, :>=, 3
    viewing_text = viewing_rows.map { |line| line.spans.map(&:content).join }.join("\n")
    assert_includes viewing_text, "◆ Main"
    assert_includes viewing_text, "investigate cache"

    # Selecting row 0 (Main) returns to main session and collapses the tray again.
    main_entry = tray.select_visible_row(0)
    assert_equal TLRuby::TUI::SubagentTray::MAIN_ID, main_entry.id
    refute tray.stop(main_entry.id)
    assert tray.open_session(main_entry.id)
    refute tray.viewing?
    assert_equal 1, tray.rows(100, at: 13.0, effects_enabled: false).size
  end

  def test_subagent_dismiss_and_clear_completed
    tray = TLRuby::TUI::SubagentTray.new
    tray.record_start("t1", { "assignment" => "done task" }, at: 1.0)
    tray.record_end("t1", TLRuby::Tools::Result.text("ok"), false, at: 2.0)
    tray.record_start("t2", { "assignment" => "failed task" }, at: 1.0)
    tray.record_end("t2", TLRuby::Tools::Result.text("boom", is_error: true), true, at: 2.0)
    tray.record_start("t3", { "assignment" => "running task" }, at: 1.0)

    # Dismissing the currently viewed subagent returns to main.
    assert tray.open_session("t1")
    assert tray.dismiss("t1")
    refute tray.viewing?
    assert_equal %w[t2 t3], tray.entries.map(&:id)
    refute tray.dismiss(TLRuby::TUI::SubagentTray::MAIN_ID)

    # dismiss_completed removes only completed/failed entries, leaving running ones.
    assert_equal 1, tray.dismiss_completed
    assert_equal %w[t3], tray.entries.map(&:id)
  end

  def test_stale_todo_reminder_skips_when_waiting_on_background_subagents
    store = TLRuby::Session::Store.memory(cwd: Dir.pwd)
    board = TLRuby::Todo::Board.new
    board.attach(store)
    board.write([{ "text" => "review patch", "status" => "in_progress" }])
    store.record(TLRuby::LLM::UserMessage.new(content: "follow-up 1"))
    store.record(TLRuby::LLM::UserMessage.new(content: "follow-up 2"))

    child_row = Struct.new(:state).new(:running)
    active_children = Struct.new(:rows).new([child_row])
    pipeline = Struct.new(:tools).new([TLRuby::Tools::Todo.new(board)])
    guard = TLRuby::Agent::TodoGuard.new(board)
    notes = TLRuby::Agent::Notes.new(pipeline: pipeline, todo: guard, session: store, children: active_children)

    assert notes.waiting_on_children?
    msg = TLRuby::LLM::UserMessage.new(content: "waiting")
    prior_work = TLRuby::Note.about("Work is open. The to-do list:\n- #1 [in_progress] review patch")
    note = notes.behind([msg], [prior_work], midway: false)
    refute_includes note.content, TLRuby::Agent::Notes::STALE_MARKER if note
  end

  def test_doom_loop_detects_repetition_and_runaway_thinking_and_subagent_staleness
    require "tlruby/agent/doom_loop"

    # 1. Repeated thinking phrase loop (common in quantized models).
    doom = TLRuby::Agent::DoomLoop.new(repeat_count: 4, check_interval: 10)
    phrase = "Let me reconsider this step again. "
    4.times { doom.feed_thinking(phrase) }
    assert doom.tripped?
    assert_equal :repetition, doom.verdict.kind
    assert_includes doom.verdict.reason, "thinking loop"

    # 2. Runaway thinking without output or tool calls.
    thinking_only = TLRuby::Agent::DoomLoop.new(max_thinking_chars: 200)
    thinking_only.feed_thinking("x" * 200)
    assert thinking_only.tripped?
    assert_equal :runaway_thinking, thinking_only.verdict.kind

    # 3. SubagentTray marks idle running subagent as stale and repeated output as doom-loop.
    tray = TLRuby::TUI::SubagentTray.new
    tray.record_start("s1", { "assignment" => "idle worker" }, at: 10.0)
    assert_includes tray.entries(at: 200.0).first.status, "Stale"

    tray.record_start("s2", { "assignment" => "looping worker" }, at: 10.0)
    tray.record_partial("s2", TLRuby::Tools::Result.text(phrase * 4), at: 15.0)
    assert_equal "Doom-loop", tray.entries(at: 16.0).find { |e| e.id == "s2" }.status
  end

  def test_hot_reload_reloads_changes_gates_syntax_and_breaks_loops
    require "tmpdir"
    require "tlruby/hot_reload"

    Dir.mktmpdir do |dir|
      file = File.join(dir, "sample.rb")
      File.write(file, "VALUE = 1\n")
      reloaded_sources = []
      notices = []
      reloader = TLRuby::HotReload.new(
        roots: [dir],
        min_interval: 0.0,
        window_seconds: 10.0,
        max_reloads: 3,
        max_total_reloads: 10,
        cooldown_seconds: 30.0,
        on_notify: ->(msg) { notices << msg },
        loader: ->(_path, src) { reloaded_sources << src }
      )

      # Baseline scan records initial digest without reloading.
      assert_empty reloader.check!(now: 1.0, force: true).reloaded

      # Syntax error is quarantined without invoking loader or crashing.
      File.write(file, "def broken(\n")
      bad = reloader.check!(now: 2.0, force: true)
      assert_equal [file], bad.failed
      assert_empty reloaded_sources
      # Same broken digest is skipped on subsequent checks.
      assert_empty reloader.check!(now: 3.0, force: true).failed

      # Valid edits reload up to max_reloads (3), then 4th edit trips the circuit breaker.
      3.times do |i|
        File.write(file, "VALUE = #{i + 2}\n")
        assert_equal [file], reloader.check!(now: 4.0 + i, force: true).reloaded
      end
      File.write(file, "VALUE = 99\n")
      tripped = reloader.check!(now: 7.0, force: true)
      assert_equal [file], tripped.quarantined
      assert reloader.quarantined?(file)
      assert notices.any? { |n| n.include?("quarantined") }

      # After reset!, manual recovery works again.
      reloader.reset!
      refute reloader.quarantined?(file)
    end
  end

  def test_model_question_wraps_long_options_supports_multi_select_and_notes
    require "tlruby/tui/model_question"
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    long_opt = "첫 번째 옵션은 아주 긴 설명 문장을 포함하고 있어서 한 줄에 다 들어가지 않고 여러 줄로 자연스럽게 줄바꿈되어야 합니다"
    second_opt = "두 번째 옵션입니다"
    answered = nil
    keys = TLRuby::TUI::Keybindings.new
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }))
    q = TLRuby::TUI::Popup::ModelQuestion.new(
      "어떤 방식을 적용할까요?",
      [long_opt, second_opt],
      false,
      keys: keys,
      effects: effects,
      mouse: true
    ) { |val| answered = val }

    # 1. Long option wraps across multiple lines without ellipsis truncation.
    rows = q.send(:below_rule, 40, 20)
    joined = rows.map { |r| r.map(&:first).join }.join("\n")
    refute_includes joined, "…"
    assert_includes joined, "자연스럽게"
    assert_includes joined, "줄바꿈되어야 합니다"
    assert_includes joined, "Add note"
    assert_includes joined, "Type an answer"
    assert_operator rows.size, :>, 4

    # 2. Space enables multi-select even when originally single-select.
    q.instance_variable_set(:@drawn, true)
    assert_equal :handled, q.key(:space, [], " ")
    assert_equal :handled, q.key(:down, [], nil)
    assert_equal :handled, q.key(:space, [], " ")

    # 3. `n` opens inline note editor; Enter saves note and returns to choices.
    assert_equal :handled, q.key("n", [], "n")
    "우선 로컬에서만 테스트".each_grapheme_cluster { |ch| q.key(ch, [], ch) }
    assert_equal :handled, q.key(:enter, [], nil)

    # 4. Confirming returns all checked options plus the attached note.
    assert_equal :close, q.key(:enter, [], nil)
    q.closed
    assert_equal [long_opt, second_opt, "Note: 우선 로컬에서만 테스트"], answered
  end

  def test_table_rows_clip_cleanly_instead_of_wrapping_on_resize
    source = [
      "| 컬럼 이름 | 아주 긴 설명 내용입니다 | 비고 |",
      "| --- | --- | --- |",
      "| alpha | resize test with wide content across cells | ok |"
    ]
    rendered = TLRuby::TUI::Markdown.render_lines(source)
    scroll_lines = rendered.map { |runs, indent| TLRuby::TUI::Scrollback::Line.new(runs: runs, indent: indent) }

    # Narrow terminal (32 cols): every table row stays strictly 1 visual line (never wrapped/scrambled).
    narrow_rows = scroll_lines.flat_map { |line| TLRuby::TUI::Cells.layout(line, 32) }
    assert_equal scroll_lines.size, narrow_rows.size
    narrow_rows.each do |row|
      assert_operator TLRuby::TUI::Cells.of(row.map(&:first).join), :<=, 32
    end

    # Widening back (120 cols) restores the complete unclipped table intact.
    wide_rows = scroll_lines.flat_map { |line| TLRuby::TUI::Cells.layout(line, 120) }
    wide_text = wide_rows.map { |row| row.map(&:first).join }.join("\n")
    assert_includes wide_text, "resize test with wide content across cells"
  end

  def test_copying_rendered_tables_and_code_fences_converts_to_markdown
    rendered_table = [
      "┌───────┬────────┐",
      "│ name  │ value  │",
      "├───────┼────────┤",
      "│ alpha │ 123    │",
      "└───────┴────────┘"
    ].join("\n")
    expected_table = "| name | value |\n| --- | --- |\n| alpha | 123 |"
    assert_equal expected_table, TLRuby::TUI::Markdown.to_markdown(rendered_table)

    rendered_code = [
      "╭─ ruby ────────────────",
      "│ puts \"hi\"",
      "╰───────────────────────"
    ].join("\n")
    expected_code = "```ruby\nputs \"hi\"\n```"
    assert_equal expected_code, TLRuby::TUI::Markdown.to_markdown(rendered_code)

    plain = "plain text without box drawing"
    assert_equal plain, TLRuby::TUI::Markdown.to_markdown(plain)
  end

  def test_consecutive_completed_tools_collapse_into_summary_row
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }))
    transcript = TLRuby::TUI::Transcript.new(effects)

    %w[read read grep bash].each_with_index do |name, i|
      args = name == "bash" ? { "command" => "echo done" } : { "path" => "file#{i}.rb" }
      tool = transcript.tool(name, args, began: 10.0 + i)
      tool.finish(TLRuby::Tools::Result.text("output #{i}"), false, ended: 10.5 + i)
    end

    transcript.shown(100, 30, at: 15.0)
    collapsed = transcript.shown(100, 30, at: 16.0).map { |r| r.runs.map(&:first).join }.join("\n")
    assert_includes collapsed, "  └─ ▸ 3 tools called (read ×2, grep)"
    assert_includes collapsed, "echo done"

    # Ctrl+O (toggle_expanded) restores all individual tools immediately.
    transcript.toggle_expanded
    expanded = transcript.shown(100, 30, at: 15.0).map { |r| r.runs.map(&:first).join }.join("\n")
    refute_includes expanded, "tools called ("
    assert_includes expanded, "file0.rb"
    assert_includes expanded, "file1.rb"
    assert_includes expanded, "file2.rb"
    assert_includes expanded, "echo done"
  end

  def test_claude_session_markup_is_stripped_and_summarized_outside_code_fences
    require "tlruby/claude_markup"
    raw = <<~TEXT
      <system-reminder>
      internal reminder that should not appear
      </system-reminder>
      <command-name>/review</command-name>
      <command-args>HEAD~1</command-args>
      <task-notification>
      <task-id>bg-123</task-id>
      <status>completed</status>
      <summary>Build finished cleanly</summary>
      <output-file>/tmp/out.log</output-file>
      </task-notification>
      <local-command-stdout>OK</local-command-stdout>
      ```xml
      <system-reminder>keep literal inside code fence</system-reminder>
      ```
    TEXT

    cleaned = TLRuby::ClaudeMarkup.strip(raw)
    refute_includes cleaned, "internal reminder"
    refute_includes cleaned, "<task-notification>"
    refute_includes cleaned, "bg-123"
    refute_includes cleaned, "/tmp/out.log"
    refute_includes cleaned, "<command-name>"
    assert_includes cleaned, "/review HEAD~1"
    assert_includes cleaned, "[task completed: Build finished cleanly]"
    assert_includes cleaned, "OK"
    assert_includes cleaned, "<system-reminder>keep literal inside code fence</system-reminder>"

    # Codex + AGY session markup cleanup.
    cross_raw = <<~TEXT
      <collaboration_mode>default</collaboration_mode>
      <environment_context><timezone>Asia/Seoul</timezone></environment_context>
      <codex_internal_context>hidden</codex_internal_context>
      <USER_REQUEST>
      실제 사용자 요청 내용
      </USER_REQUEST>
      <ADDITIONAL_METADATA>
      timestamp: 2026-12-29
      </ADDITIONAL_METADATA>
      <SYSTEM_MESSAGE>background task finished</SYSTEM_MESSAGE>
    TEXT
    cross_cleaned = TLRuby::ClaudeMarkup.strip(cross_raw)
    assert_equal "실제 사용자 요청 내용", cross_cleaned
  end

  def test_fill_bg_preserves_done_and_running_pill_backgrounds
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    surface = TLRuby::TUI::Cells.style(:user_dark)
    done_bg = TLRuby::TUI::Cells.style(:word_done).bg
    running_bg = TLRuby::TUI::Cells.style(:word_running).bg
    row = TLRuby::TUI::Cells.fill_bg([["$ ls  ", :tool], ["done", :word_done], ["running", :word_running]], 40, surface)
    assert_equal done_bg, row[1][1].bg
    assert_equal running_bg, row[2][1].bg
  end

  def test_named_themes_register_and_apply_full_screen_ground
    expected = %w[dracula one-dark one-light solarized solarized-light tsdh-dark tsdh-light doom-one doom-one-light]
    expected.each do |name|
      assert_includes TLRuby::ThemeName::ALL, name
      assert_includes TLRuby::TUI::Pickers::THEMES.keys, name
      ground = TLRuby::ThemeName.ground(name)
      assert_includes %i[dark light], ground
      set = TLRuby::TUI::Theme.of(ground, :truecolor, :dark, palette: name)
      assert set.palette?
      refute_nil set.fetch(:screen_ground).bg
      # Calls stand on the ground of the screen.
      assert_nil set.fetch(:"tool_#{ground}").bg
    end
  end

  def test_code_blocks_have_gradient_bg_and_tables_have_striped_bg
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }))
    transcript = TLRuby::TUI::Transcript.new(effects)
    md = <<~MD
      ```ruby
      def greet
        puts "hello"
      end
      ```

      | col1 | col2 |
      | --- | --- |
      | a | 1 |
      | b | 2 |
      | c | 3 |
    MD
    msg = transcript.said(:assistant)
    msg.finalize(md)
    kinds = msg.lines.map(&:kind)
    assert_includes kinds, :code_bg_1
    assert_includes kinds, :code_bg_2
    assert_includes kinds, :table_head
    assert_includes kinds, :table_odd
    assert_includes kinds, :table_even

    # Gradient shades are distinct but subtle; stripes alternate cleanly.
    c1 = TLRuby::TUI::Theme.fetch(:code_bg_1).bg.to_s
    c2 = TLRuby::TUI::Theme.fetch(:code_bg_2).bg.to_s
    refute_equal c1, c2
    te = TLRuby::TUI::Theme.fetch(:table_even).bg.to_s
    to = TLRuby::TUI::Theme.fetch(:table_odd).bg.to_s
    refute_equal te, to

    # Background stays strictly inside the table/code content (no left-margin or full-width right bleed).
    table_line = msg.lines.find { |l| l.kind == :table_odd }
    code_line = msg.lines.find { |l| l.kind == :code_bg_1 }
    table_rendered = TLRuby::TUI::Cells.layout(table_line, 80).first
    code_rendered = TLRuby::TUI::Cells.layout(code_line, 80).first
    assert_equal [" ", :text], table_rendered.first
    assert_equal [" ", :text], code_rendered.first
    assert_operator table_rendered.sum("") { |t, _| t }.length, :<, 40
    # As wide as the frame around the code, not as the screen.
    assert_operator code_rendered.sum("") { |t, _| t }.length, :<, 80
  end

  def test_orphaned_subagents_on_resume_are_settled_and_reported_once_to_model
    store = TLRuby::Session::Store.memory(cwd: Dir.pwd)
    store.record_subagent(action: :start, id: "sub-1", assignment: "check tests")
    store.record_subagent(action: :start, id: "sub-2", assignment: "already finished")
    store.record_subagent(action: :end, id: "sub-2", assignment: "already finished", state: :completed, text: "ok")

    tray = TLRuby::TUI::SubagentTray.new
    store.branch.each do |entry|
      tray.replay_event(entry["data"]) if entry["customType"] == TLRuby::Session::Store::SUBAGENT_EVENT
    end
    orphaned = tray.settle_replayed_orphans!
    assert_equal ["check tests"], orphaned
    sub1 = tray.find("sub-1")
    assert_equal :failed, sub1.state
    assert_includes sub1.status, "Did not finish"
    assert_equal 2, tray.dismiss_completed
    assert_empty tray.entries

    board = TLRuby::Todo::Board.new
    board.attach(store)
    board.write([{ "text" => "open work", "status" => "in_progress" }])
    pipeline = Struct.new(:tools).new([TLRuby::Tools::Todo.new(board)])
    guard = TLRuby::Agent::TodoGuard.new(board)
    notes = TLRuby::Agent::Notes.new(pipeline: pipeline, todo: guard, session: store)
    msg = TLRuby::LLM::UserMessage.new(content: "resume")
    note = notes.behind([msg], [], midway: false)
    refute_nil note
    assert_includes note.content, "1 background subagent did not finish before restart (check tests)"
  end

  def test_subagent_periodic_health_check_auto_stops_doom_loop_and_cleans_old_done
    tray = TLRuby::TUI::SubagentTray.new
    phrase = "Checking the exact same hypothesis again. "

    # 1. Doom-looping answer is auto-stopped and marked failed.
    tray.record_start("loop-1", { "assignment" => "looping reviewer" }, at: 10.0)
    tray.record_partial("loop-1", TLRuby::Tools::Result.text(phrase * 4), at: 20.0)
    report = tray.check_health!(at: 25.0)
    assert_equal ["looping reviewer"], report[:doom_loops]
    assert_equal :failed, tray.find("loop-1").state
    assert_includes tray.find("loop-1").status, "Doom-loop"

    # 2. Idle running subagent is flagged stale.
    tray.record_start("idle-1", { "assignment" => "idle reviewer" }, at: 10.0)
    report2 = tray.check_health!(at: 220.0)
    assert_equal ["idle reviewer"], report2[:stale]
    assert_includes tray.find("idle-1").status, "Stale"

    # 3. Completed subagent older than AUTO_DISMISS_AFTER_SECONDS is auto-dismissed (unless viewed).
    tray.record_start("old-1", { "assignment" => "old completed" }, at: 1.0)
    tray.record_end("old-1", TLRuby::Tools::Result.text("done"), false, at: 5.0)
    report3 = tray.check_health!(at: 400.0)
    assert_includes report3[:dismissed], "old completed"
    assert_nil tray.find("old-1")
  end

  def test_ctrl_c_quit_prompts_when_subagents_are_running
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    subagents = app.instance_variable_get(:@subagents)
    quit_queue = app.instance_variable_get(:@quit)

    subagents.record_start("bg-1", { "assignment" => "run security audit" }, at: 10.0)
    app.send(:request_quit, 0)
    assert quit_queue.empty?, "Must not quit immediately while a subagent is running"
    popups = app.instance_variable_get(:@popups)
    assert_equal 1, popups.size
    popup_title = popups.last.instance_variable_get(:@title)
    assert_equal "Subagents running", popup_title
  end

  def test_rewind_and_branch_pickers_keep_skill_calls_folded
    require "tlruby/skill_call"
    require "tlruby/tui/pickers"

    raw_skill = "#{TLRuby::SkillCall.block("guard", "/tmp/skills/guard/SKILL.md", "line 1\nline 2\nline 3")}\n\noff"
    rewind_picker = TLRuby::TUI::Pickers.rewind([["id-1", raw_skill], ["id-2", "normal prompt"]])
    rewind_titles = rewind_picker.items.map(&:title)
    assert_equal ["[skill] guard off", "normal prompt"], rewind_titles

    fork_picker = TLRuby::TUI::Pickers.forks([["id-1", raw_skill]])
    assert_equal ["[skill] guard off"], fork_picker.items.map(&:title)
  end

  def test_rewind_restores_skill_invocation_syntax_to_editor
    require "tlruby/skill_call"

    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: motion)
    raw_skill = "#{TLRuby::SkillCall.block("guard", "/tmp/skills/guard/SKILL.md", "line 1\nline 2\nline 3")}\n\noff"

    fake_live = Object.new
    def fake_live.go_back(_leaf) = [nil, [], nil]
    def fake_live.templates = nil
    app.instance_variable_set(:@live, fake_live)
    app.define_singleton_method(:leave_run) {}
    app.define_singleton_method(:take_up_session) { |*, **| }
    app.define_singleton_method(:tell_moved) { |*| }

    app.send(:move_back, nil, nil, raw_skill, rewinding: true)
    assert_equal "/guard off", app.instance_variable_get(:@editor).text
  end

  def test_running_tool_marker_uses_wine_pill_with_sparkling_gem_and_ran_label
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    effects = TLRuby::TUI::Effects.new(motion)

    spans = effects.marker(:running, at: 1.0, began: 0.5, ended: nil)
    assert_equal " run", spans[1..].map(&:content).join
    assert_equal "#6e1630", spans.last.style.bg.to_s.downcase
    assert_equal "#6e1630", spans.first.style.bg.to_s.downcase
    assert_match(/bold/i, spans.last.style.inspect)
    refute_equal spans.first.style.fg.to_s.downcase, spans.last.style.fg.to_s.downcase
  end

  def test_consecutive_tool_collapse_runs_absorb_animation
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    effects = TLRuby::TUI::Effects.new(motion)
    transcript = TLRuby::TUI::Transcript.new(effects)

    2.times do |i|
      tool = transcript.tool("read", { "path" => "f#{i}.rb" }, began: 10.0 + i)
      tool.finish(TLRuby::Tools::Result.text("ok"), false, ended: 10.2 + i)
    end

    first_rows = transcript.shown(100, 30, at: 12.0).map { |r| r.runs.map(&:first).join }
    first_frame = first_rows.join("\n")
    assert_includes first_frame, "┌─ ▾ 2 tools called (read ×2)"
    assert_includes first_frame, "╰─ "
    assert transcript.absorbing?

    mid_rows = transcript.shown(100, 30, at: 12.40).map { |r| r.runs.map(&:first).join }
    assert_operator mid_rows.size, :<, first_rows.size
    assert transcript.absorbing?

    settled_rows = transcript.shown(100, 30, at: 13.0).map { |r| r.runs.map(&:first).join }
    settled_frame = settled_rows.join("\n")
    assert_includes settled_frame, "  └─ ▸ 2 tools called (read ×2)"
    assert_operator settled_rows.size, :<, mid_rows.size
    refute_includes settled_frame, "f1.rb"
    refute transcript.absorbing?
  end

  def test_expanding_folded_tool_uses_ease_in_out_animation
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    effects = TLRuby::TUI::Effects.new(motion)
    transcript = TLRuby::TUI::Transcript.new(effects)

    long_output = (1..12).map { |n| "output line #{n}" }.join("\n")
    tool = transcript.tool("read", { "path" => "big.rb" }, began: 1.0)
    tool.finish(TLRuby::Tools::Result.text(long_output), false, ended: 1.2)
    transcript.shown(100, 40, at: 2.0)

    # Expand with ease-in-out animation.
    transcript.toggle_block(tool.block)
    assert transcript.absorbing?

    start_rows = transcript.shown(100, 40, at: 2.02).size
    mid_rows = transcript.shown(100, 40, at: 2.18).size
    final_rows = transcript.shown(100, 40, at: 2.50).size
    assert_operator mid_rows, :>, start_rows
    assert_operator final_rows, :>, mid_rows
    refute transcript.absorbing?
  end

  def test_children_cancel_all_cancels_every_running_subagent_on_shutdown
    require "tlruby/agent/budget"
    require "tlruby/agent/children"

    budget = TLRuby::Agent::Budget.new
    children = TLRuby::Agent::Children.new(budget: budget, root_dir: Dir.pwd, default_model: "openai/gpt-5.4")
    started = Queue.new
    runner = lambda do |ticket|
      started << true
      sleep 0.01 until ticket.cancelled?
      TLRuby::Agent::Children::Outcome.new(state: :failed, text: "cancelled", reason: ticket.cancel_reason)
    end
    t1 = children.submit(assignment: "task 1", parent_session_id: "s1", generation: 1, turn: 1, call_ordinal: 1,
                         caller_id: "main", runner: runner)
    t2 = children.submit(assignment: "task 2", parent_session_id: "s1", generation: 1, turn: 1, call_ordinal: 2,
                         caller_id: "main", runner: runner)
    2.times { started.pop }

    count = children.cancel_all(reason: "quit")
    assert_equal 2, count
    assert t1.cancelled?
    assert t2.cancelled?
    assert_equal "quit", t1.cancel_reason
    assert_equal "quit", t2.cancel_reason
    children.await_all([t1, t2])
  end

  def test_edit_tool_renders_standalone_badge_and_patch_without_collapsing
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    effects = TLRuby::TUI::Effects.new(motion)
    transcript = TLRuby::TUI::Transcript.new(effects)

    r1 = transcript.tool("read", { "path" => "a.rb" }, began: 1.0)
    r1.finish(TLRuby::Tools::Result.text("ok"), false, ended: 1.2)
    r2 = transcript.tool("grep", { "pattern" => "foo" }, began: 1.3)
    r2.finish(TLRuby::Tools::Result.text("ok"), false, ended: 1.4)

    diff = "@@ -1,1 +1,1 @@\n-old\n+new\n"
    edit = transcript.tool("edit", { "path" => "lib/demo.rb" }, began: 1.5)
    edit.finish(TLRuby::Tools::Result.text("updated", details: { "diff" => diff }), false, ended: 1.7)

    transcript.shown(100, 40, at: 3.0)
    screen = transcript.shown(100, 40, at: 4.0).map { |r| r.runs.map(&:first).join }.join("\n")
    assert_includes screen, "2 tools called (read, grep)"
    assert_includes screen, "◆ edit"
    assert_includes screen, "lib/demo.rb"
    assert_includes screen, "-old"
    assert_includes screen, "+new"
    refute_includes screen, "3 tools called"
  end

  def test_write_bash_and_ptc_stay_standalone_with_badges
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    effects = TLRuby::TUI::Effects.new(motion)
    transcript = TLRuby::TUI::Transcript.new(effects)

    w = transcript.tool("write", { "path" => "new.rb" }, began: 1.0)
    w.finish(TLRuby::Tools::Result.text("wrote"), false, ended: 1.1)
    b = transcript.tool("bash", { "command" => "echo hi" }, began: 1.2)
    b.finish(TLRuby::Tools::Result.text("hi"), false, ended: 1.3)
    p = transcript.tool("ptc", { "code" => "1 + 1" }, began: 1.4)
    p.finish(TLRuby::Tools::Result.text("2"), false, ended: 1.5)

    screen = transcript.shown(100, 40, at: 3.0).map { |r| r.runs.map(&:first).join }.join("\n")
    refute_includes screen, "tools called ("
    assert_includes screen, "◆ write"
    assert_includes screen, "new.rb"
    assert_includes screen, "ran"
    assert_includes screen, "$ echo hi"
    assert_includes screen, "◆ code"
    refute_includes screen, "◆ ptc"
  end

  def test_code_bash_read_grep_find_ls_syntax_highlighting
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    effects = TLRuby::TUI::Effects.new(motion)
    transcript = TLRuby::TUI::Transcript.new(effects)

    ptc = transcript.tool("ptc", { "code" => "def hi\n  puts 'x'\nend" }, began: 1.0)
    ptc.finish(TLRuby::Tools::Result.text("def hi\n  puts 'x'\nend"), false, ended: 1.1)
    assert_includes ptc.lines.flat_map { |l| l.runs.map(&:last) }, :ruby

    bash = transcript.tool("bash", { "command" => "echo hi" }, began: 1.2)
    bash.finish(TLRuby::Tools::Result.text("if true; echo \"ok\"; fi"), false, ended: 1.3)
    assert_includes bash.lines.flat_map { |l| l.runs.map(&:last) }, :ruby

    reader = transcript.tool("read", { "path" => "app.rb" }, began: 1.4)
    reader.finish(TLRuby::Tools::Result.text("1\tdef run; 'ok'; end"), false, ended: 1.5)
    assert_includes reader.lines.flat_map { |l| l.runs.map(&:last) }, :ruby

    grep = transcript.tool("grep", { "pattern" => "def" }, began: 1.6)
    grep.finish(TLRuby::Tools::Result.text("lib/a.rb:12:def foo"), false, ended: 1.7)
    grep_roles = grep.lines.flat_map { |l| l.runs.map(&:last) }
    assert_includes grep_roles, :accent
    assert_includes grep_roles, :warning

    finder = transcript.tool("find", { "pattern" => "*" }, began: 1.8)
    finder.finish(TLRuby::Tools::Result.text("lib/\n.env\napp.rb"), false, ended: 1.9)
    find_roles = finder.lines.flat_map { |l| l.runs.map(&:last) }
    assert_includes find_roles, :accent
    assert_includes find_roles, :dim
    assert_includes find_roles, :inline
  end

  def test_status_line_shows_thinking_level_and_active_schedule_badge
    status = TLRuby::TUI::StatusLine.new(cwd: "/tmp/project", model: "gpt-6.3-astra", thinking: nil)
    rendered = status.line(120).spans.map(&:content).join
    assert_includes rendered, "gpt-6.3-astra · off"

    status.show(model: "gpt-6.3-astra", thinking: "high")
    status.schedule = "↻ 5m · ⏱ 4m12s"
    rendered_active = status.line(120).spans.map(&:content).join
    assert_includes rendered_active, "↻ 5m · ⏱ 4m12s"
    assert_includes rendered_active, "gpt-6.3-astra · high"
  end

  def test_submitting_prompt_while_idle_scrolls_to_bottom
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor))
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "gpt-6.3-astra", thinking: "high", motion: motion)
    transcript = app.instance_variable_get(:@transcript)

    30.times { |i| transcript.said(:assistant, "line #{i}\n") }
    transcript.shown(80, 10)
    transcript.view.top
    refute_predicate transcript.view, :following?

    app.instance_variable_set(:@agent, Object.new)
    app.define_singleton_method(:sendable?) { |**_kw| true }
    app.define_singleton_method(:ask_executables) { |&blk| blk.call }
    app.define_singleton_method(:hooked_content) { |content, _kind| content }
    app.define_singleton_method(:start) { |_contents, **_kw| }

    app.send(:send_off, "hello again")
    assert_predicate transcript.view, :following?

    # Also scrolls to bottom when submitting while a run is active (steer / queue).
    transcript.view.top
    refute_predicate transcript.view, :following?
    app.instance_variable_set(:@running, true)
    app.send(:send_off, "steer while running")
    assert_predicate transcript.view, :following?
  end

  def test_user_message_surfaces_are_bold_and_clearly_distinct_from_tool_surfaces
    %i[dark light].each do |ground|
      set = TLRuby::TUI::Theme.of(ground, :truecolor)
      user_style = set.fetch(:"user_#{ground}")
      active_style = set.fetch(:"user_active_#{ground}")
      tool_style = set.fetch(:"tool_#{ground}")
      assert_match(/bold/i, user_style.inspect)
      assert_equal active_style.bg.to_s, user_style.bg.to_s
      refute_equal user_style.bg.to_s, tool_style.bg.to_s
    end

    %w[one-dark one-light dracula].each do |palette|
      ground = palette.end_with?("light") ? :light : :dark
      set = TLRuby::TUI::Theme.of(ground, :truecolor, palette: palette)
      user_style = set.fetch(:"user_#{ground}")
      active_style = set.fetch(:"user_active_#{ground}")
      tool_style = set.fetch(:"tool_#{ground}")
      assert_match(/bold/i, user_style.inspect)
      assert_equal active_style.bg.to_s, user_style.bg.to_s
      refute_equal user_style.bg.to_s, tool_style.bg.to_s
    end
  end

  def test_no_auto_fold_tools_flag_and_transcript_option_disable_auto_collapse
    require "tlruby/cli/args"

    default_args = TLRuby::CLI::Args.parse([])
    refute_predicate default_args, :no_auto_fold_tools?

    disabled_args = TLRuby::CLI::Args.parse(["--no-auto-fold-tools"])
    assert_predicate disabled_args, :no_auto_fold_tools?
    assert_empty disabled_args.errors

    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }))
    transcript = TLRuby::TUI::Transcript.new(effects, auto_fold_tools: false)
    %w[read grep find].each_with_index do |name, i|
      tool = transcript.tool(name, { "path" => "f#{i}.rb", "pattern" => "x" }, began: 1.0 + i)
      tool.finish(TLRuby::Tools::Result.text("line #{i}"), false, ended: 1.2 + i)
    end
    screen = transcript.shown(100, 40, at: 5.0).map { |r| r.runs.map(&:first).join }.join("\n")
    refute_includes screen, "tools called ("
    assert_includes screen, "f0.rb"
    assert_includes screen, "f1.rb"
    assert_includes screen, "f2.rb"
  end

  def test_code_block_border_is_dim_and_text_fence_stays_plain_with_uniform_width
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor, palette: "one-dark"))
    md = <<~MD
      ```text
      lgup/aicc/obcaller
          └── ibk/callbot/obcaller       #384

      lgup/aicc/omss
          └── ibk/callbot/omss           #385
      ```
    MD
    rows = TLRuby::TUI::Markdown.render_lines(md.split("\n"))
    assert_equal :dim, rows[0].first.first.last
    assert_equal :dim, rows[1].first.first.last
    assert_equal :code, rows[1].first[1].last
    # #384 in a plain text fence must stay :code (not tokenized as a comment).
    assert_equal [:dim, :code], rows[2].first.map(&:last).uniq
    # All box lines share one uniform rectangular width.
    widths = rows[0..6].map { |runs, _| TLRuby::TUI::Markdown.display_width(runs.map(&:first).join) }
    assert_equal 1, widths.uniq.size
  end

  def test_table_and_code_stripes_stay_strictly_inside_borders
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor, palette: "one-dark"))
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }))
    transcript = TLRuby::TUI::Transcript.new(effects)
    md = <<~MD
      | 항목 | 결정 |
      |---|---|
      | Q27 | 정상적인 Fork 유지 |
      | Q28 | 공식 코어 정립 |
    MD
    msg = transcript.said(:assistant)
    msg.finalize(md)
    # Horizontal borders stay :text (no stripe bleeding onto top/mid/bottom borders).
    top_border = msg.lines.find { |l| l.runs.first&.first.to_s.start_with?("┌─") }
    mid_border = msg.lines.find { |l| l.runs.first&.first.to_s.start_with?("├─") }
    bot_border = msg.lines.find { |l| l.runs.first&.first.to_s.start_with?("└─") }
    assert_equal :text, top_border.kind
    assert_equal :text, mid_border.kind
    assert_equal :text, bot_border.kind

    # Outer left/right │ border cells remain unshaded; interior cells carry the stripe bg.
    odd_row = TLRuby::TUI::Cells.layout(msg.lines.find { |l| l.kind == :table_odd }, 80, :dark).first
    assert_equal "│", odd_row[1].first
    assert_nil odd_row[1].last.bg
    assert_equal "│", odd_row[-1].first
    assert_nil odd_row[-1].last.bg
    refute_nil odd_row[2].last.bg
  end

  def test_plugin_mcp_tool_appears_in_mcp_window_statuses
    require "tlruby/mcp/status"
    require "tlruby/tui/mcp_window"

    status = TLRuby::MCP::Status.new(name: "omnia_mcp", source: "plugin", state: :connected,
                                     tools: ["omnia_mcp"], error: nil, http: false)
    assert_includes TLRuby::TUI::McpWindow.summary(status), "plugin relay"
    manager = Object.new
    manager.define_singleton_method(:statuses) { [status] }
    window = TLRuby::TUI::McpWindow.new(manager)
    rendered = window.rows.map { |runs| runs.map(&:first).join }.join("\n")
    assert_includes rendered, "omnia_mcp"
    assert_includes rendered, "plugin relay"
  end

  def test_accordion_animation_preserves_intact_table_and_code_borders
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor, palette: "one-dark"))
    effects = TLRuby::TUI::Effects.new(motion)
    transcript = TLRuby::TUI::Transcript.new(effects)

    table_out = "┌───┬───┐\n│ a │ 1 │\n├───┼───┤\n│ b │ 2 │\n└───┴───┘"
    2.times do |i|
      tool = transcript.tool("read", { "path" => "t#{i}.txt" }, began: 10.0 + i)
      tool.finish(TLRuby::Tools::Result.text(table_out), false, ended: 10.2 + i)
    end

    frame = transcript.shown(100, 30, at: 12.25).map { |r| r.runs.map(&:first).join }.join("\n")
    assert_includes frame, "╰─ "
    # Content lines must never have accordion chrome mashed into table/code borders.
    refute_match(/╰─\s*[│┌├└╭╰]/, frame)
    refute_match(/│\s+│\s+a\s+│/, frame)
  end

  def test_question_popup_allows_scrolling_conversation_up_via_mouse_and_keys
    require "tlruby/tui/model_question"
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "claude-opus-5-5", thinking: "high")
    conv = app.instance_variable_get(:@conversation)
    40.times { |i| conv.transcript.said(:assistant, "Conversation history line #{i}\n") }

    q = TLRuby::TUI::Popup::ModelQuestion.new(
      "Choose an option?", ["Alpha", "Beta"], false, **app.send(:popup_parts)
    ) { |_v| nil }
    app.instance_variable_set(:@question, q)
    app.send(:push_popup, q)

    terminal = Ratatui::Terminal.test(60, 24)
    app.send(:draw, terminal)
    assert conv.transcript.view.following?

    # 1. Mouse wheel above the docked question popup scrolls the conversation up.
    app.send(:point, { type: :mouse, action: :scroll_up, button: nil, column: 5, row: 1, modifiers: [] })
    app.send(:draw, terminal)
    refute conv.transcript.view.following?, "wheel above question popup must scroll conversation up"

    # Reset to bottom, then wheel over the non-scrollable question header/body scrolls conversation too.
    conv.transcript.view.bottom
    app.send(:draw, terminal)
    assert conv.transcript.view.following?
    popup_top = q.instance_variable_get(:@body)[1] - 1
    app.send(:point, { type: :mouse, action: :scroll_up, button: nil, column: 5, row: popup_top, modifiers: [] })
    app.send(:draw, terminal)
    refute conv.transcript.view.following?, "wheel over non-scrollable question popup must scroll conversation up"

    # 2. PageUp while a short question is open scrolls the conversation up.
    conv.transcript.view.bottom
    app.send(:draw, terminal)
    assert conv.transcript.view.following?
    app.send(:popup_key, :page_up, [])
    app.send(:draw, terminal)
    refute conv.transcript.view.following?, "PageUp while short question is open must scroll conversation up"
  end

  def test_truncated_markdown_table_expands_on_click_and_collapses_again
    motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })
    motion.background = :dark
    TLRuby::TUI::Theme.use(TLRuby::TUI::Theme.of(:dark, :truecolor, palette: "one-dark"))
    effects = TLRuby::TUI::Effects.new(motion)
    conv = TLRuby::TUI::Conversation.new(effects, mouse: true)

    md = <<~MD
      Intro prose paragraph above the table.

      | Module | Path | Description |
      | --- | --- | --- |
      | Core | /Users/gglee/tlruby/lib/tlruby/tui/transcript.rb | Long explanation ending in FULL_UNTRUNCATED_DETAIL_TAIL |
    MD
    entry = conv.transcript.said(:assistant)
    entry.finalize(md)
    conv.transcript.finish_reply

    rows = conv.rows(60, 20)
    rendered = rows.map { |r| r.map(&:first).join }
    joined = rendered.join("\n")
    assert_includes joined, "…", "wide table at width 60 must be truncated with ellipsis"
    assert_includes joined, "click to expand", "truncated table must show expand hint"
    refute_includes joined, "FULL_UNTRUNCATED_DETAIL_TAIL"

    # Clicking the prose line above the table must not toggle the table.
    prose_row = rendered.index { |line| line.include?("Intro prose") }
    refute_nil prose_row
    conv.mouse({ type: :mouse, action: :down, button: :left, column: 4, row: prose_row, modifiers: [] }, 1.0)
    res_prose = conv.mouse({ type: :mouse, action: :up, button: :left, column: 4, row: prose_row, modifiers: [] }, 1.1)
    assert_nil res_prose, "clicking prose above table must not toggle table"

    # Clicking a data cell of the truncated table must not toggle it.
    table_row = rendered.index { |line| line.include?("Core") }
    refute_nil table_row
    conv.mouse({ type: :mouse, action: :down, button: :left, column: 4, row: table_row, modifiers: [] }, 2.0)
    res_cell = conv.mouse({ type: :mouse, action: :up, button: :left, column: 4, row: table_row, modifiers: [] }, 2.1)
    assert_nil res_cell, "clicking a table data cell must not toggle it"

    # Clicking the expand cue row expands it in place showing full text without ellipsis.
    expand_row = rendered.index { |line| line.include?("click to expand") }
    refute_nil expand_row
    conv.mouse({ type: :mouse, action: :down, button: :left, column: 4, row: expand_row, modifiers: [] }, 2.2)
    res_expand = conv.mouse({ type: :mouse, action: :up, button: :left, column: 4, row: expand_row, modifiers: [] }, 2.3)
    refute_nil res_expand, "clicking truncated table expand cue must expand it"

    expanded_rows = conv.rows(60, 20)
    expanded_text = expanded_rows.map { |r| r.map(&:first).join }
    expanded_joined = expanded_text.join("\n")
    # Every character of the previously clipped cell is visible across wrapped sub-rows with zero ellipsis.
    expanded_cells_flat = expanded_text.select { |l| l.include?("│") }.map { |l| l.split("│")[3].to_s.strip }.join
    assert_includes expanded_cells_flat, "FULL_UNTRUNCATED_DETAIL_TAIL"
    assert_includes expanded_joined, "click to collapse"
    refute_includes expanded_joined, "…"

    # Clicking a content row inside the expanded table must not collapse it.
    expanded_table_row = expanded_text.index { |line| line.include?("Core") }
    refute_nil expanded_table_row
    conv.mouse({ type: :mouse, action: :down, button: :left, column: 4, row: expanded_table_row, modifiers: [] }, 3.0)
    res_body = conv.mouse({ type: :mouse, action: :up, button: :left, column: 4, row: expanded_table_row, modifiers: [] }, 3.1)
    assert_nil res_body, "clicking expanded table content row must not collapse it"

    # Clicking the collapse hint row collapses it back to compact mode.
    collapse_row = expanded_text.index { |line| line.include?("click to collapse") }
    refute_nil collapse_row
    conv.mouse({ type: :mouse, action: :down, button: :left, column: 4, row: collapse_row, modifiers: [] }, 3.2)
    res_collapse = conv.mouse({ type: :mouse, action: :up, button: :left, column: 4, row: collapse_row, modifiers: [] }, 3.3)
    refute_nil res_collapse, "clicking expanded table collapse hint must collapse it back"

    collapsed_joined = conv.rows(60, 20).map { |r| r.map(&:first).join }.join("\n")
    assert_includes collapsed_joined, "…"
    assert_includes collapsed_joined, "click to expand"

    # Narrow many-column table falls back to wrapped vertical cards with zero truncation.
    many_col = [
      "| C1 | C2 | C3 | C4 | C5 | C6 |",
      "| --- | --- | --- | --- | --- | --- |",
      "| v1 | v2 | v3 | v4 | v5 | VERY_LONG_SIXTH_COL_VALUE |"
    ]
    card_lines = TLRuby::TUI::Markdown.render_lines(many_col, table_max_width: 40).map { |runs, _| runs.map(&:first).join }.join("\n")
    assert_includes card_lines, "VERY_LONG_SIXTH_COL_VALUE"
    assert_includes card_lines, "C6"
  end

  def test_approval_popup_scrolls_its_own_long_content_and_conversation_above
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "claude-opus-5-5", thinking: "high")
    conv = app.instance_variable_get(:@conversation)
    40.times { |i| conv.transcript.said(:assistant, "Conversation line #{i}\n") }

    long_cmd = (1..30).map { |i| "echo approval_detail_line_#{i}" }.join("\n")
    call = TLRuby::LLM::ToolCall.new(id: "c1", name: "bash", arguments: { "command" => long_cmd })
    now_t = 10.0
    approval = TLRuby::TUI::Popup::Approval.new(
      "Run this command?", call,
      clock: -> { now_t }, choices: TLRuby::TUI::Popup::Approval::GRANTS,
      **app.send(:popup_parts)
    ) { |_v| nil }
    app.instance_variable_set(:@question, approval)
    app.send(:push_popup, approval)

    terminal = Ratatui::Terminal.test(70, 24)
    app.send(:draw, terminal)
    now_t = 11.0 # past QUIET

    popup_view = approval.instance_variable_get(:@view)
    popup_body = approval.instance_variable_get(:@body)
    assert approval.body_scrollable?, "long approval popup body must be scrollable"
    assert_equal 0, popup_view.shown.first.line

    # 1. Mouse wheel inside the approval popup body scrolls the approval content itself.
    app.send(:point, { type: :mouse, action: :scroll_down, button: nil, column: 4, row: popup_body[1] + 1, modifiers: [] })
    app.send(:draw, terminal)
    assert_operator popup_view.shown.first.line, :>, 0, "wheel inside approval body must scroll approval content down"

    # 2. PageDown/PageUp keys scroll the long approval content itself.
    before_line = popup_view.shown.first.line
    app.send(:popup_key, :page_up, [])
    app.send(:draw, terminal)
    assert_operator popup_view.shown.first.line, :<, before_line, "PageUp must scroll approval content back up"

    # 3. Mouse wheel ABOVE the approval popup scrolls the conversation history above it.
    assert conv.transcript.view.following?
    app.send(:point, { type: :mouse, action: :scroll_up, button: nil, column: 4, row: 0, modifiers: [] })
    app.send(:draw, terminal)
    refute conv.transcript.view.following?, "wheel above approval popup must scroll conversation up"
  end
end
