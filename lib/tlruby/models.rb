# frozen_string_literal: true

# The model catalog, adapted from Pi (packages/ai/src/models.ts and
# packages/coding-agent/src/core/model-resolver.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. The data under models/ is made from Pi's by
# script/models. See NOTICE.

require "json"
require_relative "models/custom"
require_relative "models/model"

module TLRuby
  # What is known of the models that can be asked.
  module Models
    # A models.json entry that cannot be used.
    class Invalid < StandardError; end

    # Whether one of +values+, as auth.json and models.json write a key, names
    # one. A "!command" counts without being run.
    def self.key?(values, secret)
      values.any? do |value|
        value.is_a?(String) && !value.empty? && (value.start_with?("!") || !secret.resolve(value).nil?)
      end
    end

    # +text+ without anything that would move the cursor or change colors.
    def self.shown(text) = text.scrub("?").gsub(/[[:cntrl:]]/, " ")

    # The models of the built-in providers and those models.json adds or
    # changes. The data of a provider is read when one of its models is asked
    # for.
    class Catalog
      DEFAULTS = { "anthropic" => "claude-opus-5-5", "openai" => "gpt-6.2-sol" }.freeze
      APIS = { "anthropic" => "anthropic-messages", "openai" => "openai-responses" }.freeze
      DATA = File.join(__dir__.to_s, "models")

      # +providers+ is the "providers" object of models.json. Raises Invalid.
      def initialize(providers = {}, file: "~/.tlruby/agent/models.json")
        @custom = Custom.new(providers, APIS)
        @file = file
        @built_in = {} #: Hash[String, Array[definition]]
        @definitions = {} #: Hash[String, Array[definition]]
        @models = {} #: Hash[String, Array[Model]]
      end

      # What of models.json is left out, for the user to read.
      def notices = @custom.notices

      def providers = DEFAULTS.keys | @custom.names

      def models(provider)
        @models[provider] ||= definitions(provider).map { Model.new(provider, it) }.freeze
      end

      def all = providers.flat_map { models(it) }

      # The models of the providers the block says have a key.
      def available(&) = providers.select(&).flat_map { models(it) }

      # The model that +provider+ is asked for under +id+. One that is not
      # listed, as one newer than the catalog, gets safe defaults and a note
      # that says so. nil for a provider nothing is known of.
      def model(provider, id)
        return unless providers.include?(provider)

        models(provider).find { it.id == id } || unlisted(provider, id)
      end

      def default_id(provider) = DEFAULTS[provider] || models(provider).first&.id

      # +reference+ as a known provider's name and an id, or nil. A name may
      # hold "/" itself, so the longest one counts.
      def split(reference)
        lower = reference.downcase
        provider = providers.select { lower.start_with?("#{it.downcase}/") }.max_by(&:length) or return
        id = reference.delete_prefix(reference[0, provider.length + 1].to_s)
        [provider, id] unless id.empty?
      end

      # The listed models +reference+ ("id" or "provider/id") can mean: one, or
      # none, or several that nothing decides between. The block says which
      # providers can be used and is only asked when more than one serves it.
      def resolve(reference, &usable)
        raw = all.select { it.id.casecmp?(reference) }
        named = named_by(reference, raw)
        others = raw - [named]
        candidates = [named, *others].compact
        return candidates.take(1) if candidates.map(&:provider).uniq.size <= 1
        return [named] if named && usable&.call(named.provider)

        usable_others = others.select { usable&.call(it.provider) }
        return usable_others if usable_others.size == 1

        usable_others.empty? && named ? [named] : candidates
      end

      private

      def named_by(reference, raw)
        provider, id = split(reference)
        return unless provider && id

        models(provider).find { it.id.casecmp?(id) } || raw.find { it.provider == provider }
      end

      def definitions(provider)
        return [] unless providers.include?(provider)

        @definitions[provider] ||= @custom.apply(provider, built_in(provider))
      end

      def built_in(provider)
        return [] unless DEFAULTS.key?(provider)

        @built_in[provider] ||= begin
          text = File.read(File.join(DATA, "#{provider}.json"), encoding: "UTF-8")
          JSON.parse(text, freeze: true).fetch("models")
        end
      end

      # Its context window is left unknown: a guess that is too small would
      # take a long answer for an overflow. No price is made up either.
      def unlisted(provider, id)
        like = DEFAULTS[provider]
        definition = like ? built_in_like(provider, like) : bare(provider)
        traits = like ? "think and read images as #{like} does" : "read text only and not to think"
        note = "tlruby knows nothing of #{Models.shown("#{provider}/#{id}")}: it takes it to #{traits}, asks for " \
               "at most #{definition.fetch("maxTokens")} tokens, does not know its context window and counts " \
               "no cost. #{@file} can describe it."
        Model.new(provider, definition.merge("id" => id, "name" => id), note: note)
      end

      # The default model's, with the smallest output limit of the provider's
      # models that think.
      def built_in_like(provider, like)
        found = definitions(provider).find { it.fetch("id") == like } #: definition
        smallest = built_in(provider).select { it.fetch("reasoning") }.map { it.fetch("maxTokens") }.min
        found.except("contextWindow", "cost").merge("maxTokens" => smallest)
      end

      # What Pi takes of a model of an added provider when nothing is said.
      def bare(provider)
        @custom.connection(provider, definitions(provider).first)
               .merge("maxTokens" => Custom::MAX_TOKENS, "input" => ["text"], "reasoning" => false)
      end
    end
  end
end
