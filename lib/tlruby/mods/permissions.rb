# frozen_string_literal: true

module TLRuby
  module Mods
    # Opt-in pattern-based tool permission rules (action + resource glob -> allow|deny|ask).
    class Permissions
      NAME = "permissions"
      VALID_EFFECTS = %i[allow deny ask].freeze

      class DeniedError < StandardError
        # @dynamic rule_pattern
        attr_reader :rule_pattern

        def initialize(message, rule_pattern: nil)
          @rule_pattern = rule_pattern
          super(message)
        end
      end

      class Rule
        # @dynamic action, resource, effect
        attr_reader :action, :resource, :effect

        def initialize(action:, resource:, effect:)
          @action = action.to_s
          @resource = resource.to_s
          @effect = effect
        end

        def matches?(tool_name, target)
          return false unless @action == "*" || @action == tool_name

          return true if @resource == "*"

          File.fnmatch?(@resource, target, File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH)
        end
      end

      def initialize(rules: [], enabled: false, default_effect: :ask, on_ask: nil)
        @enabled = enabled
        @default_effect = VALID_EFFECTS.include?(default_effect) ? default_effect : :deny
        @on_ask = on_ask
        @rules = compile_rules(rules)
      end

      def name = NAME

      def enabled? = @enabled

      def apply(context)
        return unless @enabled

        context.service("permissions", self)
        context.around("tool", guard: true) do |request, next_step|
          enforce_request(request)
          next_step.call(request)
        end
      end

      # Returns [effect_symbol, matched_pattern_or_nil].
      # Deny takes precedence if any matching rule is :deny; otherwise first match wins.
      def evaluate(action, resource)
        tool = action.to_s
        target = resource.to_s
        first_match = nil #: [Symbol, String]?
        @rules.each do |rule|
          next unless rule.matches?(tool, target)

          return [:deny, rule.resource] if rule.effect == :deny

          first_match = [rule.effect, rule.resource] unless first_match
        end
        first_match || [@default_effect, nil]
      end

      def check!(action, resource)
        effect, pattern = evaluate(action, resource)
        case effect
        when :allow
          true
        when :deny
          raise DeniedError.new("Permission denied for #{action}(#{resource}) by rule '#{pattern || "default"}'",
                                rule_pattern: pattern)
        when :ask
          asker = @on_ask
          approved = asker ? asker.call(action.to_s, resource.to_s) : false
          return true if approved

          raise DeniedError.new("Permission not granted for #{action}(#{resource})", rule_pattern: pattern)
        else
          raise DeniedError.new("Invalid permission effect for #{action}(#{resource})", rule_pattern: pattern)
        end
      end

      private

      def compile_rules(raw_rules)
        return [Rule.new(action: "*", resource: "*", effect: :deny)] unless raw_rules.is_a?(Array)

        raw_rules.map do |entry|
          if entry.is_a?(Hash)
            action = entry[:action] || entry["action"]
            resource = entry[:resource] || entry["resource"]
            effect_raw = entry[:effect] || entry["effect"]
            effect = effect_raw.is_a?(Symbol) ? effect_raw : effect_raw.to_s.to_sym
            if action.nil? || resource.nil? || !VALID_EFFECTS.include?(effect)
              Rule.new(action: "*", resource: "*", effect: :deny)
            else
              Rule.new(action: action.to_s, resource: resource.to_s, effect: effect)
            end
          else
            Rule.new(action: "*", resource: "*", effect: :deny)
          end
        end
      end

      def enforce_request(request)
        return unless request.is_a?(Hash)

        action = (request[:tool] || request["tool"] || request[:name] || request["name"]).to_s
        args = request[:arguments] || request["arguments"]
        resource =
          if args.is_a?(Hash)
            (args["path"] || args[:path] || args["command"] || args[:command] || "").to_s
          else
            ""
          end
        check!(action, resource)
      end
    end
  end
end
