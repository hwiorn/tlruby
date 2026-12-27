# frozen_string_literal: true

require "tlruby/tui/diff_view"
require "tlruby/tui/markdown"
require "tlruby/tui/transcript"
require "tlruby/tui/picker"
require "tlruby/tui/editor"
require "tlruby/tui/held_input"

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

      runner.suite("rendering") do |s|
        s.bench("diff_view_numbered_5000_lines", iterations: 15, warmup: 2, quick_iterations: 3) do
          TLRuby::TUI::DiffView.numbered(diff_5000)
        end

        s.bench("markdown_2000_lines_mixed", iterations: 25, warmup: 3, quick_iterations: 5) do
          md = TLRuby::TUI::Markdown.new
          md_2000.each { |line| md.line(line) }
        end

        s.bench("cells_wrap_500_cjk_lines_80c", iterations: 20, warmup: 3, quick_iterations: 4) do
          cjk_wrap_lines.each { |runs| TLRuby::TUI::Cells.wrap(runs, 80) }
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
      end
    end
  end
end
