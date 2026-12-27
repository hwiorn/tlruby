# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "tlruby/agent/cancel"
require "tlruby/tools/truncate"
require "tlruby/tools/edit"
require "tlruby/tools/find"
require "tlruby/tools/grep"

module TLRubyBench
  module Suites
    def self.register_tools(runner)
      root = File.expand_path("../..", __dir__)
      big_output = (1..5000).map do |i|
        "2026-12-27T22:00:00Z [INFO] worker-#{i % 16} processed item=#{i} status=ok duration_ms=1.23"
      end.join("\n")

      edit_dir = Dir.mktmpdir("tlruby-bench-edit")
      at_exit { FileUtils.rm_rf(edit_dir) }
      edit_file = File.join(edit_dir, "sample.rb")
      original_ruby = (1..1500).map { |i| "def method_#{i}(arg)\n  arg + #{i}\nend\n" }.join("\n")
      File.write(edit_file, original_ruby)
      edit_tool = TLRuby::Tools::Edit.new(cwd: edit_dir)
      find_tool = TLRuby::Tools::Find.new(cwd: root)
      grep_tool = TLRuby::Tools::Grep.new(cwd: root)
      signal = TLRuby::Agent::Cancel.new

      runner.suite("tools") do |s|
        s.bench("truncate_head_5000_lines", iterations: 100, warmup: 10) do
          TLRuby::Tools::Truncate.head(big_output)
        end

        s.bench("truncate_tail_5000_lines", iterations: 100, warmup: 10) do
          TLRuby::Tools::Truncate.tail(big_output)
        end

        s.bench("edit_exact_replace_4500l", iterations: 40, warmup: 5) do
          File.write(edit_file, original_ruby)
          edit_tool.execute(
            {
              "path" => "sample.rb",
              "edits" => [
                {
                  "oldText" => "def method_750(arg)\n  arg + 750\nend",
                  "newText" => "def method_750(arg)\n  arg * 750\nend"
                }
              ]
            },
            signal: signal
          )
        end

        s.bench("find_repo_rb_files", iterations: 30, warmup: 5) do
          find_tool.execute({ "pattern" => "*.rb", "path" => "lib" }, signal: signal)
        end

        s.bench("grep_repo_literal", iterations: 30, warmup: 5) do
          grep_tool.execute({ "pattern" => "PrefixGuard", "path" => "lib", "literal" => true }, signal: signal)
        end

        s.bench("grep_repo_regex", iterations: 30, warmup: 5) do
          grep_tool.execute({ "pattern" => "def self\\.[a-z_]+", "path" => "lib" }, signal: signal)
        end
      end
    end

    def self.register_all(runner)
      register_startup(runner)
      register_tui(runner)
      register_llm(runner)
      register_compaction(runner)
      register_session(runner)
      register_tools(runner)
      register_mods(runner)
      register_large_data(runner)
      register_large_session(runner)
      register_rendering(runner)
      register_edge_cases(runner)
      register_scale_stress(runner)
    end
  end
end
