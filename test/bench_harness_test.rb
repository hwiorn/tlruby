# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require_relative "test_helper"
require_relative "../bench/harness"

class BenchHarnessTest < Minitest::Test
  def test_percentiles_and_runner_measure
    assert_in_delta 5.0, TLRubyBench::Metrics.percentile([1, 3, 5, 7, 9], 50), 0.001
    assert_in_delta 8.2, TLRubyBench::Metrics.percentile([1, 3, 5, 7, 9], 90), 0.001

    runner = TLRubyBench::Runner.new
    runner.suite("sample") do |s|
      s.bench("noop", iterations: 10, warmup: 2) { 1 + 1 }
    end

    assert_equal ["sample/noop"], runner.list
    results = runner.run
    assert_equal 1, results.size
    res = results.first
    assert_equal "sample", res.suite
    assert_equal "noop", res.name
    assert_equal 10, res.iterations
    assert_operator res.ops_per_sec, :>, 0
    assert_operator res.p99_ms, :>=, res.p50_ms
  end

  def test_compare_and_format_table
    runner = TLRubyBench::Runner.new
    runner.suite("sample") { |s| s.bench("work", iterations: 5, warmup: 1) { "a" * 100 } }
    results = runner.run
    baseline = {
      "results" => [{ "suite" => "sample", "name" => "work", "p50_ms" => 1.0, "allocs_per_op" => 10.0 }]
    }
    cmp = TLRubyBench::Runner.compare(results, baseline)
    assert_equal 1, cmp.size
    assert_equal "sample/work", cmp.first["benchmark"]

    table = TLRubyBench::Runner.format_table(results, comparisons: cmp)
    assert_includes table, "sample/work"
    assert_includes table, "Baseline Comparison"
  end

  def test_bin_bench_list_exposes_all_suites
    root = File.expand_path("..", __dir__)
    out, err, status = Open3.capture3(
      { "BUNDLE_GEMFILE" => File.join(root, "Gemfile") },
      RbConfig.ruby, File.join(root, "bin/bench"), "--list"
    )
    assert status.success?, "bin/bench --list failed: #{err}"
    lines = out.lines.map(&:strip).reject(&:empty?)
    assert_operator lines.size, :>=, 80
    %w[startup/ tui/ llm/ compaction/ session/ tools/ mods/ large_data/ large_session/ rendering/ edge_cases/ scale_stress/].each do |prefix|
      assert lines.any? { |l| l.start_with?(prefix) }, "missing suite #{prefix}"
    end
  end
end
