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

  def test_executable_dispatch_does_not_depend_on_public_reflection
    session = Class.new(TLRuby::CLI::Live) do
      private :mcp_question, :answer_mcp
    end
    live = session.allocate
    manager = Consent.new
    live.instance_variable_set(:@choice, Struct.new(:file_plugins).new(nil))
    live.instance_variable_set(:@mcp, manager)
    assert_equal manager.question, live.next_executable_question
    live.answer_executable(false)
    assert_equal false, manager.answer_given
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

  class Changes
    attr_accessor :pending
    attr_reader :checks

    def initialize
      @checks = 0
      @pending = false
    end

    def apply_pending
      @checks += 1
      changed = @pending
      @pending = false
      changed
    end
  end

  def test_only_user_input_applies_new_tools_and_notices_once_after_the_first_request
    manager = Changes.new
    live = TLRuby::CLI::Live.allocate
    notices = []
    changes = []
    live.instance_variable_set(:@mcp, manager)
    live.instance_variable_set(:@choice, Struct.new(:file_plugins).new(nil))
    live.instance_variable_set(:@notice, ->(line) { notices << line })
    live.define_singleton_method(:refresh_prompt) { @stale = true }
    live.define_singleton_method(:change) { changes << true }

    manager.pending = true
    live.apply_prompt
    assert_equal 1, changes.size
    assert_empty notices, "the initial tool catalog has no cache to invalidate"

    manager.pending = true
    live.apply_prompt(user_message: false)
    assert_equal 1, manager.checks, "resuming a reply published the changed catalog"
    assert_empty notices
    live.apply_prompt
    live.apply_prompt
    assert_equal 2, changes.size
    assert_equal 1, notices.grep(/prompt cache/i).size
  end
end
