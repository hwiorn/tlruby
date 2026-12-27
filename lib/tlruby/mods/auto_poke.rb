# frozen_string_literal: true

module TLRuby
  module Mods
    # Opt-in Auto-Poke mod (/poke on|off|status) that nudges the agent when a
    # turn stops with unfinished TODOs, bounded by max_pokes and budget.
    class AutoPoke
      NAME = "auto-poke"
      DEFAULT_MAX_POKES = 5
      STOP_ERRORS = %w[error aborted cancelled].freeze

      # @dynamic poke_count, max_pokes
      attr_reader :poke_count, :max_pokes

      def initialize(enabled: false, max_pokes: DEFAULT_MAX_POKES)
        @enabled = enabled
        @active = enabled
        @max_pokes = max_pokes
        @poke_count = 0
      end

      def name = NAME

      def enabled? = @enabled

      def active? = @active

      def apply(context)
        return unless @enabled

        context.service("auto_poke", self)
        context.command("poke", description: "Toggle automatic follow-up pokes (/poke on|off|status)") do |args|
          handle_command(args.to_s)
        end
        context.on_dispose { reset! }
      end

      def handle_command(args)
        parts = args.strip.split(/\s+/)
        verb = parts.first.to_s.downcase
        case verb
        when "on"
          @active = true
          "Auto-poke ON (max #{@max_pokes})."
        when "off"
          @active = false
          @poke_count = 0
          "Auto-poke OFF."
        when "max"
          n = parts[1].to_i
          if n.positive?
            @max_pokes = n
            "Auto-poke max set to #{@max_pokes}."
          else
            "Usage: /poke max <positive integer>"
          end
        else
          status_badge
        end
      end

      def status_badge
        state = @active ? "ON" : "OFF"
        "poke:#{state}(#{@poke_count}/#{@max_pokes})"
      end

      def cancel!
        @poke_count = 0
      end

      def reset!
        @active = false
        @poke_count = 0
      end

      # Returns a follow-up prompt string if a poke should fire, or nil otherwise.
      def next_poke(stop_reason:, pending_todos:, budget_exceeded: false)
        return nil unless @active

        if STOP_ERRORS.include?(stop_reason.to_s)
          return nil
        end

        if pending_todos <= 0
          @poke_count = 0
          return nil
        end

        return nil if budget_exceeded || @poke_count >= @max_pokes

        @poke_count += 1
        "Continue working on the remaining #{pending_todos} unfinished TODO item(s) (#{@poke_count}/#{@max_pokes})."
      end
    end
  end
end
