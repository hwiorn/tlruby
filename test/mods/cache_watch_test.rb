# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/cache_watch"

class CacheWatchModTest < Minitest::Test
  def test_cache_cold_triggers_after_warm_turn
    alerts = []
    kernel = TLRuby::Kernel.new
    mod = TLRuby::Mods::CacheWatch.new(on_cold: ->(msg) { alerts << msg })
    kernel.load(mod)

    assert_same mod, kernel.service("cache_watch")
    # Cold start (first turn) does not false-alarm
    kernel.emit("after_provider_response", { usage: { cache_read: 0 }, model: "claude-sonnet-4-5" })
    assert_empty alerts
    assert_equal 0, mod.cold_count

    # Warm turn establishes baseline
    kernel.emit("after_provider_response", { usage: { cache_read: 5000 }, model: "claude-sonnet-4-5" })
    assert_empty alerts

    # Drop to 0 triggers alert
    kernel.emit("after_provider_response", { usage: { cache_read: 0 }, model: "claude-sonnet-4-5" })
    assert_equal 1, alerts.size
    assert_includes alerts.first, "5000 -> 0"
    assert_equal 1, mod.cold_count
  end

  def test_reports_prefix_guard_reason
    mod = TLRuby::Mods::CacheWatch.new
    mod.observe_response({ usage: { cache_read: 4000 } })
    alert = mod.observe_response({ usage: { cache_read: 800 }, prefix_reason: "tool schema changed" })
    assert_includes alert, "tool schema changed"
    assert_includes alert, "4000 -> 800"
  end

  def test_compaction_resets_cache_baseline
    kernel = TLRuby::Kernel.new
    mod = TLRuby::Mods::CacheWatch.new
    kernel.load(mod)

    kernel.emit("after_provider_response", { usage: { cache_read: 6000 }, model: "claude-sonnet-4-5" })
    kernel.emit("compaction", {})
    kernel.emit("after_provider_response", { usage: { cache_read: 0 }, model: "claude-sonnet-4-5" })
    assert_equal 0, mod.cold_count
  end

  def test_missing_usage_is_noop
    mod = TLRuby::Mods::CacheWatch.new
    assert_nil mod.observe_response({})
    assert_nil mod.observe_response(nil)
    assert_equal 0, mod.cold_count
  end

  def test_opt_out_unloads_cleanly
    kernel = TLRuby::Kernel.new
    disabled = TLRuby::Mods::CacheWatch.new(enabled: false)
    kernel.load(disabled)
    assert_raises(TLRuby::Kernel::PluginError) { kernel.service("cache_watch") }

    active = TLRuby::Mods::CacheWatch.new(enabled: true)
    kernel2 = TLRuby::Kernel.new
    kernel2.load(active)
    kernel2.emit("after_provider_response", { usage: { cache_read: 3000 } })
    kernel2.unload(active.name)
    assert_nil active.last_cache_read
  end
end
