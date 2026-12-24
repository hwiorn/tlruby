# frozen_string_literal: true

# Preloaded into a real tlruby process that has no base URL configured:
# connections meant for a provider's own address go to the local fake server on
# FAKE_PORT, and any other address that is not local is refused, so that no test
# can reach a provider.

require "net/http"

module OfficialAddress
  HOSTS = ["api.anthropic.com", "api.openai.com"].freeze

  def initialize(address, port = nil, *rest)
    if HOSTS.include?(address)
      @official = true
      super("127.0.0.1", Integer(ENV.fetch("FAKE_PORT")), *rest)
    elsif address == "127.0.0.1"
      super
    else
      raise "a test tried to reach #{address}"
    end
  end

  def use_ssl=(value)
    super(@official ? false : value)
  end
end

Net::HTTP.prepend(OfficialAddress)
