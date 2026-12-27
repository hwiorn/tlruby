# frozen_string_literal: true

module TLRuby
  module Mods
    # Opt-in multi-account / provider router mod (/accounts) with per-account
    # spend tracking and strict secret redaction.
    class AccountRouter
      NAME = "account-router"

      class Account
        # @dynamic label, provider, env_key, budget_usd, spent_usd, spent_usd=
        attr_reader :label, :provider, :env_key, :budget_usd
        attr_accessor :spent_usd

        def initialize(label:, provider:, env_key:, budget_usd: nil, spent_usd: 0.0)
          @label = label.to_s
          @provider = provider.to_s
          @env_key = env_key.to_s
          @budget_usd = budget_usd
          @spent_usd = spent_usd.to_f
        end

        def summary
          budget = @budget_usd
          if budget && budget.positive?
            pct = ((@spent_usd / budget) * 100.0).round(1)
            format("%s (%s) $%.4f/$%.2f (%.1f%%)", @label, @provider, @spent_usd, budget, pct)
          else
            format("%s (%s) $%.4f", @label, @provider, @spent_usd)
          end
        end
      end

      # @dynamic active_label
      attr_reader :active_label

      def initialize(accounts: [], enabled: false, active: nil)
        @enabled = enabled
        @accounts = {} #: Hash[String, Account]
        accounts.each { |acct| @accounts[acct.label] = acct }
        @active_label = active && @accounts.key?(active) ? active : @accounts.keys.first
      end

      def name = NAME

      def enabled? = @enabled

      def active = @active_label ? @accounts[@active_label] : nil

      def accounts = @accounts.values

      def apply(context)
        return unless @enabled

        context.service("account_router", self)
        context.command("accounts", description: "List or switch provider accounts (/accounts [label])") do |args|
          handle_command(args.to_s)
        end
      end

      def switch(label, env: ENV.to_h)
        target = @accounts[label.to_s]
        return "Unknown account: #{label}" unless target

        secret = env[target.env_key]
        if secret.nil? || secret.to_s.strip.empty?
          return "Cannot switch to #{target.label}: missing credential env #{target.env_key}"
        end

        @active_label = target.label
        "Switched active account to #{target.summary}"
      end

      def record_spend(usd)
        acct = active
        return 0.0 unless acct

        acct.spent_usd += usd.to_f
      end

      def status_badge
        acct = active
        acct ? "[#{acct.summary}]" : "[no-account]"
      end

      def handle_command(args, env: ENV.to_h)
        target = args.strip
        return @accounts.values.map(&:summary).join("\n") if target.empty?

        switch(target, env: env)
      end
    end
  end
end
