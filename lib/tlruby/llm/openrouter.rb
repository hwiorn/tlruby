# frozen_string_literal: true

# How a cost OpenRouter tells is counted follows Pi
# (packages/ai/src/utils/openrouter-cost.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE. Unlike Pi, a response that does
# not say whose key was used counts what OpenRouter charged.

module TLRuby
  module LLM
    # What OpenRouter says in each response about what it charged
    # (openrouter.ai/docs/guides/guides/usage-accounting): usage.cost, in
    # credits, which are US dollars. It says so unasked.
    module OpenRouter
      HOST = /(\A|\.)openrouter\.ai\z/i
      # Far more than one answer costs: a number above it is taken for a fault.
      MOST_DOLLARS = 10_000

      def self.serves?(uri) = HOST.match?(uri.host.to_s)

      # The dollars the response of which +sent+ is the usage cost, or nil when
      # it says nothing that can be that. With the user's own key at the
      # upstream provider, what that one charges to it comes on top.
      def self.charged(sent)
        cost = dollars(sent["cost"])
        return cost unless cost && sent["is_byok"] == true

        details = sent["cost_details"]
        own = upstream(details) if details.is_a?(Hash)
        own && (cost + own)
      end

      # Chat Completions and Responses name the two halves differently.
      def self.upstream(details)
        total = details["upstream_inference_cost"]
        return dollars(total) unless total.nil?

        [%w[prompt completions], %w[input output]].filter_map do |halves|
          first, second = halves.map { |half| dollars(details["upstream_inference_#{half}_cost"]) }
          first + second if first && second
        end.first
      end

      def self.dollars(value)
        value.to_f if (value.is_a?(Integer) || value.is_a?(Float)) && value.between?(0, MOST_DOLLARS)
      end
      private_class_method :upstream, :dollars
    end
  end
end
