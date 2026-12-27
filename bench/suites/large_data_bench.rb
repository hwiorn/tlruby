# frozen_string_literal: true

require "tlruby/tools/truncate"
require "tlruby/tools/edit_diff"
require "tlruby/llm/sse"
require "tlruby/compaction/tokens"

module TLRubyBench
  module Suites
    def self.register_large_data(runner)
      # 2 MB / 50,000-line tool output
      huge_output = (1..50_000).map { |i| "line #{i}: [INFO] worker=#{i % 32} processed_bytes=4096 status=ok" }.join("\n")

      # 10,000 SSE events (~1.2 MB) split into 113-byte fragmented chunks
      sse_big = (1..10_000).map do |i|
        "event: content_block_delta\ndata: {\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"chunk_#{i} 한글\"}}\n\n"
      end.join
      sse_big_chunks = sse_big.b.scan(/.{1,113}/m)

      # 10,000-line Ruby file for EditDiff apply + describe
      huge_ruby = (1..3334).map { |i| "def compute_item_#{i}(value)\n  value * #{i} + 1\nend\n" }.join("\n")
      huge_edits = [
        {
          "oldText" => "def compute_item_1667(value)\n  value * 1667 + 1\nend",
          "newText" => "def compute_item_1667(value)\n  value * 1667 + 42\nend"
        }
      ]

      # 500 KB mixed ASCII + Korean text
      mixed_500kb = ("def process_batch(rows); rows.map(&:strip); end # 대용량 데이터 토큰 추정 벤치마크 테스트 문장입니다.\n") * 4500

      runner.suite("large_data") do |s|
        s.bench("truncate_head_2mb_50k_lines", iterations: 20, warmup: 3, quick_iterations: 4) do
          TLRuby::Tools::Truncate.head(huge_output)
        end

        s.bench("truncate_tail_2mb_50k_lines", iterations: 20, warmup: 3, quick_iterations: 4) do
          TLRuby::Tools::Truncate.tail(huge_output)
        end

        s.bench("sse_decode_10k_events_1mb", iterations: 15, warmup: 2, quick_iterations: 3) do
          dec = TLRuby::LLM::SSEDecoder.new
          total = 0
          sse_big_chunks.each { |c| total += dec.push(c).size }
          total += dec.finish.size
          raise "expected 10000 events, got #{total}" unless total == 10_000
        end

        s.bench("edit_diff_10k_lines_apply", iterations: 20, warmup: 3, quick_iterations: 4) do
          changed, = TLRuby::Tools::EditDiff.apply(huge_ruby, huge_edits, "huge.rb")
          TLRuby::Tools::EditDiff.describe("huge.rb", huge_ruby, changed)
        end

        s.bench("tokens_of_text_500kb_mixed", iterations: 25, warmup: 3, quick_iterations: 5) do
          TLRuby::Compaction::Tokens.of_text(mixed_500kb)
        end
      end
    end
  end
end
