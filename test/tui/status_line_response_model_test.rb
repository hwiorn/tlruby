# frozen_string_literal: true

require "minitest/autorun"
require "tlruby"
require "tlruby/plugin"
require "tlruby/registrations"
require "tlruby/tui/status_line"

class StatusLineResponseModelTest < Minitest::Test
  def test_shows_actual_response_model_when_proxy_routes_to_another_model
    status = TLRuby::TUI::StatusLine.new(cwd: "/tmp/proj", model: "claude-opus-5-5", thinking: "high")
    assert_equal "claude-opus-5-5 · high", status.shown[:model]

    status.response_model = "gpt-6.1-sol"
    assert_equal "claude-opus-5-5 → gpt-6.1-sol · high", status.shown[:model]
    assert_equal "claude-opus-5-5", status.named
  end

  def test_hides_arrow_when_response_model_matches_or_is_cleared
    status = TLRuby::TUI::StatusLine.new(cwd: "/tmp/proj", model: "gpt-6.1-sol", thinking: "off")
    status.response_model = "gpt-6.1-sol"
    assert_equal "gpt-6.1-sol · off", status.shown[:model]

    status.response_model = "gpt-6.2-sol"
    assert_equal "gpt-6.1-sol → gpt-6.2-sol · off", status.shown[:model]

    status.show(model: "claude-sonnet-4", thinking: "low")
    assert_equal "claude-sonnet-4 · low", status.shown[:model]

    status.response_model = "gpt-6.1-sol"
    status.reset
    assert_equal "claude-sonnet-4 · low", status.shown[:model]
  end

  def test_a_label_stands_for_the_model_whatever_answers
    status = TLRuby::TUI::StatusLine.new(cwd: "/tmp/proj", model: "claude-opus-5-5", thinking: "high")
    status.label = "frontier"
    assert_equal "frontier · high", status.shown[:model]
    assert_equal "claude-opus-5-5", status.named, "plugins are still told the model that is asked for"

    status.response_model = "gpt-6.1-sol"
    status.show(model: "claude-sonnet-4", thinking: "low")
    status.reset
    assert_equal "frontier · low", status.shown[:model]

    status.label = nil
    assert_equal "claude-sonnet-4 · low", status.shown[:model]
  end

  def test_a_plugin_sets_the_label_and_its_end_takes_it_away
    registry = TLRuby::Registry.new(->(*) {})
    first = TLRuby::Plugin::Context.new({}, registry, {}, owner: "first")
    second = TLRuby::Plugin::Context.new({}, registry, {}, owner: "second")
    first.screen.label_model("frontier")
    second.screen.label_model("gpt-6.2-sol")
    assert_equal "gpt-6.2-sol", registry.model_label
    first.dispose
    assert_equal "gpt-6.2-sol", registry.model_label, "the end of another plugin changes nothing"
    second.dispose
    assert_nil registry.model_label
  end
end
