# frozen_string_literal: true

require "minitest/autorun"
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
end
