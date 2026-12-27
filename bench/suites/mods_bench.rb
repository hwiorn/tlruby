# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "tlruby/kernel"
require "tlruby/mods/cache_watch"
require "tlruby/mods/code_shift"
require "tlruby/mods/permissions"
require "tlruby/mods/snapshot"
require "tlruby/mods/auto_poke"
require "tlruby/mods/auto_format"
require "tlruby/mods/diagnostics"
require "tlruby/mods/account_router"
require "tlruby/mods/agent_mesh"

module TLRubyBench
  module Suites
    def self.register_mods(runner)
      # Pre-build workspace with 100 tracked files for CodeShift stat benchmark
      shift_dir = Dir.mktmpdir("tlruby-bench-shift")
      at_exit { FileUtils.rm_rf(shift_dir) }
      shift_mod = TLRuby::Mods::CodeShift.new(cwd: shift_dir)
      100.times do |i|
        path = File.join(shift_dir, "file_#{i}.rb")
        File.write(path, "VALUE_#{i} = #{i}\n")
        shift_mod.record(path)
      end

      rules = (1..18).map { |i| { action: "edit", resource: "app/module_#{i}/**/*.rb", effect: :allow } } + [
        { action: "edit", resource: ".env*", effect: :deny },
        { action: "read", resource: "**/*", effect: :allow }
      ]
      perm_mod = TLRuby::Mods::Permissions.new(enabled: true, rules: rules)

      accounts = (1..8).map do |i|
        TLRuby::Mods::AccountRouter::Account.new(
          label: "acct-#{i}", provider: i.even? ? "anthropic" : "openrouter",
          env_key: "BENCH_KEY_#{i}", budget_usd: 25.0
        )
      end
      acct_env = (1..8).to_h { |i| ["BENCH_KEY_#{i}", "sk-bench-#{i}"] }
      acct_mod = TLRuby::Mods::AccountRouter.new(accounts: accounts, enabled: true)

      runner.suite("mods") do |s|
        s.bench("kernel_load_unload_all_mods", iterations: 60, warmup: 5) do
          kernel = TLRuby::Kernel.new
          mods = [
            TLRuby::Mods::CacheWatch.new(enabled: true),
            TLRuby::Mods::CodeShift.new(cwd: shift_dir, enabled: true),
            TLRuby::Mods::Permissions.new(rules: rules, enabled: true),
            TLRuby::Mods::AutoPoke.new(enabled: true),
            TLRuby::Mods::AutoFormat.new(enabled: true),
            TLRuby::Mods::Diagnostics.new(enabled: true),
            TLRuby::Mods::AccountRouter.new(accounts: accounts, enabled: true),
            TLRuby::Mods::AgentMesh.new(enabled: true)
          ]
          mods.each { |m| kernel.load(m) }
          mods.reverse_each { |m| kernel.unload(m.name) }
        end

        s.bench("hooks_emit_1000_tool_results", iterations: 30, warmup: 5) do
          kernel = TLRuby::Kernel.new
          kernel.load(TLRuby::Mods::CacheWatch.new(enabled: true))
          kernel.load(TLRuby::Mods::CodeShift.new(cwd: shift_dir, enabled: true))
          payload = { tool_name: "grep", path: "", is_error: false }
          1000.times { kernel.emit("tool_result", payload) }
        end

        s.bench("cache_watch_1000_responses", iterations: 80, warmup: 10) do
          cw = TLRuby::Mods::CacheWatch.new(enabled: true)
          warm = { usage: { cache_read: 8000 }, model: "claude-sonnet-4-5" }
          1000.times { cw.observe_response(warm) }
        end

        s.bench("code_shift_stat_100_files", iterations: 60, warmup: 5) do
          shift_mod.drain_shifts
        end

        s.bench("permissions_eval_1000_calls", iterations: 40, warmup: 5) do
          1000.times do |i|
            perm_mod.evaluate("edit", i.even? ? "app/module_12/handler.rb" : ".env.production")
          end
        end

        s.bench("auto_poke_1000_turns", iterations: 100, warmup: 10) do
          ap = TLRuby::Mods::AutoPoke.new(enabled: true, max_pokes: 1000)
          1000.times { ap.next_poke(stop_reason: "stop", pending_todos: 2) }
        end

        s.bench("account_router_1000_switches", iterations: 40, warmup: 5) do
          1000.times do |i|
            acct_mod.switch("acct-#{(i % 8) + 1}", env: acct_env)
            acct_mod.record_spend(0.001)
            acct_mod.status_badge
          end
        end

        s.bench("agent_mesh_1000_dm_broadcast", iterations: 40, warmup: 5) do
          mesh = TLRuby::Mods::AgentMesh.new(enabled: true, max_mailbox: 2048)
          16.times { |i| mesh.register("w#{i}", workspace: shift_dir) }
          250.times do |i|
            mesh.send_dm(from: "w0", to: "w#{(i % 15) + 1}", body: "step #{i}", workspace: shift_dir)
          end
          50.times { |i| mesh.broadcast(from: "w0", body: "sync #{i}", workspace: shift_dir) }
          16.times { |i| mesh.drain("w#{i}") }
        end
      end
    end
  end
end
