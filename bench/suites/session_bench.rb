# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "tlruby/session/store"

module TLRubyBench
  module Suites
    def self.register_session(runner)
      bench_dir = Dir.mktmpdir("tlruby-bench-session")
      at_exit { FileUtils.rm_rf(bench_dir) }

      seed_store = TLRuby::Session::Store.create(bench_dir, cwd: bench_dir, warnings: [])
      150.times do |i|
        seed_store.append(
          { "type" => "message", "message" => { "role" => "user", "content" => "Prompt #{i}: inspect file_#{i}.rb", "timestamp" => 1_700_000_000_000 + i } },
          { "type" => "message", "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "Result #{i}: ok" * 6 }], "timestamp" => 1_700_000_000_100 + i } }
        )
      end
      seed_path = seed_store.path
      seed_store.close

      runner.suite("session") do |s|
        s.bench("store_append_100_entries_mem", iterations: 40, warmup: 5) do
          st = TLRuby::Session::Store.memory(cwd: bench_dir)
          50.times do |i|
            st.append(
              { "type" => "message", "message" => { "role" => "user", "content" => "hello #{i}", "timestamp" => i } },
              { "type" => "message", "message" => { "role" => "assistant", "content" => [{ "type" => "text", "text" => "world #{i}" }], "timestamp" => i + 1 } }
            )
          end
        end

        s.bench("store_cold_open_300_entries", iterations: 40, warmup: 5) do
          st = TLRuby::Session::Store.open(seed_path, cwd: bench_dir, warnings: [])
          st.close
        end

        s.bench("store_branch_300_entries", iterations: 300, warmup: 20) do
          seed_store.branch
        end
      end
    end
  end
end
