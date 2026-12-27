# frozen_string_literal: true

require "rbconfig"
require "tmpdir"
require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/auto_format"

class AutoFormatModTest < Minitest::Test
  def test_formats_matching_extension
    Dir.mktmpdir do |dir|
      file = File.join(dir, "hello.txt")
      File.write(file, "hello")
      kernel = TLRuby::Kernel.new
      mod = TLRuby::Mods::AutoFormat.new(
        enabled: true,
        formatters: { ".txt" => [RbConfig.ruby, "-e", 'File.write(ARGV[0], File.read(ARGV[0]).upcase)'] }
      )
      kernel.load(mod)
      assert_same mod, kernel.service("auto_format")

      kernel.emit("tool_result", { tool_name: "edit", path: file, is_error: false })
      assert_equal "HELLO", File.read(file)
      assert_nil mod.last_warning
    end
  end

  def test_skips_on_tool_error
    Dir.mktmpdir do |dir|
      file = File.join(dir, "hello.txt")
      File.write(file, "hello")
      mod = TLRuby::Mods::AutoFormat.new(
        enabled: true,
        formatters: { ".txt" => [RbConfig.ruby, "-e", 'File.write(ARGV[0], "CHANGED")'] }
      )
      assert_nil mod.observe_tool_result({ tool_name: "edit", path: file, is_error: true })
      assert_equal "hello", File.read(file)
    end
  end

  def test_timeout_or_missing_binary_safe
    mod = TLRuby::Mods::AutoFormat.new(
      enabled: true,
      formatters: { ".rb" => ["definitely-missing-formatter-xyz"] }
    )
    msg = mod.format_file("foo.rb")
    assert_includes msg, "skipped"
    refute_nil mod.last_warning

    Dir.mktmpdir do |dir|
      file = File.join(dir, "slow.txt")
      File.write(file, "x")
      slow = TLRuby::Mods::AutoFormat.new(
        enabled: true,
        timeout: 0.1,
        formatters: { ".txt" => [RbConfig.ruby, "-e", "sleep 5"] }
      )
      tmsg = slow.format_file(file)
      assert_includes tmsg, "timed out"
    end
  end

  def test_no_shell_injection_on_filename
    Dir.mktmpdir do |dir|
      marker = File.join(dir, "pwned")
      tricky = File.join(dir, "a; touch pwned.txt")
      File.write(tricky, "safe")
      mod = TLRuby::Mods::AutoFormat.new(
        enabled: true,
        formatters: { ".txt" => [RbConfig.ruby, "-e", "ARGV[0]"] }
      )
      Dir.chdir(dir) { mod.format_file(tricky) }
      refute File.exist?(marker)
      refute File.exist?(File.join(dir, "pwned.txt"))
    end
  end
end
