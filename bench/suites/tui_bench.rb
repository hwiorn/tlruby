# frozen_string_literal: true

require "tlruby/tui/diff_view"
require "tlruby/tui/markdown"
require "tlruby/tui/transcript"
require "tlruby/tui/picker"
require "tlruby/tui/editor"

module TLRubyBench
  module Suites
    def self.register_tui(runner)
      small_diff = (1..20).map do |i|
        "- #{i}   old_value_#{i} = compute_alpha(item_#{i}, limit: 100)\n" \
        "+ #{i}   new_value_#{i} = compute_beta(item_#{i}, limit: 200)"
      end.join("\n")

      large_diff = (1..500).map do |i|
        if (i % 5).zero?
          "- #{i}   def process_record_#{i}(payload, retries: 3)\n" \
          "+ #{i}   def process_record_#{i}(payload, retries: 5, timeout: 30)"
        else
          "  #{i}   result = handle_step_#{i}(payload)"
        end
      end.join("\n")

      md_lines = (1..400).map do |i|
        case i % 8
        when 0 then "## Section #{i}: **Performance** & `TLRuby::TUI`"
        when 1 then "- Bullet item #{i} with *emphasis*, `inline_code_#{i}`, and 한글 텍스트 혼합"
        when 2 then "```ruby"
        when 3 then "  def bench_#{i}(x) = x * 2 + #{i}"
        when 4 then "```"
        when 5 then "> Quote block line #{i} referencing `lib/tlruby/tui/diff_view.rb:#{i}`"
        else "Regular paragraph line #{i} explaining benchmark measurements and caching behavior."
        end
      end

      ascii_text = "The quick brown fox jumps over the lazy dog while streaming tokens at 120fps. " * 20
      cjk_text = "한글과 English 그리고 🚀 이모지가 섞인 터미널 출력 셀 너비 계산 벤치마크입니다. " * 15
      wrap_runs = [[ascii_text, nil], [cjk_text, :bold]]

      picker_items = (1..2000).map do |i|
        TLRuby::TUI::Picker::Item.new(
          value: "sess-#{i}",
          title: "session-#{i}-feature-#{i % 37}",
          description: "lib/tlruby/module_#{i % 50}/handler_#{i}.rb — fix latency & memory",
          marks: i.even? ? ["main"] : ["compose-124"]
        )
      end

      editor_text = (1..300).map { |i| "line #{i}: def compute_metric_#{i}(value) = value * #{i} + offset" }.join("\n")

      runner.suite("tui") do |s|
        s.bench("diff_view_numbered_small_40", iterations: 200, warmup: 20) do
          TLRuby::TUI::DiffView.numbered(small_diff)
        end

        s.bench("diff_view_numbered_large_1000", iterations: 30, warmup: 5) do
          TLRuby::TUI::DiffView.numbered(large_diff)
        end

        s.bench("markdown_400_lines", iterations: 80, warmup: 10) do
          md = TLRuby::TUI::Markdown.new
          md_lines.each { |l| md.line(l) }
        end

        s.bench("cells_of_ascii_1500c", iterations: 500, warmup: 30) do
          TLRuby::TUI::Cells.of(ascii_text)
        end

        s.bench("cells_of_cjk_emoji", iterations: 200, warmup: 20) do
          TLRuby::TUI::Cells.of(cjk_text)
        end

        s.bench("cells_wrap_mixed_80cols", iterations: 100, warmup: 10) do
          TLRuby::TUI::Cells.wrap(wrap_runs, 80)
        end

        s.bench("picker_filter_2000_items", iterations: 40, warmup: 5) do
          picker = TLRuby::TUI::Picker.new(picker_items, heading: "Sessions")
          picker.resize(120, 30)
          picker.type("handler")
          picker.type("_42")
          picker.rows
        end

        s.bench("editor_300l_edit_undo_window", iterations: 60, warmup: 10) do
          ed = TLRuby::TUI::Editor.new(editor_text)
          ed.resize(100, 24)
          ed.type("!")
          ed.perform("tui.editor.cursorWordLeft")
          ed.perform("tui.editor.undo")
          ed.window(20)
        end
      end
    end
  end
end
