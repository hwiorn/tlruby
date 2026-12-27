# frozen_string_literal: true

require "json"
require "rbconfig"

module TLRubyBench
  Result = Data.define(
    :suite, :name, :iterations, :warmup,
    :total_ms, :mean_ms, :p50_ms, :p95_ms, :p99_ms, :min_ms, :max_ms,
    :ops_per_sec, :allocs_per_op, :rss_kb, :pss_kb, :meta
  ) do
    def to_h
      {
        "suite" => suite,
        "name" => name,
        "iterations" => iterations,
        "warmup" => warmup,
        "total_ms" => total_ms.round(3),
        "mean_ms" => mean_ms.round(4),
        "p50_ms" => p50_ms.round(4),
        "p95_ms" => p95_ms.round(4),
        "p99_ms" => p99_ms.round(4),
        "min_ms" => min_ms.round(4),
        "max_ms" => max_ms.round(4),
        "ops_per_sec" => ops_per_sec.round(2),
        "allocs_per_op" => allocs_per_op.round(1),
        "rss_kb" => rss_kb,
        "pss_kb" => pss_kb,
        "meta" => meta
      }.compact
    end
  end

  module Metrics
    module_function

    def percentile(sorted, pct)
      return 0.0 if sorted.empty?
      return sorted.first.to_f if sorted.size == 1

      rank = (pct.to_f / 100.0) * (sorted.size - 1)
      lower = sorted[rank.floor].to_f
      upper = sorted[rank.ceil].to_f
      lower + (upper - lower) * (rank - rank.floor)
    end

    def memory_kb
      rss = nil
      pss = nil
      if File.readable?("/proc/self/smaps_rollup")
        File.foreach("/proc/self/smaps_rollup") do |line|
          if line.start_with?("Rss:")
            rss = line.split[1].to_i
          elsif line.start_with?("Pss:")
            pss = line.split[1].to_i
          end
        end
      elsif File.readable?("/proc/self/status")
        File.foreach("/proc/self/status") do |line|
          rss = line.split[1].to_i if line.start_with?("VmRSS:")
        end
      end
      [rss, pss]
    end
  end

  class Suite
    attr_reader :name, :cases

    def initialize(name)
      @name = name.to_s
      @cases = []
    end

    def bench(name, iterations: 50, warmup: 5, quick_iterations: nil, meta: nil, &block)
      @cases << {
        name: name.to_s,
        iterations: iterations,
        warmup: warmup,
        quick_iterations: quick_iterations || [iterations / 5, 3].max,
        meta: meta,
        block: block
      }
    end
  end

  class Runner
    attr_reader :suites

    def initialize
      @suites = []
    end

    def suite(name)
      s = Suite.new(name)
      yield s
      @suites << s
      s
    end

    def list
      @suites.flat_map do |s|
        s.cases.map { |c| "#{s.name}/#{c[:name]}" }
      end
    end

    def run(selected_suites: nil, filter: nil, quick: false)
      results = []
      @suites.each do |s|
        next if selected_suites && !selected_suites.empty? && !selected_suites.include?(s.name)

        s.cases.each do |c|
          full = "#{s.name}/#{c[:name]}"
          next if filter && !full.include?(filter)

          iters = quick ? c[:quick_iterations] : c[:iterations]
          warm = quick ? [c[:warmup], 2].min : c[:warmup]
          results << measure(s.name, c[:name], iters, warm, c[:meta], &c[:block])
        end
      end
      results
    end

    def measure(suite_name, case_name, iterations, warmup, meta)
      warmup.times { yield }
      GC.start(full_mark: true, immediate_sweep: true)

      samples = Array.new(iterations)
      alloc_before = GC.stat(:total_allocated_objects)
      t_all_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      i = 0
      while i < iterations
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        yield
        samples[i] = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000.0
        i += 1
      end

      total_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t_all_start) * 1000.0
      alloc_after = GC.stat(:total_allocated_objects)
      rss_kb, pss_kb = Metrics.memory_kb

      sorted = samples.sort
      mean_ms = samples.sum / iterations.to_f
      ops_per_sec = total_ms > 0.0 ? (iterations / (total_ms / 1000.0)) : 0.0
      allocs_per_op = (alloc_after - alloc_before) / iterations.to_f

      Result.new(
        suite: suite_name,
        name: case_name,
        iterations: iterations,
        warmup: warmup,
        total_ms: total_ms,
        mean_ms: mean_ms,
        p50_ms: Metrics.percentile(sorted, 50),
        p95_ms: Metrics.percentile(sorted, 95),
        p99_ms: Metrics.percentile(sorted, 99),
        min_ms: sorted.first.to_f,
        max_ms: sorted.last.to_f,
        ops_per_sec: ops_per_sec,
        allocs_per_op: allocs_per_op,
        rss_kb: rss_kb,
        pss_kb: pss_kb,
        meta: meta
      )
    end

    def self.compare(current_results, baseline_payload)
      base_map = {}
      (baseline_payload["results"] || []).each do |row|
        base_map["#{row["suite"]}/#{row["name"]}"] = row
      end

      current_results.filter_map do |res|
        key = "#{res.suite}/#{res.name}"
        base = base_map[key]
        next unless base && base["p50_ms"].to_f > 0.0

        base_p50 = base["p50_ms"].to_f
        delta_pct = ((res.p50_ms - base_p50) / base_p50) * 100.0
        base_alloc = base["allocs_per_op"].to_f
        alloc_pct = base_alloc > 0.0 ? ((res.allocs_per_op - base_alloc) / base_alloc) * 100.0 : 0.0
        {
          "benchmark" => key,
          "baseline_p50_ms" => base_p50.round(4),
          "current_p50_ms" => res.p50_ms.round(4),
          "p50_delta_pct" => delta_pct.round(2),
          "alloc_delta_pct" => alloc_pct.round(2)
        }
      end
    end

    def self.format_table(results, comparisons: nil)
      lines = []
      header = format("%-42s %6s %9s %9s %9s %10s %10s",
                      "Benchmark", "Iters", "p50(ms)", "p95(ms)", "p99(ms)", "ops/s", "allocs/op")
      lines << header
      lines << ("-" * header.length)
      results.each do |r|
        lines << format("%-42s %6d %9.3f %9.3f %9.3f %10.1f %10.0f",
                        "#{r.suite}/#{r.name}"[0, 42],
                        r.iterations, r.p50_ms, r.p95_ms, r.p99_ms, r.ops_per_sec, r.allocs_per_op)
      end

      if comparisons && !comparisons.empty?
        lines << ""
        lines << "Baseline Comparison (p50 latency & allocations):"
        comparisons.each do |c|
          sign = c["p50_delta_pct"] >= 0 ? "+" : ""
          asign = c["alloc_delta_pct"] >= 0 ? "+" : ""
          lines << format("  %-40s p50: %.3f -> %.3f ms (%s%.1f%%)  allocs: %s%.1f%%",
                          c["benchmark"][0, 40],
                          c["baseline_p50_ms"], c["current_p50_ms"],
                          sign, c["p50_delta_pct"], asign, c["alloc_delta_pct"])
        end
      end
      lines.join("\n")
    end
  end
end
