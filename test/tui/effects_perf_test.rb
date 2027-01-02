# frozen_string_literal: true

require "test_helper"
require "tlruby/tui/effects"
require "tlruby/tui/motion"
require "support/fake_host"

class EffectsPerfTest < Minitest::Test
  def setup
    @motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" }, strength: "subtle")
    @effects = TLRuby::TUI::Effects.new(@motion)
  end

  def test_quiet_done_and_failed_markers_reuse_cached_spans
    first_done = @effects.marker(:done, at: 100.0, began: 0.0, ended: 1.0)
    second_done = @effects.marker(:done, at: 100.0, began: 0.0, ended: 1.0)
    assert_same first_done[0], second_done[0]
    assert_same first_done[1], second_done[1]
    assert_same first_done[2], second_done[2]

    first_fail = @effects.marker(:failed, at: 100.0, began: 0.0, ended: 1.0)
    second_fail = @effects.marker(:failed, at: 100.0, began: 0.0, ended: 1.0)
    assert_same first_fail[0], second_fail[0]
    assert_same first_fail[2], second_fail[2]
  end

  def test_waved_phrase_reuses_letter_spans_across_ticks
    activity = TLRuby::TUI::Effects::Activity.new(phase: :working, phrase: "Working", before: nil, key: "esc", since: 0.0, changed: 0.0)
    first = @effects.phrase(activity, 1.0)
    second = @effects.phrase(activity, 1.0 + (2.0 * @effects.instance_variable_get(:@wave).period))
    assert_equal first.map(&:content), second.map(&:content)
    assert_same first.first, second.first
  end

  def test_note_reuses_span_within_same_second
    activity = TLRuby::TUI::Effects::Activity.new(phase: :working, phrase: "Working", before: nil, key: "esc", since: 0.0, changed: 0.0)
    first = @effects.note(activity, 5.1, true)
    second = @effects.note(activity, 5.3, true)
    assert_same first.first, second.first

    third = @effects.note(activity, 6.1, true)
    refute_same first.first, third.first
    assert_includes third.first.content, "6s"
  end

  def test_theme_repaint_clears_span_caches
    first_done = @effects.marker(:done, at: 100.0, began: 0.0, ended: 1.0)
    @effects.repaint
    after_done = @effects.marker(:done, at: 100.0, began: 0.0, ended: 1.0)
    refute_same first_done, after_done
  end

  def test_running_marker_reuses_cached_badge_for_same_stone_step
    period = @effects.instance_variable_get(:@stone).period
    first = @effects.marker(:running, at: 0.5, began: 0.0, ended: nil)
    second = @effects.marker(:running, at: 0.5 + period, began: 0.0, ended: nil)
    assert_same first, second
  end

  def test_quiet_phrase_reuses_cached_span
    waiting = TLRuby::TUI::Effects::Activity.new(phase: :waiting, phrase: "Waiting", before: nil, key: "esc", since: 0.0, changed: 0.0)
    first = @effects.phrase(waiting, 5.0)
    second = @effects.phrase(waiting, 6.0)
    assert_same first, second
  end

  def test_waved_phrase_reuses_cached_frame_array
    activity = TLRuby::TUI::Effects::Activity.new(phase: :working, phrase: "Working", before: nil, key: "esc", since: 0.0, changed: 0.0)
    period = @effects.instance_variable_get(:@wave).period
    first = @effects.phrase(activity, 1.0)
    second = @effects.phrase(activity, 1.0 + period)
    assert_same first, second
  end

  def test_gem_icon_spans_reuses_cached_frame
    period = TLRuby::TUI::GemIcon::RUBY.period
    first = TLRuby::TUI::GemIcon.spans(:working, at: 0.2, truecolor: true)
    second = TLRuby::TUI::GemIcon.spans(:working, at: 0.2 + period, truecolor: true)
    assert_same first, second
  end

  def test_logo_wordmark_reuses_cached_rows
    require "tlruby/tui/logo"
    first = TLRuby::TUI::Logo.send(:wordmark, TLRuby::TUI::Logo::RUBY, true, @motion.background)
    second = TLRuby::TUI::Logo.send(:wordmark, TLRuby::TUI::Logo::RUBY, true, @motion.background)
    assert_same first, second
  end

  def test_child_ruby_reuses_cached_frames
    require "tlruby/tui/child_ruby"
    ruby = TLRuby::TUI::ChildRuby.new(effects_enabled: true)
    first = ruby.frame(state: :running, elapsed: 0.1)
    second = ruby.frame(state: :running, elapsed: 0.2)
    assert_same first, second

    done_first = ruby.frame(state: :completed, elapsed: 1.0)
    done_second = ruby.frame(state: :completed, elapsed: 2.0)
    assert_same done_first, done_second
  end

  def test_effects_frame_reuses_cached_array_when_parts_unchanged
    activity = TLRuby::TUI::Effects::Activity.new(phase: :working, phrase: "Working", before: nil, key: "esc", since: 0.0, changed: 0.0)
    first = @effects.frame(activity, at: 1.0, icon: true, timed: true)
    second = @effects.frame(activity, at: 1.0, icon: true, timed: true)
    assert_same first, second
  end

  def test_effects_glow_reuses_empty_array_when_idle
    first = @effects.glow([], at: 1.0)
    second = @effects.glow([], at: 2.0)
    assert_same first, second
  end

  def test_logo_small_reuses_name_span
    require "tlruby/tui/logo"
    assert TLRuby::TUI::Logo::SMALL_NAME.frozen?
    assert_equal " tlruby", TLRuby::TUI::Logo::SMALL_NAME.content
    assert_same TLRuby::TUI::Logo.send(:clean_words, "0.4.2", "test", "/tmp/proj"),
                TLRuby::TUI::Logo.send(:clean_words, "0.4.2", "test", "/tmp/proj")
  end

  def test_motion_frame_seconds_keeps_smooth_20fps_under_normal_cost
    assert_in_delta 0.05, @motion.frame_seconds(0.005), 0.0001
    # Even a 20ms draw stays at 12.5 FPS (0.08s), not collapsing to 2-3 FPS.
    assert_in_delta 0.08, @motion.frame_seconds(0.02), 0.0001
  end

  def test_compaction_start_sets_explicit_status_and_marks_dirty
    require "tlruby"
    require "tlruby/tui/app"
    require "tlruby/agent/compaction_event"
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: @motion)
    app.instance_variable_set(:@dirty, false)
    event = TLRuby::Agent::CompactionEvent.new(type: "compaction_start", reason: "manual")
    app.send(:summarizing, event)

    assert app.instance_variable_get(:@summarizing)
    assert app.instance_variable_get(:@dirty)
    phase, phrase, key = app.send(:doing)
    assert_equal :working, phase
    assert_includes phrase, "Compacting context"
    assert_includes phrase, "%"
    assert_equal "esc to cancel", key

    shown = app.instance_variable_get(:@conversation).rows(80, 24).map { |row| row.map(&:first).join }.join("\n")
    assert_includes shown, "────────"
    assert_includes shown, "Compacting context"
  end

  def test_compacting_pickaxe_progress_and_ruby_extracted_animation
    require "tlruby"
    require "tlruby/tui/app"
    require "tlruby/agent/compaction_event"
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: @motion)
    f0 = app.send(:compacting_phrase, 0.0)
    f1 = app.send(:compacting_phrase, 0.2)
    f2 = app.send(:compacting_phrase, 0.4)
    f3 = app.send(:compacting_phrase, 0.6)
    assert_includes f0, "⛏  ◇"
    assert_includes f1, "⛏↗ ◇"
    assert_includes f2, "─⛏◈"
    assert_includes f3, "⛏✦ ◆"
    assert_operator app.send(:compacting_progress, 12.0), :>, app.send(:compacting_progress, 1.0)
    assert_operator app.send(:compacting_progress, 999.0), :<=, 95

    done_phrase = app.send(:ruby_extracted_phrase, 0.1)
    assert_includes done_phrase, "Ruby extracted!"
    assert_includes done_phrase, "◆"
  end

  def test_app_row_rect_reuses_cached_rects_for_same_width
    require "tlruby"
    require "tlruby/tui/app"
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: @motion)
    first = app.send(:row_rect, 3, 120)
    second = app.send(:row_rect, 3, 120)
    assert_same first, second

    resized = app.send(:row_rect, 3, 80)
    refute_same first, resized
    assert_equal 80, resized.width
  end

  def test_app_dim_rule_reuses_cached_line_for_same_width
    require "tlruby"
    require "tlruby/tui/app"
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: @motion)
    first = app.send(:dim_rule, 80)
    second = app.send(:dim_rule, 80)
    assert_same first, second

    resized = app.send(:dim_rule, 60)
    refute_same first, resized
  end

  def test_status_line_reuses_cached_line_when_unchanged
    require "tlruby/tui/status_line"
    status = TLRuby::TUI::StatusLine.new(cwd: "/Users/gglee/tlruby", model: "claude-opus-5-5", thinking: "high")
    status.session = "sess-1"
    first = status.line(120)
    second = status.line(120)
    assert_same first, second

    status.session = "sess-2"
    changed = status.line(120)
    refute_same first, changed
  end

  def test_subagent_tray_reuses_cached_rows_within_same_animation_step
    require "tlruby/tui/subagent_tray"
    tray = TLRuby::TUI::SubagentTray.new
    tray.record_start("sub-1", { "assignment" => "Audit parser" }, at: 0.0)
    first = tray.rows(120, at: 1.1, effects_enabled: true)
    second = tray.rows(120, at: 1.15, effects_enabled: true)
    assert_same first, second

    tray.record_end("sub-1", { content: [{ type: "text", text: "done" }] }, false, at: 1.16)
    updated = tray.rows(120, at: 1.16, effects_enabled: true)
    refute_same first, updated
  end

  def test_loop_command_state_path_skips_mkdir_when_create_dir_false
    require "tlruby/tui/loop_command"
    host = FakeHost.new(nil)
    path = TLRuby::TUI::LoopCommand.state_path(host, create_dir: false)
    assert path.end_with?("loop-default.json")
    assert_nil TLRuby::TUI::LoopCommand.active_label(host)
  end

  def test_editor_wrap_reuses_cached_ranges_for_same_text_and_width
    require "tlruby/tui/editor"
    editor = TLRuby::TUI::Editor.new
    editor.instance_variable_set(:@width, 40)
    sample = "This is a long sample prompt that wraps across multiple visual rows for benchmarking."
    first = editor.send(:wrap, sample)
    second = editor.send(:wrap, sample)
    assert_same first, second

    editor.instance_variable_set(:@width, 20)
    resized = editor.send(:wrap, sample)
    refute_same first, resized
    assert_operator resized.size, :>, first.size
  end

  def test_editor_window_reuses_cached_result_for_unchanged_single_line
    require "tlruby/tui/editor"
    editor = TLRuby::TUI::Editor.new("hello world")
    first = editor.window(5)
    second = editor.window(5)
    assert_same first, second

    editor.replace("hello world!")
    changed = editor.window(5)
    refute_same first, changed
  end

  def test_cells_ascii_wrap_handles_spaces_indent_and_long_words
    require "tlruby/tui/transcript"
    rows = TLRuby::TUI::Cells.wrap([["alpha beta gamma delta epsilon", :text]], 12, indent: 2)
    assert_equal [[["alpha beta", :text]], [["  ", :text], ["gamma", :text]], [["  ", :text], ["delta", :text]], [["  ", :text], ["epsilon", :text]]], rows

    long = TLRuby::TUI::Cells.wrap([["abcdefghijklmnop", :text]], 5)
    assert_equal [[["abcde", :text]], [["fghij", :text]], [["klmno", :text]], [["p", :text]]], long
  end

  def test_cells_fit_runs_truncates_mixed_ascii_and_korean_cleanly
    require "tlruby/tui/transcript"
    mixed = [["  ", :dim], ["hello world from tlruby", :text], [" · ", :dim], ["ok", :accent]]
    assert_equal [["  ", :dim], ["hello world", :text], ["…", :text]], TLRuby::TUI::Cells.fit_runs(mixed, 14)

    korean = [["가나다라마바사", :text]]
    assert_equal [["가나다", :text], ["…", :text]], TLRuby::TUI::Cells.fit_runs(korean, 7)
  end

  def test_editor_history_position_cancel_and_edit_leave
    require "tlruby/tui/editor"
    history = TLRuby::TUI::History.new
    history.add("first prompt")
    history.add("second prompt")
    editor = TLRuby::TUI::Editor.new("my draft", history: history)
    editor.send(:move_to, 0, 0)

    assert_nil editor.history_position
    refute editor.browsing?

    editor.perform("tui.editor.cursorUp")
    assert editor.browsing?
    assert_equal [1, 2], editor.history_position
    assert_equal "second prompt", editor.text

    # Editing keeps the history text and exits browsing mode.
    editor.type("!")
    refute editor.browsing?
    assert_nil editor.history_position
    assert_equal "!second prompt", editor.text

    # Pressing up again then cancel_history restores the draft.
    editor.replace("new draft")
    editor.send(:move_to, 0, 0)
    editor.perform("tui.editor.cursorUp")
    assert_equal [1, 2], editor.history_position
    assert editor.cancel_history
    refute editor.browsing?
    assert_nil editor.history_position
    assert_equal "new draft", editor.text
  end

  def test_app_prompt_top_rule_shows_history_counter_and_esc_cancels
    require "tlruby"
    require "tlruby/tui/app"
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: @motion)
    history = app.instance_variable_get(:@history)
    history.add("older message")
    history.add("latest message")
    editor = app.instance_variable_get(:@editor)
    editor.replace("draft")
    editor.send(:move_to, 0, 0)
    editor.perform("tui.editor.cursorUp")

    rule = app.send(:prompt_top_rule, 60, nil)
    assert rule
    text = rule.spans.map(&:content).join
    assert_includes text, "history"
    assert_includes text, "1/2"

    app.send(:interrupt)
    refute editor.browsing?
    assert_equal "draft", editor.text
    assert_nil app.send(:prompt_top_rule, 60, nil)
  end

  def test_down_arrow_returns_from_history_instead_of_focusing_subagents
    require "tlruby"
    require "tlruby/tui/app"
    app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "test-model", thinking: "off", motion: @motion)
    history = app.instance_variable_get(:@history)
    history.add("previous prompt")
    subagents = app.instance_variable_get(:@subagents)
    subagents.record_start("t1", { "prompt" => "background job", "model" => "test-model" })
    assert subagents.any?

    editor = app.instance_variable_get(:@editor)
    editor.replace("my draft")
    editor.send(:move_to, 0, 0)
    app.send(:perform, "tui.editor.cursorUp", :up, [])
    assert editor.browsing?
    refute subagents.focused?

    app.send(:perform, "tui.editor.cursorDown", :down, [])
    refute editor.browsing?
    refute subagents.focused?, "down arrow in history mode must return to draft, not focus subagents"
    assert_equal "my draft", editor.text

    app.send(:perform, "tui.editor.cursorDown", :down, [])
    assert subagents.focused?
    rule = app.send(:prompt_top_rule, 60, nil)
    assert rule
    assert_includes rule.spans.map(&:content).join, "Subagents"
  end

  def test_markdown_align_code_blocks_caps_padding_for_very_long_lines
    require "tlruby/tui/markdown"
    long_line = "  \"summary\": \"#{"가나다라마바사" * 40}\""
    source = ["```json", "{", long_line, "}", "```"]
    rows = TLRuby::TUI::Markdown.render_lines(source, table_max_width: 80)
    open_brace_row = rows.find { |runs, _| runs.first&.first == "│ " && runs[1]&.first == "{" }
    assert open_brace_row
    total_w = open_brace_row.first.sum { |t, _| TLRuby::TUI::Markdown.display_width(t) }
    assert_operator total_w, :<=, 80, "Code block padding must not exceed viewport width and explode blank lines"
  end

  # A codepoint taken without looking at its grapheme cluster must be one of its
  # own beside any other, and as wide as ratatui draws it.
  def test_cells_simple_codepoint_widths_agree_with_ratatui
    require "tlruby/tui/transcript"
    cells = TLRuby::TUI::Cells
    wrong = (0x20..0x1FAFF).reject { |cp| cp.between?(0xD800, 0xDFFF) }.select do |cp|
      width = cells.simple_codepoint_width(cp) or next
      char = [cp].pack("U")
      width != Ratatui::Span.raw(char).width || "a#{char}#{char}\u{1F680}#{char}".grapheme_clusters.size != 5
    end
    assert_empty wrong.map { |cp| format("U+%04X", cp) }
  end

  # Text with none of the marks is returned without a search, so no character
  # that the search would find, alone or beside another, may be missing there.
  def test_no_unseen_character_passes_the_count_before_the_search
    require "tlruby/tui/transcript"
    tui = TLRuby::TUI
    every = (0xA0..0x10FFFF).reject { |cp| cp.between?(0xD800, 0xDFFF) }.pack("U*").each_char.to_a.join(" ")
    unseen = every.scan(tui::UNSEEN)
    assert_operator unseen.size, :>, 150
    assert_empty unseen.grep_v(tui.send(:const_get, :UNSEEN_MARKS)).map(&:dump)
    turned = every.scan(/#{tui::TURNS}|[\u2028\u2029]/)
    assert_equal turned.size, every.count(tui.send(:const_get, :TURN_MARKS))
    assert_equal "가<U+202E>나<U+200B>", tui.clean("가\u202E나\u200B")
    assert_equal "가<U+200D> \u{1F468}\u200D\u{1F469}", tui.clean("가\u200D \u{1F468}\u200D\u{1F469}")
    assert_equal "가나 다", tui.prose("가\u202E나\u2028다")
  end

  # The width taken from the sizes alone is the one the characters add up to.
  def test_cells_width_of_wide_text_is_that_of_its_characters
    require "tlruby/tui/transcript"
    cells = TLRuby::TUI::Cells
    chars = (0x20..0xFFFF).reject { |cp| cp.between?(0xD800, 0xDFFF) }.pack("U*").each_char.to_a
    wide = chars.grep_v(cells::NOT_ASCII_OR_WIDE)
    assert_operator wide.size, :>, 30_000
    wrong = wide.reject { |char| cells.simple_width(char) == cells.simple_codepoint_width(char.ord) }
    assert_empty wrong
    assert_equal 8, cells.simple_width("한글 a漢")
    assert_nil cells.simple_width("한글\u3164")
  end

  def test_cells_common_symbols_need_no_grapheme_clusters
    require "tlruby/tui/transcript"
    "—–‘’“”•→←✓✗│├└█▶\u{1F680}\u{1F600}✅❌é、。".each_char do |char|
      refute_nil TLRuby::TUI::Cells.simple_codepoint_width(char.ord), char
    end
  end

  def test_cells_cut_symbols_of_four_bytes_whole
    require "tlruby/tui/transcript"
    cells = TLRuby::TUI::Cells
    assert_equal "\u{1F680}한…", cells.fit("\u{1F680}한\u{1F680}한", 6)
    assert_equal [[["\u{1F680}\u{1F680}", :text]], [["\u{1F680}한", :text]]],
                 cells.wrap([["\u{1F680}\u{1F680}\u{1F680}한", :text]], 4)
  end

  def test_cells_wrap_keeps_the_runs_of_each_row_apart
    require "tlruby/tui/transcript"
    assert_equal [[["가", :text], ["나", :bold], [" ", :text]], [["  ", :text], ["다", :text], ["라", :bold]]],
                 TLRuby::TUI::Cells.wrap([["가", :text], ["나", :bold], [" 다", :text], ["라", :bold]], 7, indent: 2)
  end

  # A line of several styles is wrapped by its codepoints when each stands alone,
  # into the rows its grapheme clusters give.
  def test_cells_wrap_of_several_styles_makes_no_string_for_each_character
    require "tlruby/tui/transcript"
    cells = TLRuby::TUI::Cells
    runs = [["한글 — ", :text], ["굵은 \u{1F680} 글씨", :bold], [" 와 나머지 words " * 8, :text]]
    before = GC.stat(:total_allocated_objects)
    rows = cells.wrap(runs, 30, indent: 2)
    made = GC.stat(:total_allocated_objects) - before
    # The runtime type check makes objects of its own.
    assert_operator made, :<, runs.sum { |text, _| text.length } unless ENV.key?("RBS_TEST_TARGET")
    # The same with a cluster of two characters at the end goes the other way.
    assert_equal rows[0...-1], cells.wrap([*runs, ["e\u0301", :text]], 30, indent: 2).first(rows.size - 1)
  end

  def test_cells_codepoint_wrap_starts_no_row_with_spaces
    require "tlruby/tui/transcript"
    cells = TLRuby::TUI::Cells
    assert_equal [[["가나 ", :text]], [["다라", :text]]], cells.wrap([["가나   다라", :text]], 5)
    assert_equal [[[" 가나", :text]], [["다라", :text]]], cells.wrap([[" 가나다라", :text]], 5)
  end

  def test_cells_codepoint_wrap_handles_korean_and_mixed_text
    require "tlruby/tui/transcript"
    text = "안녕하세요 한글 줄바꿈 테스트입니다"
    rows = TLRuby::TUI::Cells.wrap([[text, :text]], 16)
    assert_operator rows.size, :>=, 2
    rows.each do |row|
      row_w = row.sum { |t, _| TLRuby::TUI::Cells.of(t) }
      assert_operator row_w, :<=, 16
    end
    assert_equal text.gsub(" ", ""), rows.map { |r| r.map(&:first).join }.join.gsub(" ", "")
  end

  def test_retry_allowing_preserves_listener_and_rewriter
    require "tlruby/llm/retry"
    retry_obj = TLRuby::LLM::Retry.new
    listener = ->(_event) { nil }
    rewriter = ->(headers) { headers.merge("x-omnia-launch-model" => "gpt-6.3-astra") }
    retry_obj.listener = listener
    retry_obj.rewriter = rewriter

    scoped = retry_obj.allowing(2)
    assert_same listener, scoped.instance_variable_get(:@listener)
    assert_same rewriter, scoped.instance_variable_get(:@rewriter)
  end

  def test_http_post_reconnects_once_on_eof_from_reused_connection
    require "net/http"
    require "tlruby/llm/http"
    http = TLRuby::LLM::HTTP.new
    uri = URI("http://127.0.0.1:11435/v1/chat/completions")
    origin = "http://127.0.0.1:11435"

    response = Net::HTTPOK.new("1.1", "200", "OK")
    calls = 0
    fresh_pos = nil
    stale = Net::HTTP.new("127.0.0.1", 11_435)
    stale.define_singleton_method(:started?) { true }
    stale.define_singleton_method(:finish) { nil }
    stale.define_singleton_method(:request) do |req|
      calls += 1
      # Simulate socket closed right after body was streamed.
      req.body_stream.read
      raise EOFError, "end of file reached"
    end

    fresh = Net::HTTP.new("127.0.0.1", 11_435)
    fresh.define_singleton_method(:started?) { true }
    fresh.define_singleton_method(:finish) { nil }
    fresh.define_singleton_method(:request) do |req, &blk|
      calls += 1
      fresh_pos = req.body_stream.pos
      blk.call(response)
    end

    http.instance_variable_get(:@idle)[origin] = stale
    http.define_singleton_method(:connect) { |_uri| fresh }

    seen = nil
    http.post(uri, {}, '{"ok":true}') { |res| seen = res }
    assert_equal 0, fresh_pos
    assert_same response, seen
    assert_equal 2, calls
  end

  # How many cells of +frame+ are read, and which take a style, in the block.
  # It is counted on the frame itself: the type check takes no stand-in.
  def lit(frame)
    reads = 0
    styled = [] #: Array[[Integer, Integer, Ratatui::Style]]
    frame.define_singleton_method(:cell) { |x, y| (reads += 1) && super(x, y) }
    frame.define_singleton_method(:set_cell_style) { |x, y, style| styled << [x, y, style] }
    yield
    [reads, styled]
  ensure
    %i[cell set_cell_style].each { |name| frame.singleton_class.send(:remove_method, name) }
  end

  def test_the_glow_skips_what_is_right_of_the_drawn_lines
    texts = ["first 한글 line", "", "  two  words", "한", "x" * 30, "end 🙂"]
    lines = texts.map { |text| Ratatui::Line.new([Ratatui::Span.raw(text)]) }
    glow = [[3, Ratatui::Style.new.fg(:red), nil], [25, Ratatui::Style.new.fg(:blue), nil]]
    Ratatui::Terminal.test(30, 8).draw do |frame|
      frame.render_widget(Ratatui::Widgets::Paragraph.new(Ratatui::Text.new(lines)), Ratatui::Rect.new(0, 0, 30, 6))
      [0..5, 2..3, 1..1, 4..5].each do |rows|
        whole, styled = lit(frame) { @effects.light(frame, glow, rows: rows, width: 30) }
        short, same = lit(frame) { @effects.light(frame, glow, rows: rows, width: 30, lines: lines) }

        assert_equal styled, same
        assert_operator short, :<=, whole
      end
      reads, = lit(frame) { @effects.light(frame, [[2, Ratatui::Style.new, nil]], rows: 5..5, width: 30, lines: lines) }

      assert_operator reads, :<=, 5
    end
  end
end
