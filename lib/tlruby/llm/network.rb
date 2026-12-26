# frozen_string_literal: true

module TLRuby
  module LLM
    # Loads what a request needs and the start of the screen does not. Called
    # where a request is made, so that the screen does not wait for them. With
    # the fiber blocking, as Ruby warns about IO::Buffer on the screen for a file
    # read by the reactor.
    def self.load_network
      Fiber.blocking do
        require "net/http"
        require "openssl"
      end
    end
  end
end
