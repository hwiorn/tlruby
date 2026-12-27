# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/account_router"

class AccountRouterModTest < Minitest::Test
  def sample_accounts
    [
      TLRuby::Mods::AccountRouter::Account.new(label: "work", provider: "anthropic", env_key: "WORK_KEY", budget_usd: 10.0),
      TLRuby::Mods::AccountRouter::Account.new(label: "personal", provider: "openrouter", env_key: "PERSONAL_KEY", budget_usd: 5.0)
    ]
  end

  def test_switch_account_profile_and_redacts_secrets_in_ui
    kernel = TLRuby::Kernel.new
    mod = TLRuby::Mods::AccountRouter.new(accounts: sample_accounts, enabled: true)
    kernel.load(mod)
    assert_same mod, kernel.service("account_router")

    env = { "WORK_KEY" => "sk-secret-work-12345", "PERSONAL_KEY" => "sk-secret-personal-99999" }
    mod.record_spend(0.25)
    assert_includes mod.status_badge, "work"
    refute_includes mod.status_badge, "sk-secret"

    msg = mod.switch("personal", env: env)
    assert_includes msg, "personal"
    assert_equal "personal", mod.active_label
    refute_includes msg, "sk-secret-personal"
  end

  def test_missing_credential_keeps_previous
    mod = TLRuby::Mods::AccountRouter.new(accounts: sample_accounts, enabled: true)
    msg = mod.switch("personal", env: { "WORK_KEY" => "ok" })
    assert_includes msg, "missing credential"
    assert_equal "work", mod.active_label
  end
end
