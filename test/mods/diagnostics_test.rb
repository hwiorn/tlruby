# frozen_string_literal: true

require "tmpdir"
require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/diagnostics"

class DiagnosticsModTest < Minitest::Test
  def test_attaches_ruby_syntax_diagnostics
    Dir.mktmpdir do |dir|
      good = File.join(dir, "good.rb")
      bad = File.join(dir, "bad.rb")
      File.write(good, "def ok = 1\n")
      File.write(bad, "def broken(\n")

      kernel = TLRuby::Kernel.new
      mod = TLRuby::Mods::Diagnostics.new(enabled: true)
      kernel.load(mod)
      assert_same mod, kernel.service("diagnostics")

      assert_nil mod.check_file(good)
      diag = mod.check_file(bad)
      refute_nil diag
      assert_includes diag, "bad.rb"
    end
  end

  def test_runs_after_edit_success
    Dir.mktmpdir do |dir|
      bad = File.join(dir, "err.rb")
      File.write(bad, "if true\n")
      mod = TLRuby::Mods::Diagnostics.new(enabled: true)
      assert_nil mod.observe_tool_result({ tool_name: "edit", path: bad, is_error: true })
      refute_nil mod.observe_tool_result({ tool_name: "edit", path: bad, is_error: false })
    end
  end

  def test_timeout_or_missing_checker_safe
    mod = TLRuby::Mods::Diagnostics.new(enabled: true, checkers: { ".rb" => ["no-such-checker-xyz"] })
    msg = mod.check_file("a.rb")
    assert_includes msg, "unavailable"
  end

  def test_output_capped_and_safe
    Dir.mktmpdir do |dir|
      file = File.join(dir, "many.rb")
      File.write(file, "x\n")
      mod = TLRuby::Mods::Diagnostics.new(
        enabled: true,
        max_lines: 3,
        checkers: { ".rb" => [RbConfig.ruby, "-e", '20.times { |i| warn "err #{i}" }; exit 1'] }
      )
      out = mod.check_file(file)
      assert_equal 3, out.lines.size
    end
  end
end
