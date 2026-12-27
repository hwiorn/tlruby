# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/cli/live"

class McpLiveTest < Minitest::Test
  class Consent
    attr_reader :answer_given

    def question = "Allow the project server?"
    def answer(yes) = @answer_given = yes
  end

  def test_project_consent_reaches_only_the_sessions_manager
    live = TLRuby::CLI::Live.allocate
    assert_nil live.mcp_question
    live.answer_mcp(false)
    manager = Consent.new
    live.instance_variable_set(:@mcp, manager)
    assert_equal "Allow the project server?", live.mcp_question
    live.answer_mcp(false)
    assert_equal false, manager.answer_given
    live.answer_mcp(true)
    assert_equal true, manager.answer_given
  end
end
