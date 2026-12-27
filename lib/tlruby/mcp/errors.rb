# frozen_string_literal: true

module TLRuby
  module MCP
    # A configuration or protocol error. Unlike an IOError, do not retry it.
    class Failure < StandardError; end

    # A separate disposition: the server needs the user's authorization.
    class LoginRequired < StandardError; end
  end
end
