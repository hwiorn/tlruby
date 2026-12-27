# frozen_string_literal: true

require "tlruby/tui/transcript"
require "tlruby/tui/diff_view"
require "tlruby/tui/markdown"
require "tlruby/tui/picker"
require "tlruby/tui/unwrap"
require "tlruby/llm/sse"
require "tlruby/tools/edit_diff"

module TLRubyBench
  module Suites
    def self.register_edge_cases(runner)
      # 1. ZWJ emoji, flags, skin-tone modifiers, NFD combining marks, zero-width spaces
      zwj_lines = (1..200).map do |i|
        [["[#{i}] 👨‍👩‍👧‍👦 👩🏽‍💻 🇰🇷 cafe\u0301 \u200B한글\u200B조합 e\u0301\u0327 혼합 렌더링 테스트! " * 2, :text]]
      end

      # 2. Single giant 5,000-char token with zero spaces (minified JS / base64)
      giant_token = [["A" * 5000, :text]]

      # 3. Ultra-narrow 10-column terminal wrap with CJK + emoji + ASCII
      narrow_lines = (1..200).map do |i|
        [["#{i}:한글🚀width_test_긴단어_wrap", :text]]
      end

      # 4. 100 KB hostile ANSI CSI/OSC + C0 controls + invalid UTF-8 bytes
      hostile_piece = "\e[38;5;196mRED\e[0m\e]11;rgb:ffff/0000/0000\a\x00\x07\x1b[2Jnormal_text_한글\xFF\xFE\tcol\n".b
      hostile_100kb = (hostile_piece * 1800).force_encoding(Encoding::UTF_8)

      # 5. Deeply nested / unclosed markdown fences & pathological inline markers
      weird_md = (1..1000).map do |i|
        case i % 5
        when 0 then "````ruby"
        when 1 then "****bold*** `unclosed ``inline`` **star* _under_"
        when 2 then "> > > nested quote #{i} `a` `b` `c` `d` `e`"
        when 3 then "```"
        else "plain_#{i}_" + ("*_`" * 15)
        end
      end

      # 6. Adversarial 2,000-char wide diff pairs (exercises WORK_UP_TO guard)
      wide_prefix = "token_" * 300
      adversarial_diff = (1..50).map do |i|
        "- #{i}   #{wide_prefix}old_#{i}_tail\n+ #{i}   #{wide_prefix}new_#{i}_tail"
      end.join("\n")

      # 7. 1-to-3-byte fragmented SSE with CRLF/CR/LF mixed and split multi-byte Korean
      sse_edge_raw = (1..500).map do |i|
        ending = case i % 3
                 when 0 then "\r\n"
                 when 1 then "\r"
                 else "\n"
                 end
        ": comment #{i}#{ending}event: delta#{ending}data: 한글_#{i}_🚀#{ending}#{ending}"
      end.join
      sse_tiny_chunks = sse_edge_raw.b.scan(/.{1,3}/m)

      # 8. EditDiff with UTF-8 BOM + CRLF + trailing spaces + curly quotes + Unicode dashes
      bom_crlf_doc = "\uFEFF" + (1..1000).map do |i|
        "def fn_#{i}   \r\n  msg = \u201Chello\u2014world #{i}\u201D  \r\nend\r\n"
      end.join
      bom_lf_doc = TLRuby::Tools::EditDiff.normalize_to_lf(bom_crlf_doc.delete_prefix("\uFEFF"))
      fuzzy_edits = [
        {
          "oldText" => "def fn_500\n  msg = \"hello-world 500\"\nend",
          "newText" => "def fn_500\n  msg = \"updated-world 500\"\nend"
        }
      ]

      # 9. Unicode/CJK Picker with zero-match query & blank reset
      unicode_items = (1..2000).map do |i|
        TLRuby::TUI::Picker::Item.new(
          value: "u-#{i}",
          title: "세션-#{i}-한글🚀-#{i % 29}",
          description: "경로/모듈_#{i % 50}/핸들러_#{i}.rb — 엣지케이스",
          marks: ["태그#{i % 5}"]
        )
      end

      # 10. 100 KB mixed JSON + indented code block for Unwrap.join preservation
      json_code_100kb = (1..400).map do |i|
        "{\n  \"id\": #{i},\n  \"name\": \"item_#{i}\",\n  \"items\": [1, 2, 3, 4, 5],\n  \"note\": \"preserve indentation\"\n}"
      end.join("\n")

      runner.suite("edge_cases") do |s|
        s.bench("cells_wrap_zwj_emoji_combining", iterations: 20, warmup: 3, quick_iterations: 4) do
          zwj_lines.each { |runs| TLRuby::TUI::Cells.wrap(runs, 80) }
        end

        s.bench("cells_wrap_5000c_no_space_token", iterations: 40, warmup: 5, quick_iterations: 8) do
          TLRuby::TUI::Cells.wrap(giant_token, 80)
        end

        s.bench("cells_wrap_narrow_10cols_cjk", iterations: 20, warmup: 3, quick_iterations: 4) do
          narrow_lines.each { |runs| TLRuby::TUI::Cells.wrap(runs, 10) }
        end

        s.bench("ansi_control_scrub_100kb_hostile", iterations: 30, warmup: 5, quick_iterations: 6) do
          TLRuby::TUI.clean(hostile_100kb)
          TLRuby::TUI::DiffView.clean(hostile_100kb)
        end

        s.bench("markdown_1000l_pathological", iterations: 30, warmup: 5, quick_iterations: 6) do
          md = TLRuby::TUI::Markdown.new
          weird_md.each { |l| md.line(l) }
        end

        s.bench("diff_view_50p_2000c_wide_lines", iterations: 20, warmup: 3, quick_iterations: 4) do
          TLRuby::TUI::DiffView.numbered(adversarial_diff)
        end

        s.bench("sse_decode_500_3byte_crlf_utf8", iterations: 15, warmup: 2, quick_iterations: 3) do
          dec = TLRuby::LLM::SSEDecoder.new
          count = 0
          sse_tiny_chunks.each { |c| count += dec.push(c).size }
          count += dec.finish.size
          raise "expected 500 sse edge events, got #{count}" unless count == 500
        end

        s.bench("edit_diff_bom_crlf_fuzzy_3000l", iterations: 20, warmup: 3, quick_iterations: 4) do
          changed, replacements = TLRuby::Tools::EditDiff.apply(bom_lf_doc, fuzzy_edits, "bom.rb")
          TLRuby::Tools::EditDiff.apply_to_original(bom_crlf_doc.delete_prefix("\uFEFF"), replacements)
          changed
        end

        s.bench("picker_2000_cjk_nomatch_reset", iterations: 20, warmup: 3, quick_iterations: 4) do
          picker = TLRuby::TUI::Picker.new(unicode_items, heading: "CJK")
          picker.resize(100, 25)
          picker.type("zzzz_no_match_9999")
          picker.rows
          18.times { picker.perform("tui.editor.deleteCharBackward") }
          picker.rows
        end

        s.bench("unwrap_paste_100kb_json_code", iterations: 20, warmup: 3, quick_iterations: 4) do
          TLRuby::TUI::Unwrap.join(json_code_100kb)
        end
      end
    end
  end
end
