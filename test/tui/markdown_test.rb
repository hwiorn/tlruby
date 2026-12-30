# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/tui/markdown"

class MarkdownFenceTest < Minitest::Test
  # The kind of each of +lines+, read one after the other (:code for any line
  # inside an open fence, marked by the dim "│ " border).
  def styles(*lines)
    markdown = TLRuby::TUI::Markdown.new
    lines.map do |line|
      runs = markdown.line(line).first
      runs.first == ["│ ", :dim] ? :code : runs.first&.last
    end
  end

  def test_a_shorter_fence_inside_a_block_does_not_close_it
    assert_equal %i[dim code code code dim heading], styles("````md", "```ruby", "# no heading", "```", "````", "# yes")
    assert_equal %i[dim code dim text], styles("~~~~", "~~~", "~~~~~", "plain")
  end

  def test_a_fence_of_the_other_character_does_not_close_a_block
    assert_equal %i[dim code code dim text], styles("```", "~~~", "# x", "```", "plain")
    assert_equal %i[dim code dim text], styles("~~~", "```", "~~~", "plain")
  end

  def test_a_fence_with_an_info_string_does_not_close_a_block
    assert_equal %i[dim code code dim text], styles("```", "```ruby", "x", "```  ", "plain")
  end

  def test_a_diff_block_holds_the_fences_it_shows
    assert_equal %i[dim added code removed dim text], styles("````diff", "+new", " ```", "-old", "````", "plain")
  end

  # The line that still streams is read by a copy, which leaves what is open.
  def test_a_copy_reads_a_fence_without_closing_the_block_of_the_original
    markdown = TLRuby::TUI::Markdown.new
    markdown.line("````")
    copy = markdown.dup

    assert_equal :dim, copy.line("````").first.first.last
    inside_runs = markdown.line("still inside").first
    assert_equal :dim, inside_runs.first.last
    assert_equal :code, inside_runs[1].last
  end

  def test_collapses_prose_double_spaces_while_preserving_code_and_indentation
    markdown = TLRuby::TUI::Markdown.new
    prose = "`voc_try.wav`의  되읽기가  원문과  비슷하면  보코더와  `mel  spec`  규약은  맞는  것이고"
    runs, _ = markdown.line(prose)
    rendered = runs.map(&:first).join
    assert_equal "voc_try.wav의 되읽기가 원문과 비슷하면 보코더와 mel  spec 규약은 맞는 것이고", rendered

    # Leading indentation and fenced code blocks keep exact spacing.
    indented, _ = markdown.line("    두  칸  들여쓰기")
    assert_equal "    두 칸 들여쓰기", indented.map(&:first).join

    open_runs, _ = markdown.line("```ruby")
    open_text = open_runs.map(&:first).join
    refute_includes open_text, "```"
    assert_includes open_text, "╭─ ruby"

    code_runs, _ = markdown.line("a  =  1")
    assert_equal "│ a  =  1", code_runs.map(&:first).join

    close_runs, _ = markdown.line("```")
    close_text = close_runs.map(&:first).join
    refute_includes close_text, "```"
    assert_includes close_text, "╰"
  end

  def test_code_fence_borders_extend_past_content
    rows = TLRuby::TUI::Markdown.render_lines(["```ruby", "very_long_line_for_fence_width_check_1234567890", "```"])
    top = rows.first.first.map(&:first).join
    body = rows[1].first.map(&:first).join.rstrip
    bottom = rows.last.first.map(&:first).join
    top_w = TLRuby::TUI::Markdown.display_width(top)
    body_w = TLRuby::TUI::Markdown.display_width(body)
    bot_w = TLRuby::TUI::Markdown.display_width(bottom)
    assert_operator top_w, :>=, body_w + 8
    assert_equal top_w, bot_w
  end

  def test_unlabeled_fence_uses_code_label_and_language_syntax_highlighting
    markdown = TLRuby::TUI::Markdown.new
    open_runs, _ = markdown.line("```")
    assert_equal "code", open_runs[1].first
    assert_equal :accent, open_runs[1].last
    assert_includes open_runs.map(&:first).join, "╭─ code"

    # Generic / shell code highlights commands, env assignments, flags, vars, and numbers.
    shell_runs, _ = markdown.line("W=/tmp/a.wav; python -I run.py $W 11025 # note")
    by_text = shell_runs.to_h
    assert_equal :accent, by_text["W"]
    assert_equal :inline, by_text["-I"]
    assert_equal :accent, by_text["$W"]
    assert_equal :warning, by_text["11025"]
    assert_equal :dim, by_text["# note"]
    markdown.line("```")

    # Ruby code highlights keywords, strings, symbols, constants, and numbers.
    markdown.line("```ruby")
    rb_runs, _ = markdown.line('def greet(name = "ruby"); TLRuby::VERSION; :ok; 42; end')
    rb_map = rb_runs.to_h
    assert_equal :ruby, rb_map["def"]
    assert_equal :added, rb_map['"ruby"']
    assert_equal :accent, rb_map["TLRuby"]
    assert_equal :accent, rb_map[":ok"]
    assert_equal :warning, rb_map["42"]
    assert_equal :ruby, rb_map["end"]
    markdown.line("```")

    # JSON highlights keys vs string/number/boolean values.
    markdown.line("```json")
    json_runs, _ = markdown.line('{"name": "tlruby", "count": 3, "ok": true}')
    json_map = json_runs.to_h
    assert_equal :inline, json_map['"name"']
    assert_equal :added, json_map['"tlruby"']
    assert_equal :warning, json_map["3"]
    assert_equal :warning, json_map["true"]
    markdown.line("```")
  end

  def test_progressive_and_finalized_table_rendering_with_alignment
    # Step 1: Streaming partial table (header + sep + partial row) draws open box borders progressively
    partial = [
      "| Model | Score |",
      "| :--- | ---: |",
      "| DeepSeek | 9"
    ]
    live_rows = TLRuby::TUI::Markdown.render_lines(partial, streaming: true).map { |runs, _| runs.map(&:first).join }
    assert_equal 4, live_rows.size
    assert live_rows[0].start_with?("┌─")
    assert_includes live_rows[1], "│ Model    │ Score │"
    assert live_rows[2].start_with?("├─")
    assert_includes live_rows[3], "│ DeepSeek │     9 │"
    refute live_rows.last.start_with?("└─"), "streaming table stays open until completed"

    # Step 2: Finalized table widens all columns uniformly and closes bottom border
    full = [
      "| Model | Score |",
      "| :--- | ---: |",
      "| DeepSeek | 98 |",
      "| Claude Opus | 100 |"
    ]
    final_rows = TLRuby::TUI::Markdown.render_lines(full, streaming: false).map { |runs, _| runs.map(&:first).join }
    assert_equal 6, final_rows.size
    assert_equal final_rows[0].length, final_rows[2].length
    assert_equal final_rows[0].length, final_rows[5].length
    assert final_rows[0].start_with?("┌─")
    assert final_rows[5].start_with?("└─")
    assert_includes final_rows[1], "│ Model       │ Score │"
    assert_includes final_rows[4], "│ Claude Opus │   100 │"
  end
end
