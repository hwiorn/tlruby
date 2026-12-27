# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/agent/children"
require "tlruby/usage"
require "tlruby/tui/child_ruby"

class ChildUsageE2ETest < Minitest::Test
  def test_child_call_status_and_list_show_the_effective_model_before_the_first_reply
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir,
                                             allowed_models: %w[anthropic/claude-sonnet-4-5 openai/gpt-4.1],
                                             default_model: "anthropic/claude-sonnet-4-5")
      gate = Thread::Queue.new
      entered = Thread::Queue.new

      t = children.submit(
        assignment: "check model visibility",
        parent_session_id: "sess-u1",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        requested_model: "openai/gpt-4.1",
        requested_thinking: "high",
        runner: lambda do |_t|
          entered << true
          gate.pop
          TLRuby::Agent::Children::Outcome.new(state: :completed, text: "ok")
        end
      )
      entered.pop
      assert_equal "openai/gpt-4.1", t.effective_model
      assert_equal "high", t.effective_thinking
      assert_equal "requested", t.model_reason
      assert_includes children.rows.first.summary_line, "openai/gpt-4.1"
      gate << :go
      children.await(t)
    end
  end

  def test_usage_groups_children_by_provider_and_model_without_double_charging
    entries = [
      {
        "type" => "custom",
        "customType" => TLRuby::Usage::CHILD_KIND,
        "data" => {
          "childSessionId" => "child-1", "entryId" => "e1",
          "provider" => "anthropic", "model" => "claude-sonnet-4-5",
          "usage" => { "input" => 100, "output" => 50, "cacheRead" => 0, "cacheWrite" => 0,
                       "cost" => { "total" => 0.01 } }
        }
      },
      {
        "type" => "custom",
        "customType" => TLRuby::Usage::CHILD_KIND,
        "data" => {
          "childSessionId" => "child-1", "entryId" => "e1",
          "provider" => "anthropic", "model" => "claude-sonnet-4-5",
          "usage" => { "input" => 100, "output" => 50, "cacheRead" => 0, "cacheWrite" => 0,
                       "cost" => { "total" => 0.01 } }
        }
      },
      {
        "type" => "custom",
        "customType" => TLRuby::Usage::CHILD_KIND,
        "data" => {
          "childSessionId" => "child-2", "entryId" => "e1",
          "provider" => "local", "model" => "unknown-price-model",
          "usage" => { "input" => 200, "output" => 80, "cacheRead" => 0, "cacheWrite" => 0 }
        }
      }
    ]
    grouped = TLRuby::Usage.by_model(entries) { |_p, _m, _u| false }
    assert_equal 150, grouped.fetch("anthropic/claude-sonnet-4-5").total
    assert_in_delta 0.01, grouped.fetch("anthropic/claude-sonnet-4-5").cost, 1e-6
    assert_equal 280, grouped.fetch("local/unknown-price-model").total
    assert grouped.fetch("local/unknown-price-model").unpriced?
    assert_equal 430, grouped.fetch(nil).total
  end

  def test_child_model_change_keeps_the_reason_and_prior_charges
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir,
                                             allowed_models: %w[anthropic/claude-sonnet-4-5],
                                             default_model: "anthropic/claude-sonnet-4-5")
      t = children.submit(
        assignment: "fallback test",
        parent_session_id: "sess-u3",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        requested_model: "openai/disallowed",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :completed, text: "ok", tokens: 90) }
      )
      children.await(t)
      assert_equal "anthropic/claude-sonnet-4-5", t.effective_model
      assert_includes t.model_reason, "fallback"
      assert_equal 90, budget.spent_tokens
    end
  end

  def test_unavailable_child_model_is_visible_and_not_billed_as_a_reply
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)
      t = children.submit(
        assignment: "bad\e[31mmodel",
        parent_session_id: "sess-u4",
        generation: 1,
        turn: 1,
        call_ordinal: 0,
        caller_id: "c0",
        runner: ->(_t) { TLRuby::Agent::Children::Outcome.new(state: :failed, text: "", reason: "model\e]0;x\x07 unavailable", tokens: 0) }
      )
      out = children.await(t)
      refute out.success?
      assert_equal 0, budget.spent_tokens
      line = children.rows.first.summary_line
      refute_includes line, "\e"
      refute_includes line, "\x07"
      assert_includes line, "unavailable"
    end
  end
def test_of_entries_counts_distinct_entry_ids_for_the_same_child_session_and_deduplicates_duplicates
  entries = [
    {
      "type" => "custom",
      "customType" => TLRuby::Usage::CHILD_KIND,
      "data" => {
        "childSessionId" => "child-same",
        "entryId" => "e1",
        "provider" => "anthropic",
        "model" => "claude-sonnet-4-6",
        "usage" => { "input" => 100, "output" => 50, "cacheRead" => 0, "cacheWrite" => 0, "cost" => { "total" => 0.01 } }
      }
    },
    {
      "type" => "custom",
      "customType" => TLRuby::Usage::CHILD_KIND,
      "data" => {
        "childSessionId" => "child-same",
        "entryId" => "e1",
        "provider" => "anthropic",
        "model" => "claude-sonnet-4-6",
        "usage" => { "input" => 100, "output" => 50, "cacheRead" => 0, "cacheWrite" => 0, "cost" => { "total" => 0.01 } }
      }
    },
    {
      "type" => "custom",
      "customType" => TLRuby::Usage::CHILD_KIND,
      "data" => {
        "childSessionId" => "child-same",
        "entryId" => "e2",
        "provider" => "anthropic",
        "model" => "claude-sonnet-4-6",
        "usage" => { "input" => 200, "output" => 80, "cacheRead" => 0, "cacheWrite" => 0, "cost" => { "total" => 0.02 } }
      }
    }
  ]
  tally = TLRuby::Usage.of_entries(entries)
  assert_equal 300, tally.input
  assert_equal 130, tally.output
  assert_in_delta 0.03, tally.cost, 1e-6
end

end
