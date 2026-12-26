# frozen_string_literal: true

# The floor below which a shortfall counts as noise, and the lifetime of a
# cache, are Pi's (packages/coding-agent/src/core/cache-stats.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require_relative "message"
require_relative "network"

module TLRuby
  module LLM
    # Watches that each request starts with the same bytes as the one before,
    # which is what a provider's prompt cache needs, and says why when it does
    # not.
    #
    # What has to stay equal: the model, the system prompt, the tool list and
    # every message sent before. The cache markers do not count, because the
    # client moves the last one forward with the conversation, and neither does
    # writing one text as a string or as a single block, which marking it does.
    class PrefixGuard
      # A shortfall this small is the noise of a provider's cache blocks. The
      # floor and the lifetime of a cache are Pi's (core/cache-stats.ts).
      NOISE_FLOOR_TOKENS = 1024
      TTL_SECONDS = 300

      # What one request started with.
      class Start
        # @dynamic model, protocol, system, tools, names, messages
        attr_reader :model, :protocol, :system, :tools, :names, :messages

        def initialize(payload)
          # The body names its protocol by the members it has.
          @protocol = if payload.key?(:input) then "openai-responses"
                      elsif payload.key?(:stream_options) then "openai-completions"
                      else "anthropic-messages"
                      end
          offered = payload.fetch(:tools, []) #: Array[Hash[Symbol, LLM::json]]
          sent = payload.fetch(:messages) { payload.fetch(:input, []) } #: Array[LLM::json]
          system = payload[:system] || payload[:instructions]
          # The OpenAI protocols send the system prompt as the first message.
          first = sent.first
          system, *sent = sent if system.nil? && first.is_a?(Hash) && %w[system developer].include?(first[:role])
          @model = payload[:model].to_s
          @system = written(system)
          @tools = written(offered)
          # Chat Completions puts a tool's name under :function.
          @names = offered.map { |tool| (tool[:name] || tool.dig(:function, :name)).to_s }
          @messages = sent.map { |message| written(blocks(message)) }
        end

        private

        def blocks(message)
          return message unless message.is_a?(Hash)

          content = message[:content]
          content.is_a?(String) ? message.merge(content: [{ type: "text", text: content }]) : message
        end

        def written(value) = JSON.generate(unmarked(value))

        # +value+ without the cache marks, which move from request to request.
        # Only what holds one is copied: of a long conversation, little does.
        def unmarked(value)
          return value unless marked?(value)

          case value
          when Hash then value.except(:cache_control).transform_values { |inner| unmarked(inner) }
          else value.map { |inner| unmarked(inner) }
          end
        end

        def marked?(value)
          case value
          when Hash then value.key?(:cache_control) || value.any? { |_, inner| marked?(inner) }
          when Array then value.any? { |inner| marked?(inner) }
          else false
          end
        end
      end

      # What a session keeps to compare its next request with, after a restart.
      # @dynamic fingerprint
      attr_reader :fingerprint

      def initialize(previous = nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @fingerprint = previous
        @clock = clock
        @told = [] #: Array[Symbol]
        @prompt = nil
        @answered_at = nil
        @cached = false
        @changed = false
        @idle = 0.0
      end

      # Takes the body about to be sent, and returns what to tell the user when
      # its start is not the one before.
      def sent(payload)
        start = Start.new(payload)
        previous = @fingerprint
        now = fingerprint_of(start)
        change = previous && difference(previous, start, now)
        @changed = !!change
        @fingerprint = now
        answered_at = @answered_at
        @idle = answered_at ? @clock.call - answered_at : 0.0
        "Prompt cache: #{change}, so this request cannot reuse the cache." if change
      end

      # After a summary the messages sent before are gone: the next request is
      # held to the rest of the start only, and may read nothing from the cache.
      def summarized
        @fingerprint = @fingerprint&.merge("count" => 0, "messages" => digest([]))
        @prompt = nil
      end

      # Takes what the provider counted for the reply, and returns what to tell
      # the user about a miss that the request does not explain.
      def answered(usage)
        before = @prompt
        cached = @cached
        prompt = usage.input + usage.cache_read + usage.cache_write
        @prompt = prompt
        @cached ||= (usage.cache_read + usage.cache_write).positive?
        @answered_at = @clock.call
        return if @changed || !before || !cached

        expected = prompt < before ? prompt : before
        return unless expected - usage.cache_read > NOISE_FLOOR_TOKENS

        missed(usage.cache_read, expected)
      end

      private

      def missed(read, expected)
        idle = @idle > TTL_SECONDS
        kind = idle ? :idle : :miss
        return if @told.include?(kind)

        @told << kind
        found = "Prompt cache: the provider read #{read} of about #{expected} cached tokens"
        return "#{found} although the start of the request did not change." unless idle

        "#{found}; it had been idle for #{(@idle / 60).round} minutes, longer than the cache lasts."
      end

      def difference(previous, start, now)
        if previous["model"] != now["model"]
          "the model changed from #{previous["model"]} to #{now["model"]}"
        elsif previous["protocol"] && previous["protocol"] != now["protocol"]
          "the protocol changed from #{previous["protocol"]} to #{now["protocol"]}"
        elsif previous["tools"] != now["tools"]
          "the tool list changed#{tool_changes(previous["toolNames"], start.names)}"
        elsif previous["system"] != now["system"]
          instructions = previous["instructions"] && previous["instructions"] != now["instructions"]
          "the system prompt changed#{" (project instructions)" if instructions}"
        elsif previous["messages"] != digest(start.messages.first(previous["count"].to_s.to_i))
          "earlier messages changed"
        end
      end

      def tool_changes(before, after)
        names = before.is_a?(Array) ? before.map(&:to_s) : after
        added = after - names
        removed = names - after
        parts = [("added #{added.join(", ")}" unless added.empty?),
                 ("removed #{removed.join(", ")}" unless removed.empty?)].compact
        parts.empty? ? " (a definition or their order)" : " (#{parts.join("; ")})"
      end

      def fingerprint_of(start)
        { "model" => start.model, "protocol" => start.protocol, "system" => digest([start.system]),
          "instructions" => digest([start.system[%r{<project_context>.*</project_context>}].to_s]),
          "tools" => digest([start.tools]), "toolNames" => start.names, "count" => start.messages.size,
          "messages" => digest(start.messages) }
      end

      # JSON keeps no raw newline, so joined lines cannot run together.
      def digest(lines)
        LLM.load_network
        OpenSSL::Digest::SHA256.hexdigest(lines.join("\n"))
      end
    end
  end
end
