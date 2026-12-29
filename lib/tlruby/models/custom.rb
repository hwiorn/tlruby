# frozen_string_literal: true

# What models.json says of models, adapted from Pi (packages/coding-agent/src/
# core/model-config.ts and provider-composer.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"

module TLRuby
  module Models
    # @dynamic self.key?, self.shown
    NONE = {} #: record
    NONE.freeze

    # The "providers" of models.json, checked, to lay over the catalog. Keys
    # and addresses of the built-in providers stay the settings' business.
    class Custom
      # @dynamic notices, names
      APIS = %w[anthropic-messages openai-responses openai-completions].freeze
      CONTEXT_WINDOW = 128_000
      MAX_TOKENS = 16_384
      FREE = { "input" => 0, "output" => 0, "cacheRead" => 0, "cacheWrite" => 0 }.freeze
      # What an override replaces; cost, thinkingLevelMap and compat are merged.
      REPLACED = %w[name input reasoning attachment toolCall contextWindow maxTokens].freeze
      INPUT_MODALITIES = %w[text image audio video pdf].freeze
      NOT_YET = %w[headers inputLimits promptCache samplingParams samplingParamsByThinkingLevel].freeze
      # The only field of "compat" that changes what is sent.
      APPLIED_COMPAT = %w[forceAdaptiveThinking].freeze

      # One provider of the file.
      class Entry
        # @dynamic api, base_url, compat, models, overrides
        attr_reader :api, :base_url, :compat, :models, :overrides

        def initialize(api:, base_url:, compat:, models:, overrides:)
          @api = api
          @base_url = base_url
          @compat = compat
          @models = models
          @overrides = overrides
        end
      end

      attr_reader :notices, :names

      # +built_in+ maps each built-in provider to the API of its models.
      def initialize(providers, built_in)
        @built_in = built_in
        @notices = [] #: Array[String]
        # A frozen copy, so that nothing of it changes under a model.
        copy = JSON.parse(JSON.generate(providers), freeze: true) #: record
        @entries = copy.to_h { |name, value| [name, entry(name, value)] }
        @names = @entries.keys.select { usable?(_1) }.freeze
      end

      # +definitions+, the catalog's models of +provider+, with what the file
      # says laid over them: its address, API and compat, then its models, then
      # its overrides.
      def apply(provider, definitions)
        found = @entries[provider] or return definitions

        list = definitions.map { moved(_1, found) }
        found.models.each do |model|
          at = list.index { _1.fetch("id") == model.fetch("id") }
          at ? list[at] = model : list << model
        end
        list.map { overridden(_1, found.overrides[_1.fetch("id")]) }
      end

      # How an unlisted model of an added provider is reached: as the provider
      # says, or else as its +first+ model is.
      def connection(provider, first)
        found = @entries.fetch(provider)
        first ||= {} #: definition
        { "api" => found.api || first["api"], "baseUrl" => found.base_url || first["baseUrl"],
          "compat" => found.compat }.compact
      end

      private

      def usable?(name)
        found = @entries.fetch(name)
        return true if @built_in.key?(name) || !found.models.empty?

        usable = !found.base_url.nil? && APIS.include?(found.api)
        unless usable
          @notices << "providers.#{name} has no model tlruby can ask and lacks a baseUrl or an api tlruby speaks, " \
                      "so it is left out"
        end
        usable
      end

      def entry(name, value)
        invalid("providers", "must not hold control characters in a name") if name.match?(/[[:cntrl:]]/)
        path = "providers.#{name}"
        from = object(value, path)
        compat = from.key?("compat") ? compat_said(from["compat"], "#{path}.compat") : {} #: record
        found = Entry.new(api: string(from, "api", path), base_url: string(from, "baseUrl", path), compat: compat,
                          models: [], overrides: overrides(from, path))
        list(from, "models", path).each_with_index do |model, at|
          defined = definition(name, found, model, "#{path}.models[#{at}]")
          found.models << defined if defined
        end
        found
      end

      def definition(provider, entry, value, path)
        from = checked(object(value, path), path)
        invalid("#{path}.id", "must be a non-empty string") unless from.key?("id")
        return left_out(path, "tlruby only asks chat models") unless [nil, "chat"].include?(from["type"])

        api = from["api"] || entry.api || @built_in[provider]
        raise Invalid, "#{path}: \"api\" is not set, at the provider or the model" unless api
        return left_out(path, "tlruby does not speak #{Models.shown(api)}") unless APIS.include?(api)

        url = from["baseUrl"] || entry.base_url
        unless url || @built_in.key?(provider)
          raise Invalid, "providers.#{provider}: \"baseUrl\" is required when defining custom models"
        end

        filled(from, api, url, entry.compat)
      end

      # A model the file gives no cost has no known price.
      def filled(from, api, url, compat)
        { "name" => from["id"], "contextWindow" => CONTEXT_WINDOW, "maxTokens" => MAX_TOKENS, "input" => ["text"],
          "reasoning" => false }
          .merge(from.slice("id", "thinkingLevelMap", *REPLACED, "cost"))
          .merge("api" => api, "baseUrl" => url, "compat" => compat.merge(from.fetch("compat", NONE))).compact
      end

      def left_out(path, reason)
        @notices << "#{path}: #{reason}, so the model is left out"
        nil
      end

      def overrides(from, path)
        return NONE unless from.key?("modelOverrides")

        path = "#{path}.modelOverrides"
        object(from["modelOverrides"], path).to_h do |id, value|
          where = "#{path}.#{Models.shown(id)}"
          [id, checked(object(value, where), where, whole_cost: false)]
        end
      end

      # A built-in model with what its provider says of all its models.
      def moved(definition, entry)
        api = entry.api if APIS.include?(entry.api)
        said = { "api" => api, "baseUrl" => entry.base_url }.compact
        said["compat"] = definition.fetch("compat", NONE).merge(entry.compat) unless entry.compat.empty?
        definition.merge(said)
      end

      def overridden(definition, override)
        return definition unless override

        merged = definition.merge(override.slice(*REPLACED))
        merged["cost"] = (definition["cost"] || FREE).merge(override["cost"]) if override["cost"]
        %w[thinkingLevelMap compat].each do |key|
          merged[key] = definition.fetch(key, NONE).merge(override[key]) if override[key]
        end
        merged
      end

      # The fields of a model or an override that are read, of the right kinds.
      def checked(from, path, whole_cost: true)
        %w[id name api baseUrl].each { string(from, _1, path) }
        %w[contextWindow maxTokens].each { count(from, _1, path) }
        reasoning = from.fetch("reasoning", false)
        invalid("#{path}.reasoning", "must be true or false") unless [true, false].include?(reasoning)
        if from.key?("attachment") && ![true, false].include?(from["attachment"])
          invalid("#{path}.attachment", "must be true or false")
        end
        if from.key?("toolCall") && ![true, false].include?(from["toolCall"])
          invalid("#{path}.toolCall", "must be true or false")
        end
        input(from, path)
        efforts(from, path)
        cost(from, path, whole: whole_cost)
        compat_said(from["compat"], "#{path}.compat") if from.key?("compat")
        (from.keys & NOT_YET).each { @notices << "#{path}.#{_1} is not supported yet, so it is ignored" }
        from
      end

      # The compat of a file, checked, with every field that is not applied
      # named.
      def compat_said(value, path)
        compat = object(value, path)
        (compat.keys - APPLIED_COMPAT).each do |key|
          @notices << "#{path}.#{Models.shown(key)} is not supported yet, so it is ignored"
        end
        compat
      end

      def string(from, key, path)
        return unless from.key?(key)

        value = from[key]
        invalid("#{path}.#{key}", "must be a non-empty string") unless value.is_a?(String) && !value.empty?
        invalid("#{path}.#{key}", "must not hold control characters") if value.match?(/[[:cntrl:]]/)
        value
      end

      def count(from, key, path)
        return unless from.key?(key)

        value = from[key]
        invalid("#{path}.#{key}", "must be a positive whole number") unless value.is_a?(Integer) && value.positive?
      end

      def input(from, path)
        return unless from.key?("input")

        kinds = from["input"]
        return if kinds.is_a?(Array) && kinds.all? { INPUT_MODALITIES.include?(_1) }

        invalid("#{path}.input", "must be a list of #{INPUT_MODALITIES.join(", ")}")
      end

      def efforts(from, path)
        return unless from.key?("thinkingLevelMap")

        object(from["thinkingLevelMap"], "#{path}.thinkingLevelMap").each do |level, effort|
          next if effort.nil? || (effort.is_a?(String) && !effort.match?(/[[:cntrl:]]/))

          invalid("#{path}.thinkingLevelMap.#{Models.shown(level)}", "must be a string or null")
        end
      end

      # An override may give any of the prices; a model gives all four.
      def cost(from, path, whole:)
        return unless from.key?("cost")

        path = "#{path}.cost"
        prices = object(from["cost"], path)
        numbers(prices, FREE.keys, path, all: whole)
        list(prices, "tiers", path).each_with_index do |tier, at|
          where = "#{path}.tiers[#{at}]"
          numbers(object(tier, where), ["inputTokensAbove", *FREE.keys], where, all: true)
        end
      end

      def numbers(from, keys, path, all:)
        keys.each do |key|
          next unless all || from.key?(key)

          invalid("#{path}.#{key}", "must be a number") unless from[key].is_a?(Numeric)
        end
      end

      def list(from, key, path)
        return [] unless from.key?(key)

        value = from[key]
        invalid("#{path}.#{key}", "must be a list") unless value.is_a?(Array)
        value
      end

      def object(value, path)
        invalid(path, "must be a JSON object") unless value.is_a?(Hash)
        value
      end

      def invalid(path, problem) = raise(Invalid, "#{path} #{problem}")
    end
  end
end
