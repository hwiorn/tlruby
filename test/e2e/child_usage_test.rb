# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/usage"
require "tlruby/llm/message"

class ChildUsageE2ETest < Minitest::Test
  def test_usage_groups_children_by_provider_and_model_without_double_charging_and_preserves_unknown_prices
    entries = [
      {
        "type" => "custom",
        "customType" => TLRuby::Usage::CHILD_KIND,
        "data" => {
          "childSessionId" => "child-1",
          "entryId" => "e1",
          "provider" => "anthropic",
          "model" => "claude-sonnet-4-5",
          "usage" => { "input" => 100, "output" => 50, "cacheRead" => 0, "cacheWrite" => 0,
                       "cost" => { "total" => 0.01 } }
        }
      },
      # Duplicate delivery of the exact same childSessionId + entryId must NOT be double charged
      {
        "type" => "custom",
        "customType" => TLRuby::Usage::CHILD_KIND,
        "data" => {
          "childSessionId" => "child-1",
          "entryId" => "e1",
          "provider" => "anthropic",
          "model" => "claude-sonnet-4-5",
          "usage" => { "input" => 100, "output" => 50, "cacheRead" => 0, "cacheWrite" => 0,
                       "cost" => { "total" => 0.01 } }
        }
      },
      # Unknown price model must stay unpriced
      {
        "type" => "custom",
        "customType" => TLRuby::Usage::CHILD_KIND,
        "data" => {
          "childSessionId" => "child-2",
          "entryId" => "e1",
          "provider" => "local",
          "model" => "custom-model",
          "usage" => { "input" => 200, "output" => 80, "cacheRead" => 0, "cacheWrite" => 0 }
        }
      }
    ]

    grouped = TLRuby::Usage.by_model(entries) { |_provider, _model, _u| false }
    sonnet = grouped.fetch("anthropic/claude-sonnet-4-5")
    custom = grouped.fetch("local/custom-model")
    total = grouped.fetch(nil)

    assert_equal 150, sonnet.total
    assert_in_delta 0.01, sonnet.cost, 1e-6
    assert_equal 280, custom.total
    assert custom.unpriced?
    assert_equal 430, total.total
    assert total.unpriced?
  end
end
