# frozen_string_literal: true

require "tlruby/tui/diff_view"
require "tlruby/tui/markdown"
require "tlruby/tui/transcript"
require "tlruby/tui/picker"
require "tlruby/tui/editor"
require "tlruby/tui/held_input"
require "tlruby/tui/scrollback"
require "tlruby/tui/search"
require "tlruby/tui/unwrap"
require "tlruby/tui/todo_panel"
require "tlruby/tui/status_line"
require "tlruby/tui/logo"
require "tlruby/tui/motion"
require "tlruby/todo"

module TLRubyBench
  module Suites
    def self.register_rendering(runner)
      # 5,000-line unified diff
      diff_5000 = (1..2500).map do |i|
        if (i % 4).zero?
          "- #{i}   old_handler_#{i}(req, limit: 100, retries: 2)\n" \
          "+ #{i}   new_handler_#{i}(req, limit: 250, retries: 5, timeout: 10)"
        else
          "  #{i}   keep_line_#{i}(req)"
        end
      end.join("\n")

      # 10,000-line unified patch for DiffView.unified role classification
      unified_10k = ["diff --git a/lib/big.rb b/lib/big.rb", "--- a/lib/big.rb", "+++ b/lib/big.rb"]
      100.times do |h|
        unified_10k << "@@ -#{h * 50 + 1},50 +#{h * 50 + 1},50 @@ def block_#{h}"
        49.times do |j|
          unified_10k << "-  old_call_#{h}_#{j}(value)"
          unified_10k << "+  new_call_#{h}_#{j}(value, fast: true)"
        end
      end

      # 200 pairs of wide (~220-char) modified lines for word-level diff stress
      wide_diff = (1..200).map do |i|
        prefix = "result_#{i} = pipeline.execute(request_id: #{i}, tenant: 'acme', region: 'ap-northeast-2', "
        "- #{i}   #{prefix}timeout_ms: 1500, retries: 3, fallback: :legacy_handler, trace: false, mode: :sync)\n" \
        "+ #{i}   #{prefix}timeout_ms: 3000, retries: 5, fallback: :modern_handler, trace: true, mode: :async)"
      end.join("\n")

      # 2,000 mixed markdown lines
      md_2000 = (1..2000).map do |i|
        case i % 6
        when 0 then "### Heading #{i} — **Rendering** `TLRuby::TUI`"
        when 1 then "- Item #{i}: *italic* + `code_#{i}` + 한글 렌더링 테스트"
        when 2 then "```ruby"
        when 3 then "  def render_#{i}(frame) = frame.draw(#{i})"
        when 4 then "```"
        else "Paragraph line #{i} measuring streaming markdown throughput and allocation pressure."
        end
      end

      # 500 CJK + emoji + ASCII lines to wrap at 80 cols
      cjk_wrap_lines = (1..500).map do |i|
        [["[#{i}] 한글과 English 그리고 🚀 이모지 혼합 출력 라인 렌더링 벤치마크입니다. " * 2, :text]]
      end

      # 2,000 Scrollback::Line rows for Cells.layout -> Ratatui::Line conversion
      layout_lines = (1..2000).map do |i|
        TLRuby::TUI::Scrollback::Line.new(
          runs: [["[#{i}] ", :dim], ["render_row_#{i} ", :accent], ["한글과 English 혼합 출력 테스트 라인", :text]]
        )
      end

      # Pre-built 5,000-line Scrollback for viewport paging & search
      sb_layout = ->(line, width) { TLRuby::TUI::Cells.layout(line, width) }
      sb_5000 = TLRuby::TUI::Scrollback.new(sb_layout)
      sb_seed_lines = (1..5000).map do |i|
        tag = (i % 100).zero? ? "NEEDLE_TARGET_#{i}" : "regular_output_#{i}"
        TLRuby::TUI::Scrollback::Line.new(runs: [["#{i}: #{tag} — streaming terminal transcript row", :text]])
      end
      sb_5000.append(sb_seed_lines)
      sb_5000.resize(120, 40)

      # 250 KB wrapped Korean/English paste for Unwrap.join
      unwrap_250kb = (1..2500).map do |i|
        "문단 #{i}: 터미널에서 자동 줄바꿈된 긴 한글과 English 텍스트가 붙여넣기 될 때 원래 문장으로 복원하는 테스트입니다."
      end.join("\n")

      # 5,000 Picker items with preview callback
      picker_5000 = (1..5000).map do |i|
        TLRuby::TUI::Picker::Item.new(
          value: "sess-#{i}",
          title: "session-#{i}-branch-#{i % 40}",
          description: "lib/tlruby/sub_#{i % 80}/file_#{i}.rb — optimize rendering",
          marks: [i.even? ? "main" : "stage4"]
        )
      end
      preview_cb = ->(item) { ["Title: #{item.title}", "Desc: #{item.description}", "Tokens: 18.2k ($0.03)"] }

      # 2,000-line Editor buffer
      editor_2000 = (1..2000).map { |i| "line #{i}: def render_row_#{i}(width) = width - #{i % 10}" }.join("\n")

      # 100-item Todo list for TodoPanel rendering
      todo_list = TLRuby::Todo::List.new
      100.times { |i| todo_list.add("Task #{i}: verify rendering frame budget under load") }

      # StatusLine fixture
      status_line = TLRuby::TUI::StatusLine.new(cwd: Dir.pwd, model: "claude-sonnet-4-5", thinking: "high")
      motion = TLRuby::TUI::Motion.new({ "COLORTERM" => "truecolor" })

      runner.suite("rendering") do |s|
        s.bench("diff_view_numbered_5000_lines", iterations: 15, warmup: 2, quick_iterations: 3) do
          TLRuby::TUI::DiffView.numbered(diff_5000)
        end

        s.bench("diff_view_unified_10k_lines", iterations: 25, warmup: 3, quick_iterations: 5) do
          TLRuby::TUI::DiffView.unified(unified_10k)
        end

        s.bench("diff_view_wide_word_marks_200p", iterations: 20, warmup: 3, quick_iterations: 4) do
          TLRuby::TUI::DiffView.numbered(wide_diff)
        end

        s.bench("markdown_2000_lines_mixed", iterations: 25, warmup: 3, quick_iterations: 5) do
          md = TLRuby::TUI::Markdown.new
          md_2000.each { |line| md.line(line) }
        end

        s.bench("cells_wrap_500_cjk_lines_80c", iterations: 20, warmup: 3, quick_iterations: 4) do
          cjk_wrap_lines.each { |runs| TLRuby::TUI::Cells.wrap(runs, 80) }
        end

        s.bench("cells_layout_2000_mixed_rows", iterations: 15, warmup: 2, quick_iterations: 3) do
          layout_lines.each { |line| TLRuby::TUI::Cells.layout(line, 80) }
        end

        s.bench("scrollback_append_5k_lines", iterations: 10, warmup: 2, quick_iterations: 3) do
          sb = TLRuby::TUI::Scrollback.new(sb_layout)
          sb.append(sb_seed_lines)
        end

        s.bench("scrollback_viewport_page_scroll", iterations: 40, warmup: 5, quick_iterations: 8) do
          sb_5000.page_up
          sb_5000.page_up
          sb_5000.page_down
          sb_5000.page_down
        end

        s.bench("scrollback_search_5k_lines", iterations: 20, warmup: 3, quick_iterations: 4) do
          search = TLRuby::TUI::Search.new(sb_5000, "NEEDLE_TARGET", width: 120)
          nil until search.step
          search.count
        end

        s.bench("unwrap_paste_250kb_korean", iterations: 15, warmup: 2, quick_iterations: 3) do
          TLRuby::TUI::Unwrap.join(unwrap_250kb)
        end

        s.bench("picker_5000_items_with_preview", iterations: 20, warmup: 3, quick_iterations: 4) do
          picker = TLRuby::TUI::Picker.new(picker_5000, heading: "Resume", preview: preview_cb)
          picker.resize(120, 35)
          picker.type("file_42")
          picker.rows
          picker.perform("tui.select.down")
          picker.rows
        end

        s.bench("editor_2000l_scroll_window", iterations: 20, warmup: 3, quick_iterations: 4) do
          ed = TLRuby::TUI::Editor.new(editor_2000)
          ed.resize(120, 40)
          ed.type("x")
          ed.perform("tui.editor.cursorWordLeft")
          ed.window(35)
        end

        s.bench("held_input_1000_badge_cycles", iterations: 60, warmup: 5) do
          held = TLRuby::TUI::HeldInput.new
          200.times do |i|
            held.enqueue("\e[32mfollow-up #{i}\e[0m")
            held.badge
          end
          50.times { held.steer_latest }
          150.times { held.dequeue }
        end

        s.bench("todo_panel_100_items_frame", iterations: 80, warmup: 10) do
          rows = TLRuby::TUI::TodoPanel.rows(todo_list, width: 100, room: 12)
          TLRuby::TUI::TodoPanel.lines(rows, stone: false)
        end

        s.bench("status_line_1000_frames", iterations: 30, warmup: 5) do
          1000.times { status_line.line(120) }
        end

        s.bench("logo_banner_60_frames", iterations: 15, warmup: 2, quick_iterations: 3) do
          60.times do |f|
            TLRuby::TUI::Logo.rows(
              width: 120, height: 30, motion: motion, version: TLRuby::VERSION,
              model: "claude-sonnet-4-5", folder: "~/PiRuby", at: f * 0.016
            )
          end
        end
      end
    end
  end
end
