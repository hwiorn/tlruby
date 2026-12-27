# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "tlruby/tools/truncate"
require "tlruby/compaction/tokens"
require "tlruby/llm/sse"
require "tlruby/session/store"
require "tlruby/tui/scrollback"
require "tlruby/tui/search"
require "tlruby/tui/diff_view"
require "tlruby/tui/picker"
require "tlruby/tui/transcript"

module TLRubyBench
  module Suites
    def self.register_scale_stress(runner)
      # 1. 10 MB / 200,000-line output
      output_10mb = (1..200_000).map { |i| "row=#{i} level=INFO latency_ms=1.42 status=200 ok" }.join("\n")

      # 2. 2 MB mixed Korean + ASCII document
      doc_2mb = ("def run_scale_test(items); items.sum; end # 초대용량 한글 영문 혼합 2MB 토큰 추정 스트레스 테스트.\n") * 18_000

      # 3. 50,000 SSE events (~5 MB)
      sse_5mb = (1..50_000).map do |i|
        "event: content_block_delta\ndata: {\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"t_#{i}\"}}\n\n"
      end.join
      sse_5mb_chunks = sse_5mb.b.scan(/.{1,1024}/m)

      # 4. 5,000-entry (~4 MB) JSONL session on disk
      scale_dir = Dir.mktmpdir("tlruby-bench-scale")
      at_exit { FileUtils.rm_rf(scale_dir) }
      seed = TLRuby::Session::Store.create(scale_dir, cwd: scale_dir, warnings: [])
      2500.times do |i|
        seed.append(
          { "type" => "message", "message" => { "role" => "user", "content" => "Scale turn #{i}: inspect module_#{i}.rb", "timestamp" => 1_700_000_000_000 + i * 2 } },
          { "type" => "message", "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "Verified scale turn #{i} with full details. " * 10 }], "timestamp" => 1_700_000_000_001 + i * 2 } }
        )
      end
      seed_path = seed.path
      seed.close

      # 5. 20,000-line Scrollback
      sb_layout = ->(line, width) { TLRuby::TUI::Cells.layout(line, width) }
      sb_20k_lines = (1..20_000).map do |i|
        tag = (i % 500).zero? ? "SCALE_NEEDLE_#{i}" : "output_line_#{i}"
        TLRuby::TUI::Scrollback::Line.new(runs: [["#{i}: #{tag} — long running session transcript entry", :text]])
      end
      sb_20k = TLRuby::TUI::Scrollback.new(sb_layout)
      sb_20k.append(sb_20k_lines)
      sb_20k.resize(120, 40)

      # 6. 20,000-line numbered diff
      diff_20k = (1..10_000).map do |i|
        if (i % 10).zero?
          "- #{i}   old_scale_fn_#{i}(x, limit: 100)\n+ #{i}   new_scale_fn_#{i}(x, limit: 500)"
        else
          "  #{i}   unchanged_context_line_#{i}(x)"
        end
      end.join("\n")

      # 7. 10,000 Picker items
      picker_10k = (1..10_000).map do |i|
        TLRuby::TUI::Picker::Item.new(
          value: "s-#{i}",
          title: "session-#{i}-repo-#{i % 100}",
          description: "src/area_#{i % 100}/service_#{i}.rb — scale stress item",
          marks: [i.even? ? "main" : "release"]
        )
      end
      preview_cb = ->(item) { ["Session: #{item.title}", "Path: #{item.description}"] }

      runner.suite("scale_stress") do |s|
        s.bench("truncate_head_10mb_200k_lines", iterations: 8, warmup: 1, quick_iterations: 3) do
          TLRuby::Tools::Truncate.head(output_10mb)
        end

        s.bench("truncate_tail_10mb_200k_lines", iterations: 8, warmup: 1, quick_iterations: 3) do
          TLRuby::Tools::Truncate.tail(output_10mb)
        end

        s.bench("tokens_of_text_2mb_korean", iterations: 8, warmup: 1, quick_iterations: 3) do
          TLRuby::Compaction::Tokens.of_text(doc_2mb)
        end

        s.bench("sse_decode_50k_events_5mb", iterations: 6, warmup: 1, quick_iterations: 2) do
          dec = TLRuby::LLM::SSEDecoder.new
          total = 0
          sse_5mb_chunks.each { |c| total += dec.push(c).size }
          total += dec.finish.size
          raise "expected 50000 events, got #{total}" unless total == 50_000
        end

        s.bench("store_cold_open_5000_entries", iterations: 8, warmup: 1, quick_iterations: 3) do
          st = TLRuby::Session::Store.open(seed_path, cwd: scale_dir, warnings: [])
          st.close
        end

        s.bench("store_append_3000_entries_mem", iterations: 8, warmup: 1, quick_iterations: 3) do
          st = TLRuby::Session::Store.memory(cwd: scale_dir)
          1500.times do |i|
            st.append(
              { "type" => "message", "message" => { "role" => "user", "content" => "q #{i}", "timestamp" => i } },
              { "type" => "message", "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "a #{i}" * 4 }], "timestamp" => i + 1 } }
            )
          end
        end

        s.bench("scrollback_append_20k_lines", iterations: 6, warmup: 1, quick_iterations: 2) do
          sb = TLRuby::TUI::Scrollback.new(sb_layout)
          sb.append(sb_20k_lines)
        end

        s.bench("scrollback_search_20k_lines", iterations: 10, warmup: 2, quick_iterations: 3) do
          search = TLRuby::TUI::Search.new(sb_20k, "SCALE_NEEDLE", width: 120)
          nil until search.step
          search.count
        end

        s.bench("diff_view_numbered_20k_lines", iterations: 6, warmup: 1, quick_iterations: 2) do
          TLRuby::TUI::DiffView.numbered(diff_20k)
        end

        s.bench("picker_10k_items_incr_type", iterations: 8, warmup: 1, quick_iterations: 3) do
          picker = TLRuby::TUI::Picker.new(picker_10k, heading: "10k Sessions", preview: preview_cb)
          picker.resize(120, 35)
          %w[s e r v 9].each do |ch|
            picker.type(ch)
            picker.rows
          end
        end
      end
    end
  end
end
