# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "json"
require "tlruby"
require "tlruby/tools/edit"
require "tlruby/tools/write"
require "tlruby/session/export/page"
require_relative "../support/clocked_app"
require_relative "../support/session_files"
require_relative "../support/timing"
require_relative "../support/tui_session"

# Changes to files as the screen shows them: what the real edit and write tools
# did, what a command printed and what the model wrote in its answer.
module DiffScene
  ROWS = 60

  def setup
    @folder = ScreenFolder.make
    @clocked = ClockedApp.new(cols: 80, rows: ROWS)
    @calls = 0
  end

  def teardown
    FileUtils.chmod_R(0o700, @folder)
    FileUtils.rm_rf(@folder)
  end

  def file(name, content)
    path = File.join(@folder, name)
    File.binwrite(path, content)
    path
  end

  # Runs the real tool and tells the screen of it as the agent loop does.
  def run_tool(tool, arguments, clocked: @clocked)
    id = "c#{@calls += 1}"
    send_event(clocked, "tool_execution_start", tool_call_id: id, tool_name: tool.name, args: arguments)
    result = begin
      tool.execute(arguments, signal: nil)
    rescue StandardError => error
      TLRuby::Tools::Result.text(error.message, is_error: true)
    end
    finish_tool(clocked, id, result)
    result
  end

  def edit(path, old, new)
    run_tool(TLRuby::Tools::Edit.new(cwd: @folder),
             { "path" => path, "edits" => [{ "oldText" => old, "newText" => new }] })
  end

  def write(path, content) = run_tool(TLRuby::Tools::Write.new(cwd: @folder), { "path" => path, "content" => content })

  # A call whose result is given as it is, such as the output of a command.
  def tool(name, arguments, said, details: {}, clocked: @clocked)
    id = "c#{@calls += 1}"
    send_event(clocked, "tool_execution_start", tool_call_id: id, tool_name: name, args: arguments)
    finish_tool(clocked, id, TLRuby::Tools::Result.text(said, details: details))
  end

  def bash(said) = tool("bash", { "command" => "git diff" }, said)

  def finish_tool(clocked, id, result)
    send_event(clocked, "tool_execution_end", tool_call_id: id, result: result, is_error: result.is_error)
    clocked.draw
  end

  def send_event(clocked, type, **fields) = clocked.app.receive(TLRuby::Agent::Event.new(type: type, **fields))

  def expand
    @clocked.app.handle({ type: :key, key: "o", modifiers: [:ctrl], kind: :press })
    # It unfolds row by row.
    @clocked.settle
  end

  def screen = @clocked.lines.map(&:rstrip)

  # The first row of a diff that begins with +start+.
  def diff_row(start) = screen.find { |line| line.start_with?("   #{start}") }

  # No counts in a title and no numbered row of a diff.
  def refute_diff = refute_match(/\+\d+ -\d+|^ {3}[+-] *\d/, screen.join("\n"))

  def assert_row(text) = assert_includes(screen, "   #{text}", screen.join("\n"))

  def refute_shown(text) = refute_includes(screen.join("\n"), text)

  # What a cell drawn in +role+ tells as its foreground.
  def colour(role) = TLRuby::TUI::Theme.current.fetch(role).fg&.to_s || "Reset"

  # The foreground colours +text+ is drawn in.
  def colours(text) = @clocked.cells_of(text).map { |cell| cell[1] }.uniq

  def assert_drawn(role, *texts)
    texts.each { |text| assert_equal [colour(role)], colours(text), "#{text.inspect} is not drawn as #{role}" }
  end

  def bold?(text) = @clocked.cells_of(text).all? { |cell| cell[3] }
end

class DiffViewTest < Minitest::Test
  include DiffScene

  # ledger: REQ-TUI-15 "edit의 결과"
  def test_an_edit_shows_numbered_lines_counts_colours_and_the_changed_word
    file("notes.txt", "one\nalpha beta gamma\nthree\n")
    result = edit("notes.txt", "beta", "delta")

    assert_row " 1 one"
    assert_row "-2 alpha beta gamma"
    assert_row "+2 alpha delta gamma"
    assert_row " 3 three"
    assert_includes screen.join("\n"), "edit notes.txt  +1 -1"
    refute_equal colour(:added), colour(:removed)
    assert_drawn :removed, "-2 alpha beta gamma", "-1"
    assert_drawn :added, "+2 alpha delta gamma", "+1"
    assert_drawn :muted, " 3 three"
    assert_equal "beta", @clocked.reversed_in("-2 alpha beta gamma")
    assert_equal "delta", @clocked.reversed_in("+2 alpha delta gamma")
    refute_shown "Successfully replaced"
    assert_match(/\ASuccessfully replaced 1 block/, result.content.first.text, "the model is told as before")
  end

  # ledger: REQ-TUI-15 "있던 파일을 덮어쓴 write"
  def test_a_write_over_a_file_shows_what_changed
    file("list.txt", "a\nb\nc\n")
    result = write("list.txt", "a\nfirst new\nsecond new\nc\n")

    assert_includes screen.join("\n"), "write list.txt  +2 -1"
    assert_row " 1 a"
    assert_row "-2 b"
    assert_row "+2 first new"
    assert_row "+3 second new"
    assert_row " 3 c"
    assert_drawn :removed, "-2 b"
    assert_drawn :added, "+2 first new", "+3 second new"
    assert_empty @clocked.reversed_in("+2 first new"), "two lines took the place of one"
    assert_equal "Successfully wrote to list.txt", result.content.first.text
  end

  # ledger: REQ-TUI-15 "새 파일을 만든 write"
  def test_a_write_of_a_new_file_shows_every_line_as_added
    write("fresh.txt", "first\nsecond\n")

    assert_includes screen.join("\n"), "write fresh.txt  +2 -0"
    assert_row "+1 first"
    assert_row "+2 second"
    assert_drawn :added, "+1 first", "+2 second"
    assert_equal "first\nsecond\n", File.read(File.join(@folder, "fresh.txt"))
  end

  def test_closed_output_keeps_the_end_of_a_command_and_the_start_of_anything_else
    said = (1..8).map { |number| "row #{number}" }.join("\r\n")
    bash(said)
    tool("read", { "path" => "rows.txt" }, "#{said}\n\n\n")

    assert_equal ["▸ ... (3 more lines · click to expand)", "row 4", "row 5", "row 6", "row 7", "row 8"],
                 screen.map(&:strip).each_cons(6).find { |rows| rows.first.start_with?("▸") }
    assert_equal ["row 1", "row 2", "row 3", "row 4", "row 5", "▸ ... (3 more lines · click to expand)"],
                 screen.map(&:strip).each_cons(6).find { |rows| rows.first == "row 1" }
  end

  def test_opened_output_shows_every_line_and_a_very_long_one_whole
    long = "#{"a" * 2000}#{"b" * 2000}c"
    tool("read", { "path" => "long.txt" }, "first\n\n#{long}\nlast")
    expand
    shown = screen.map(&:strip)

    assert_includes shown, "last"
    assert_equal 2000, shown.join.count("b")
    assert_includes shown, "c"
  end

  # ledger: REQ-TUI-15 "git diff의 출력"
  def test_the_output_of_git_diff_is_coloured_by_its_structure
    bash(<<~DIFF)
      diff --git a/app.rb b/app.rb
      index 1111111..2222222 100644
      --- a/app.rb
      +++ b/app.rb
      @@ -1,3 +1,3 @@ def run
       start
      -stop_old
      +stop_new
       done
    DIFF

    assert_row "▸ ... (4 more lines · click to expand)"
    assert_drawn :removed, "-stop_old"
    assert_drawn :added, "+stop_new"
    assert_drawn :accent, "@@ -1,3 +1,3 @@ def run"
    assert_drawn :code, " start"
    expand

    ["diff --git a/app.rb b/app.rb", "index 1111111..2222222 100644", "--- a/app.rb", "+++ b/app.rb"].each do |header|
      assert_row header
      assert bold?(header), "#{header.inspect} is a header"
      assert_drawn :strong, header
    end
    assert_drawn :added, "+stop_new"
    assert_empty @clocked.reversed_in("+stop_new"), "words are marked in a diff of a file alone"
  end

  def test_output_cut_at_its_start_is_coloured_from_the_first_whole_hunk
    bash("-lost\n+found\n@@ -10,2 +10,2 @@\n-before\n+after\n kept\n\n[Showing lines 9-15 of 40]\n")
    expand

    assert_drawn :output, "-lost", "+found"
    assert_drawn :removed, "-before"
    assert_drawn :added, "+after"
    assert_drawn :output, "[Showing lines 9-15 of 40]"
  end

  def test_a_hunk_cut_at_its_end_is_coloured_as_far_as_it_goes
    bash("--- a\t2026-01-01\n+++ b\t2026-01-02\n@@ -1,40 +1,40 @@\n-gone\n+came\n")

    assert_drawn :removed, "-gone"
    assert_drawn :added, "+came"
    assert_drawn :accent, "@@ -1,40 +1,40 @@"
  end

  # ledger: REQ-TUI-15 "+나 -로 시작하지만 diff가 아닌 출력"
  def test_output_that_only_starts_with_plus_or_minus_stays_plain
    plain = ["- item one", "+ item two", "--- a/heading", "+++ b/heading", "@@ -1,2 +1,2 @@", "diff --git is a command"]
    bash("#{plain.join("\n")}\n")
    expand

    assert_drawn :output, *plain
    bash("@@ -1 +1 @@\n-old\n+new\n+ not of the hunk\n- nor this\n")

    assert_drawn :added, "+new"
    assert_drawn :output, "+ not of the hunk", "- nor this"
  end

  # ledger: REQ-TUI-15 "답 안의 diff 코드 블록"
  def test_a_diff_block_of_an_answer_is_coloured
    @clocked.finish_answer("Change:\n\n```diff\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n-old\n+new\n kept\n```\n\n" \
                           "-after\n\n~~~patch\n+loose\n-lines\n~~~\n\n```text\n-x\n```\n")
    @clocked.draw

    assert_drawn :removed, "-old", "-lines"
    assert_drawn :added, "+new", "+loose"
    assert_drawn :accent, "@@ -1,2 +1,2 @@"
    assert_drawn :strong, "--- a/x", "+++ b/x"
    assert_drawn :code, " kept", "-x"
    assert_drawn :text, "-after"
  end

  # ledger: REQ-TUI-15 "한글과 탭이 있는 줄"
  def test_korean_text_and_tabs_wrap_and_are_cut_at_the_window_s_width
    sentence = "한글이 아주 긴 문장을 여러 번 되풀이해서 창보다 넓게 만든다"
    @clocked.resize(30, ROWS)
    write("korean.txt", "\t#{sentence}\n\t\t끝\n")

    row = diff_row("+1 ")
    # A row wider than the window would lose its mark at the edge.
    assert row.end_with?("…"), row.inspect
    assert_row "+2       끝"
    expand

    rows = screen.drop_while { |line| !line.start_with?("   +1 ") }.take_while { |line| !line.start_with?("   +2 ") }
    assert_operator rows.size, :>, 2, screen.join("\n")
    assert rows.drop(1).all? { |line| line.start_with?("      ") }, "rows go on under the text: #{rows.inspect}"
    said = rows.map(&:strip).join.delete(" ")
    assert_includes said, sentence.delete(" ")
    assert_equal colour(:added), @clocked.cells_of("만").first[1], "a row that goes on keeps the colour"
  end

  # ledger: REQ-TUI-15 "접었다가 펼침"
  def test_ctrl_o_opens_every_tool_output_and_closes_it_again
    write("long.txt", (1..30).map { |number| "line #{number}\n" }.join)
    tool("read", { "path" => "notes" }, (1..9).map { |number| "read #{number}" }.join("\n"))

    assert_row "+10 line 10"
    assert_row "▸ ... (20 more lines · click to expand)"
    assert_row "▸ ... (4 more lines · click to expand)"
    refute_shown "line 11"
    refute_shown "read 6"
    expand

    assert_row "+11 line 11"
    assert_row "+30 line 30"
    assert_row "read 9"
    refute_shown "more lines"
    write("later.txt", (1..12).map { |number| "later #{number}\n" }.join)

    assert_row "+12 later 12"
    expand

    refute_shown "line 11"
    refute_shown "later 11"
    refute_shown "read 6"
    assert_row "▸ ... (20 more lines · click to expand)"
    assert_row "▸ ... (2 more lines · click to expand)"
  end

  def test_opening_keeps_the_place_that_is_read
    6.times { |number| write("f#{number}.txt", (1..30).map { |line| "f#{number} line #{line}\n" }.join) }
    @clocked.resize(80, 20)
    @clocked.app.handle({ type: :key, key: :page_up, modifiers: [], kind: :press })
    @clocked.draw
    top = screen.first
    assert_includes top, "f3 line 10"
    expand

    assert_equal top, screen.first, screen.join("\n")
    refute_shown "f5 line 30"
    refute_shown "New messages"
  end

  # ledger: REQ-TUI-15 "창 너비를 바꿈"
  def test_a_change_of_width_draws_the_diff_anew
    long = "value = #{"word " * 14}end"
    file("wide.txt", "#{long}\n")
    @clocked.resize(100, ROWS)
    edit("wide.txt", "end", "stop")

    assert_row "+1 #{long.sub("end", "stop")}"
    @clocked.resize(40, ROWS)

    cut = diff_row("+1 ")
    assert cut.end_with?("…"), cut.inspect
    assert_operator Ratatui::Span.raw(cut).width, :<=, 40
    expand
    rows = screen.drop_while { |line| !line.start_with?("   +1 ") }.take_while { |line| !line.strip.empty? }
    assert_operator rows.size, :>=, 2, screen.join("\n")
    assert_includes rows.map(&:strip).join(" "), "word stop"
    assert_equal "stop", @clocked.reversed_in("stop")
    @clocked.resize(100, ROWS)

    assert_row "+1 #{long.sub("end", "stop")}"
  end

  # ledger: REQ-TUI-15 "흐름 중에 덜 닫힌 diff 블록"
  def test_a_diff_block_is_coloured_while_it_streams
    @clocked.start_answer
    @clocked.answer("```diff\n-gone\n+com")
    @clocked.settle

    assert_drawn :removed, "-gone"
    assert_drawn :added, "+com"
    @clocked.answer("```diff\n-gone\n+coming\n context\n")
    @clocked.settle

    assert_drawn :added, "+coming"
    assert_drawn :code, " context"
    @clocked.finish_answer("```diff\n-gone\n+coming\n context\n```\n\n-done")
    @clocked.settle

    assert_drawn :removed, "-gone"
    assert_drawn :text, "-done"
  end

  # ledger: REQ-TUI-15 "테마를 바꿈"
  def test_a_change_of_theme_recolours_what_is_shown
    file("t.txt", "old word\n")
    edit("t.txt", "old", "new")
    before = [colours("+1 new word"), colours("-1 old word")]
    @clocked.app.background(:light)
    @clocked.draw

    assert_drawn :added, "+1 new word"
    assert_drawn :removed, "-1 old word"
    assert_equal ["#005f3a"], colours("+1 new word").map(&:downcase)
    refute_equal before, [colours("+1 new word"), colours("-1 old word")]
    assert_equal "new", @clocked.reversed_in("+1 new word")
  end

  # ledger: REQ-TUI-15 "diff 정보가 없는 옛 대화는 지금처럼 글로 보임"
  def test_a_result_without_details_is_shown_as_its_text
    tool("edit", { "path" => "old.txt" }, "Successfully replaced 1 block(s) in old.txt.")
    tool("write", { "path" => "old.txt" }, "Successfully wrote to old.txt")

    assert_row "Successfully replaced 1 block(s) in old.txt."
    assert_row "Successfully wrote to old.txt"
    assert_drawn :output, "Successfully wrote to old.txt"
    refute_diff
    refute_shown "No diff"
  end

  # ledger: REQ-TUI-15 "실패한 edit은 오류 글을 보임"
  def test_a_failed_edit_shows_the_error
    file("f.txt", "content\n")
    result = edit("f.txt", "absent", "other")

    assert result.is_error
    assert_includes screen.join("\n"), "Could not find"
    refute_diff
  end

  # ledger: REQ-TUI-15 "diff 안의 제어 문자가 화면에서 실행되지 않음"
  def test_control_characters_in_a_diff_never_reach_the_screen
    hostile = "safe\n\e]52;c;aGk=\a copied\n\e[31mred\e[0m\rtail\b\n\e]0;title starts\nkeep me\n\a end\n"
    write("hostile.txt", hostile)
    bash("@@ -1 +1 @@\n-\e[2Jwipe\n+\e]8;;http://x\e\\link\x7F\n")
    @clocked.finish_answer("```diff\n+\e[5mblink\n-\u009b31mc1\n```")
    @clocked.draw
    expand

    cells = @clocked.picture.flatten(1).map(&:first)
    assert_empty cells.grep(/[\x00-\x1f\x7f\u0080-\u009f]/)
    ["+1 safe", "copied", "red", "tail", "keep me", "end", "wipe", "link", "blink", "c1"].each do |text|
      assert_includes screen.join("\n"), text
    end
    refute_shown "aGk="
    assert_equal hostile, File.binread(File.join(@folder, "hostile.txt")), "the file is written as it was given"
  end

  def test_a_sixteen_colour_terminal_tells_by_the_signs_alone
    @clocked = ClockedApp.new({ "TERM" => "xterm" }, cols: 80, rows: ROWS)
    file("c.txt", "one two\n")
    edit("c.txt", "two", "three")

    assert_row "-1 one two"
    assert_row "+1 one three"
    assert_equal ["Reset"], colours("+1 one three")
    assert_equal ["Reset"], colours("-1 one two")
    assert_equal "three", @clocked.reversed_in("+1 one three")
  end

  def test_a_write_that_has_no_diff_says_why_and_writes_the_file
    file("blob", "\x00\x01\x02")
    file("latin", "caf\xE9\n".b)
    file("huge", "x" * 2_000_000)
    { "blob" => "the old content is not text", "latin" => "the old content is not text",
      "huge" => "the old content is larger than 512KB" }.each do |name, why|
      result = write(name, "now text\n")

      assert_row "No diff: #{why}"
      assert_row "Successfully wrote to #{name}"
      assert_equal "Successfully wrote to #{name}", result.content.first.text
      assert_equal "now text\n", File.binread(File.join(@folder, name))
      refute result.details.key?(:diff)
    end
    assert_equal "the new content is larger than 512KB", write("big", "y\n" * 400_000).details[:noDiff]
    assert_equal "the new content is not text", write("nul", "a\x00b").details[:noDiff]
  end

  def test_a_write_over_a_device_or_an_unreadable_file_reports_it
    assert_equal "the old content is not a regular file", write("/dev/null", "gone\n").details[:noDiff]
    skip "root reads every file" if Process.uid.zero?

    path = file("secret", "old\n")
    File.chmod(0o200, path)
    result = write("secret", "new\n")
    File.chmod(0o600, path)

    refute result.is_error, result.content.first.text
    assert_equal "the old content could not be read (EACCES)", result.details[:noDiff]
    assert_equal "new\n", File.read(path)
  end

  def test_a_write_that_changes_nothing_is_shown_as_its_text
    file("same.txt", "same\r\nlines\r\n")
    result = write("same.txt", "same\nlines\n")

    assert_row "Successfully wrote to same.txt"
    refute_diff
    assert_empty result.details[:diff]
  end

  def test_the_exported_file_colours_the_same_diffs
    file("e.txt", "say <b>hi</b>\n")
    edited = TLRuby::Tools::Edit.new(cwd: @folder)
                                .execute({ "path" => "e.txt", "edits" => [{ "oldText" => "hi", "newText" => "bye" }] },
                                         signal: nil)
    records = [
      exported_call("c1", "edit", { "path" => "e.txt" }),
      exported_result("c1", "edit", edited.content.first.text, JSON.parse(JSON.generate(edited.details))),
      exported_call("c2", "bash", { "command" => "git diff" }),
      exported_result("c2", "bash", "@@ -1 +1 @@\n-<script>a()</script>\n+b\n+ plain\n", nil),
      { "type" => "message", "message" => { "role" => "bashExecution", "command" => "diff -u a b",
                                            "output" => "@@ -1 +1 @@\n-left\n+right\n", "exitCode" => 1,
                                            "timestamp" => 1 } },
      { "type" => "message",
        "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "```diff\n+said\n```" }] } }
    ]
    page = TLRuby::Session::Export::Page.render({ "cwd" => @folder }, "diffs", chained(records), pause: -> {})

    assert_includes page, '<span class="added">+1</span> <span class="removed">-1</span>'
    assert_includes page, '<span class="removed">-1 say &lt;b&gt;</span><span class="removed_word">hi</span>'
    assert_includes page, '<span class="added_word">bye</span>'
    assert_includes page, '<span class="removed">-&lt;script&gt;a()&lt;/script&gt;</span>'
    assert_includes page, '<span class="added">+b</span>'
    assert_includes page, '<span class="removed">-left</span>'
    assert_includes page, '<span class="added">+right</span>'
    assert_match(%r{<span class="added">\s*\+said</span>}, page)
    refute_includes page, "<script>"
    refute_includes page, '<span class="added">+ plain'
    refute_includes page, "Successfully replaced"
    %w[added removed added_word removed_word accent strong].each { |name| assert_includes page, ".#{name} {" }
  end

  private

  def exported_call(id, name, arguments)
    { "type" => "message",
      "message" => { "role" => "assistant",
                     "content" => [{ "type" => "toolCall", "id" => id, "name" => name, "arguments" => arguments }] } }
  end

  def exported_result(id, name, text, details)
    message = { "role" => "toolResult", "toolCallId" => id, "toolName" => name,
                "content" => [{ "type" => "text", "text" => text }], "isError" => false, "timestamp" => 1 }
    message["details"] = details if details
    { "type" => "message", "message" => message }
  end

  def chained(records)
    records.each_with_index.map do |record, index|
      record.merge("id" => "e#{index}", "parentId" => (index.zero? ? nil : "e#{index - 1}"))
    end
  end
end

# A saved conversation opened again by the real program on a terminal.
class DiffViewReopenTest < Minitest::Test
  include SessionFiles
  include TUISession

  ADDED = TLRuby::TUI::Theme::TONES.fetch(:dark).fetch(:added)
  REMOVED = TLRuby::TUI::Theme::TONES.fetch(:dark).fetch(:removed)

  # ledger: REQ-TUI-15 "저장된 대화를 다시 엶"
  def test_a_saved_conversation_shows_its_diffs_again
    ScreenFolder.make do |base|
      project = File.join(base, "project")
      FileUtils.mkdir_p(project)
      path = saved_conversation(File.join(base, "session.jsonl"), File.realpath(project))
      env = { "COLORTERM" => "truecolor", "COLORFGBG" => "15;0" }
      with_screen(env: env, args: ["--session", path], project: project) do |screen, *|
        screen.wait_for("Successfully wrote to b.txt", "the conversation was not shown again")

        assert_coloured(screen)
        assert_includes screen.text, "edit a.txt  +1 -1"
        assert_includes screen.text, "Successfully wrote to b.txt"
        screen.type("\x14")
        screen.wait_for("Read only", "the transcript never opened") if screen.text.include?("Ctrl+T")
      end
    end
  end

  private

  def assert_coloured(screen)
    { "-2 old line" => REMOVED, "+2 new line" => ADDED }.each do |text, rgb|
      row = screen.row_of(text)
      cells = screen.styled.fetch(row)
      column = screen.lines.fetch(row).index(text)
      assert_equal rgb, cells.fetch(column)[1].fg, "#{text.inspect} lost its colour"
    end
  end

  def saved_conversation(path, project)
    calls = [{ type: "toolCall", id: "c1", name: "edit", arguments: { path: "a.txt" } },
             { type: "toolCall", id: "c2", name: "write", arguments: { path: "b.txt" } }]
    turn = said("a2", "a1", "assistant", "", content: calls, stopReason: "toolUse")
    write_session(path, header(project), said("a1", nil, "user", "고쳐 줘"), turn,
                  result("a3", "a2", "c1", "edit", "Successfully replaced 1 block(s) in a.txt.",
                         details: { diff: " 1 first\n-2 old line\n+2 new line" }),
                  result("a4", "a3", "c2", "write", "Successfully wrote to b.txt"),
                  said("a5", "a4", "assistant", "done"))
  end

  def result(id, parent, call, name, text, details: nil)
    message = { role: "toolResult", toolCallId: call, toolName: name, content: [{ type: "text", text: text }],
                isError: false, timestamp: 1 }
    message[:details] = details if details
    entry("message", id, parent, message: message)
  end
end

# Which words of a pair of lines are marked, and which pairs are too long for it.
class DiffViewWordsTest < Minitest::Test
  MARKS = %i[added_word removed_word].freeze

  # ledger: REQ-FOLLOW-33
  def test_short_multilingual_diff_rows_reuse_their_runs_and_narrow_rows_still_wrap
    cells = TLRuby::TUI::Cells
    runs = [["+1 ", :added], ["한Ae\u0301", :added], ["🙂", :added_word]]

    assert_equal 9, cells.line(runs).width
    assert_equal [runs], cells.hanging(runs, 9)
    assert_equal [runs.take(2), [["   ", :text], ["🙂", :added_word]]], cells.hanging(runs, 8)
    assert_same runs, cells.hanging(runs, 120).fetch(0)
  end

  # Whether any part of the rows of +diff+ is marked, row by row.
  def marked(diff)
    TLRuby::TUI::DiffView.numbered(diff).map { |row| row.any? { |_, role| MARKS.include?(role) } }
  end

  def test_a_long_line_with_one_word_changed_is_still_marked
    line = "word " * 300

    assert_equal [true, true], marked("-1 #{line}old #{line}\n+1 #{line}new #{line}")
  end

  def test_a_pair_of_lines_too_far_apart_is_not_marked_and_the_next_one_is
    far = "-1 #{"a b " * 450}\n+1 #{"c d " * 450}"

    assert_equal [false, false], marked(far)
    assert_equal [false, false, false, true, true], marked("#{far}\n 2 kept\n-3 old one\n+3 new one")
  end

  def test_the_words_of_a_diff_are_compared_up_to_a_bound
    pairs = Array.new(400) { |at| "-#{at} #{"a b " * 40}\n+#{at} #{"c d " * 40}\n #{at} kept" }
    found = marked(pairs.join("\n")).each_slice(3).map(&:first)

    assert found.first, "the first pair is not marked"
    refute found.last, "every pair was compared"
    assert_equal found, found.sort_by { |one| one ? 0 : 1 }, "a pair was marked after one was left out"
  end
end

# What a diff of 10,000 lines costs at a frame, in a process of its own.
class DiffViewTimeTest < Minitest::Test
  include Timing

  def test_a_diff_of_ten_thousand_lines_costs_at_most_1_ms_a_screen
    times = scene_times("long_diff")

    assert_operator lowest_round(times.fetch("rows")), :<=, 1.0
    frames = timing("frames with a diff of 10,000 lines", times.fetch("frames"))
    assert_operator frames.median, :<=, 8.0
  end

  # Pairs of long lines that share no word cost the square of their words.
  def test_the_words_of_long_lines_are_marked_in_bounded_time
    diffs = [[30, 475], [400, 110]].map do |pairs, words|
      Array.new(pairs) { |at| "-#{at} #{"a b " * words}\n+#{at} #{"c d " * words}\n #{at} kept" }.join("\n")
    end

    took = Array.new(3) { timed { diffs.each { |diff| TLRuby::TUI::DiffView.numbered(diff) } } }
    assert_operator timing("word marks of long lines", took).median, :<=, 500.0
  end

  private

  def lowest_round(times)
    times.each_slice(times.size / Timing::ROUNDS).map.with_index do |round, number|
      timing("rows of a diff, round #{number + 1}", round)
      round.sum / round.size
    end.min
  end
end
