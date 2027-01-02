# frozen_string_literal: true

# The estimate of tokens from characters is Pi's
# (packages/ai/src/utils/estimate.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require_relative "llm/message"

module TLRuby
  # What a conversation cost in tokens. What the provider reports is the truth;
  # a reply without any usage is estimated from its characters and marked so.
  module Usage
    # As Pi's estimate (packages/ai/src/utils/estimate.ts) counts text and images.
    CHARS_PER_TOKEN = 3.5
    IMAGE_CHARS = 4800
    # Unlike Pi: a Hangul syllable, a kana or a Han character is about a token
    # of its own, and counting them like Latin letters halves the estimate.
    CJK = /[\p{Hangul}\p{Hiragana}\p{Katakana}\p{Han}]/

    # The four kinds of tokens, added up.
    class Tally
      # @dynamic input, output, cache_read, cache_write, cost
      attr_reader :input, :output, :cache_read, :cache_write
      # In dollars, of the replies whose price is known.
      attr_reader :cost

      def initialize
        @input = 0
        @output = 0
        @cache_read = 0
        @cache_write = 0
        @cost = 0.0
        @estimated = @priced = @unpriced = false
      end

      def add(usage)
        @input += usage.input
        @output += usage.output
        @cache_read += usage.cache_read
        @cache_write += usage.cache_write
        cost_hash = usage.cost
        priced_cost = cost_hash && (cost_hash[:totalFromProvider] == true || cost_hash[:total].to_f.positive?)
        # A cost of nothing is a price as well: that of a model that is free.
        total = priced_cost ? cost_hash&.fetch(:total) : usage.billed || cost_hash&.fetch(:total)
        if total
          @priced = true
          @cost += total.is_a?(Float) ? total : Float(total.to_s)
        else
          @unpriced = true
        end
        @estimated ||= usage.estimated == true
      end

      # Whether any part of the sum is an estimate.
      def estimated? = @estimated

      # Whether the price of any reply is known, and whether that of any is not.
      def priced? = @priced
      def unpriced? = @unpriced

      def total = input + output + cache_read + cache_write

      def to_h
        { "input" => input, "output" => output, "cacheRead" => cache_read, "cacheWrite" => cache_write,
          "totalTokens" => total, "estimated" => (true if estimated?) }.compact
      end

      def to_s
        "#{"about " if estimated?}#{total} tokens used#{", partly estimated" if estimated?} (input #{input}, " \
          "output #{output}, cache read #{cache_read}, cache write #{cache_write})"
      end
    end

    # The cost a session's file records, or nil.
    def self.cost_said(said)
      return unless said.is_a?(Hash) && said["total"].is_a?(Numeric)

      said.transform_keys(&:to_sym)
    end

    # Whether the provider counted anything for this reply.
    def self.reported?(usage) = [usage.input, usage.output, usage.cache_read, usage.cache_write].any?(&:positive?)

    # The total of a session, from the entries of its file. Every reply and
    # summary counts, those on other branches too, because each was paid for.
    # The block is as in by_model; without one no recorded 0 is a price.
    def self.of_entries(entries, &free)
      seen_children = {} #: Hash[String, bool]
      entries.each_with_object(Tally.new) do |entry, tally|
        message = paid(entry)
        next unless message && message["usage"].is_a?(Hash)
        if entry["customType"] == CHILD_KIND && message["childSessionId"] && message["entryId"]
          key = "#{message["childSessionId"]}:#{message["entryId"]}"
          next if seen_children[key]

          seen_children[key] = true
        end
        tally.add(priced(message, &free))
      end
    end

    # The usage +message+ records. A file records 0 for a price that was not
    # known, so the block says whether such a reply truly cost nothing, unless
    # the provider said what it charged.
    def self.priced(message)
      usage = restored(message["usage"])
      cost = usage.cost
      return usage if cost && (cost.fetch(:total).positive? || cost[:totalFromProvider] == true)

      free = block_given? && yield(message["provider"].to_s, message["model"].to_s, usage)
      usage.cost = ({ total: 0.0 } if free)
      usage
    end

    # The entry of tlruby's own that keeps what a summary that was not made
    # cost, with its "provider", "model" and "usage".
    SUMMARY_KIND = "tlruby.summary_usage"
    # As SUMMARY_KIND, for what a judgment cost. The judgment is not kept.
    JUDGE_KIND = "tlruby.judge_usage"
    CHILD_KIND = "tlruby.child_usage"
    PAID_KINDS = [SUMMARY_KIND, JUDGE_KIND, CHILD_KIND].freeze

    # What a line of a session's file paid for, a reply or a summary, with its
    # "usage" and who was asked; nil of another line.
    def self.paid(entry)
      if entry["type"] == "compaction"
        said = { "usage" => entry["usage"] }
        details = entry["details"]
        return details.is_a?(Hash) ? details.merge(said) : said
      end
      return entry["data"] if PAID_KINDS.include?(entry["customType"]) && entry["data"].is_a?(Hash)

      message = entry["message"]
      message if message.is_a?(Hash) && message["role"] == "assistant"
    end

    # What each model of a session used, by "provider/model" in the order they
    # first answered, and under nil all of them together. Every branch counts,
    # as each reply was paid for. The block says whether a reply that records no
    # cost truly cost nothing.
    def self.by_model(entries, &free)
      total = Tally.new
      models = {} #: Hash[String?, Tally]
      seen_children = {} #: Hash[String, bool]
      entries.each do |entry|
        message = paid(entry)
        # A summary another program wrote does not say which model made it.
        next unless message && message["usage"].is_a?(Hash) && message["model"]
        if entry["customType"] == CHILD_KIND && message["childSessionId"] && message["entryId"]
          key = "#{message["childSessionId"]}:#{message["entryId"]}"
          next if seen_children[key]

          seen_children[key] = true
        end

        usage = priced(message, &free)
        next unless reported?(usage)

        total.add(usage)
        (models["#{message["provider"]}/#{message["model"]}"] ||= Tally.new).add(usage)
      end
      models.merge(nil => total)
    end

    # How many tokens the conversation of +branch+ holds, as its last reply
    # counted them, or nil when no reply says so.
    def self.in_context(branch)
      usage = last_reply(branch) or return
      usage.input + usage.output + usage.cache_read + usage.cache_write
    end

    # The usage of the last reply of +branch+ that counted any, or nil. After a
    # summary the older counts say nothing of what is sent next.
    def self.last_reply(branch)
      branch.reverse_each do |entry|
        return if entry["type"] == "compaction"

        message = entry["message"]
        next unless message.is_a?(Hash) && message["role"] == "assistant" && message["usage"].is_a?(Hash)
        next if %w[error aborted].include?(message["stopReason"])

        usage = restored(message["usage"])
        return usage if reported?(usage)
      end
      nil
    end

    # Fills +reply+'s usage for a provider that sent none. The whole request
    # counts as input, since how much of it was cached cannot be known.
    def self.estimate!(request, reply)
      reply.usage.input = estimate_request(request)
      reply.usage.output = tokens(reply.content.map { |block| said_in(block) })
      reply.usage.estimated = true
    end

    def self.estimate_text(text) = tokens([text])

    # The system prompt, the tools and every message of a request.
    def self.estimate_request(request)
      parts = [] #: Array[String | Integer]
      parts << request.system_prompt.to_s
      parts.concat(request.tools.map { |tool| "#{tool.name}#{tool.description}#{JSON.generate(tool.parameters)}" })
      request.messages.each do |message|
        content = message.content
        content.is_a?(String) ? parts << content : parts.concat(content.map { |block| said_in(block) })
      end
      tokens(parts)
    end

    # The text of a block, or what an image counts as, in characters.
    def self.said_in(block)
      case block
      when LLM::Text then block.text
      when LLM::Thinking then block.thinking
      when LLM::ToolCall then "#{block.name}#{JSON.generate(block.arguments)}"
      when LLM::Image then IMAGE_CHARS
      end
    end

    # +parts+ are texts, or counts of characters that are not Hangul or CJK.
    def self.tokens(parts)
      wide = 0
      other = 0
      parts.each do |part|
        if part.is_a?(String)
          found = part.scan(CJK).size
          wide += found
          other += part.length - found
        else
          other += part
        end
      end
      wide + (other / CHARS_PER_TOKEN).ceil
    end

    # What a provider charged, of a usage as a session records it. Its cost is a
    # Hash then, with 0 also where no price was known, and says itself whether
    # the provider told it.
    def self.billed_said(said)
      cost = said["cost"]
      LLM::Usage.billed_from(said) if !cost.is_a?(Hash) || cost["totalFromProvider"] == true
    end

    def self.restored(said)
      usage = LLM::Usage.new
      usage.input = said["input"].to_i
      usage.output = said["output"].to_i
      usage.cache_read = said["cacheRead"].to_i
      usage.cache_write = said["cacheWrite"].to_i
      usage.estimated = said["estimated"] == true
      usage.cost = cost_said(said["cost"])
      usage.billed = billed_said(said)
      usage
    end

    private_class_method :said_in, :tokens, :restored
  end
end
