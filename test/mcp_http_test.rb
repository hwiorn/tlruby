# frozen_string_literal: true

require "test_helper"
require "support/mcp_http"
require "tlruby/mcp/errors"

class McpHTTPTest < Minitest::Test
  def test_login_required_is_distinct_from_permanent_and_transient_failures
    problem = TLRuby::MCP::LoginRequired.new("Log in.")
    assert_kind_of StandardError, problem
    refute_kind_of TLRuby::MCP::Failure, problem
    refute_kind_of IOError, problem
  end
end
