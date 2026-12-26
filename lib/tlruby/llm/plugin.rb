# frozen_string_literal: true

require_relative "anthropic"
require_relative "../on_demand"
require_relative "http"

module TLRuby
  module LLM
    # The client of +provider+ for the protocol +api+. +images+ is false for a
    # model that cannot read them.
    def self.client(provider:, api:, key:, base_url:, http:, images: true)
      address = base_url.to_s
      case api
      when Anthropic::API
        address = Anthropic::DEFAULT_BASE_URL if address.empty?
        Anthropic.new(api_key: key, http: http, base_url: address, provider: provider, images: images)
      when OpenAIResponses::API, OpenAICompletions::API
        address = OpenAIClient::DEFAULT_BASE_URL if address.empty?
        kind = api == OpenAIResponses::API ? OpenAIResponses : OpenAICompletions
        kind.new(api_key: key, http: http, base_url: address, provider: provider, images: images)
      else
        raise "tlruby does not speak the protocol #{api}"
      end
    end

    # Makes clients that share the connections of one HTTP.
    class Clients
      def initialize(http)
        @http = http
      end

      def build(provider:, api:, key:, base_url:, images: true)
        LLM.client(provider: provider, api: api, key: key, base_url: base_url, http: @http, images: images)
      end
    end

    # Loads the client of one provider as the service "llm", and what makes
    # those of others as "llm_clients". It reads what an environment says of the
    # provider: its key, its address and its protocol.
    class ClientPlugin
      def initialize(env, provider: "anthropic", images: true)
        @env = env
        @provider = provider
        @images = images
      end

      def name = @provider

      def apply(context)
        http = HTTP.new
        context.on_dispose { http.close }
        check_api
        clients = Clients.new(http)
        context.service("llm", clients.build(provider: @provider, api: api, key: @env[variable("API_KEY")],
                                             base_url: @env[variable("BASE_URL")], images: @images))
        context.service("llm_clients", clients)
      end

      private

      def variable(name) = "#{@provider.upcase}_#{name}"

      # OpenAI's side speaks two protocols, which OPENAI_API names.
      def check_api
        return unless @provider == "openai"

        known = [OpenAIResponses::API, OpenAICompletions::API]
        raise "OPENAI_API must be #{known.join(" or ")}, not #{api}" unless known.include?(api)
      end

      def api
        given = @env[variable("API")].to_s
        given.empty? ? default_api : given
      end

      # A method, not a table: a table would read OpenAI's client at every start.
      def default_api = @provider == "openai" ? OpenAIResponses::API : Anthropic::API
    end
  end
end
