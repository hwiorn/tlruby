# frozen_string_literal: true

module TLRuby
  module MCP
    Status = Data.define(:name, :source, :state, :tools, :error, :http)
  end
end
