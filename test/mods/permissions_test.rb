# frozen_string_literal: true

require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/permissions"

class PermissionsModTest < Minitest::Test
  def test_rule_evaluation_order
    mod = TLRuby::Mods::Permissions.new(
      enabled: true,
      rules: [
        { action: "read", resource: "lib/**/*.rb", effect: :allow },
        { action: "edit", resource: ".env*", effect: :deny },
        { action: "edit", resource: "*", effect: :allow }
      ]
    )

    assert_equal [:allow, "lib/**/*.rb"], mod.evaluate("read", "lib/tlruby/cli.rb")
    # Deny takes precedence over wildcard allow
    assert_equal [:deny, ".env*"], mod.evaluate("edit", ".env.local")
    assert_equal [:allow, "*"], mod.evaluate("edit", "lib/app.rb")
    assert_equal [:ask, nil], mod.evaluate("bash", "rm -rf /tmp/foo")
  end

  def test_guard_blocks_denied_tool
    kernel = TLRuby::Kernel.new
    mod = TLRuby::Mods::Permissions.new(
      enabled: true,
      rules: [{ action: "edit", resource: "*.secret", effect: :deny }]
    )
    kernel.load(mod)
    assert_same mod, kernel.service("permissions")

    err = assert_raises(TLRuby::Mods::Permissions::DeniedError) do
      mod.check!("edit", "keys.secret")
    end
    assert_equal "*.secret", err.rule_pattern
    assert_includes err.message, "*.secret"
  end

  def test_invalid_rule_fails_closed
    mod = TLRuby::Mods::Permissions.new(enabled: true, rules: [{ action: "read", resource: "*", effect: :bogus }])
    assert_equal [:deny, "*"], mod.evaluate("read", "README.md")
  end

  def test_opt_in_default_off
    kernel = TLRuby::Kernel.new
    mod = TLRuby::Mods::Permissions.new
    kernel.load(mod)
    refute mod.enabled?
    assert_raises(TLRuby::Kernel::PluginError) { kernel.service("permissions") }
  end
end
