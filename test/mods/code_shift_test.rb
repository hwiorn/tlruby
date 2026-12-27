# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/code_shift"

class CodeShiftModTest < Minitest::Test
  def test_detects_external_edit_and_ignores_own_edit
    Dir.mktmpdir do |dir|
      file = File.join(dir, "app.rb")
      File.write(file, "puts 'v1'\n")

      kernel = TLRuby::Kernel.new
      mod = TLRuby::Mods::CodeShift.new(cwd: dir)
      kernel.load(mod)
      assert_same mod, kernel.service("code_shift")

      # Read tracks the file
      kernel.emit("tool_result", { tool_name: "read", path: "app.rb", is_error: false })
      assert_equal 1, mod.tracked_count
      assert_nil mod.pending_notice

      # Own edit refreshes fingerprint — no shift
      File.write(file, "puts 'v2'\n")
      File.utime(Time.now + 2, Time.now + 2, file)
      kernel.emit("tool_result", { tool_name: "edit", path: "app.rb", is_error: false })
      assert_nil mod.pending_notice

      # External edit triggers shift notice
      File.write(file, "puts 'v3-external'\n")
      File.utime(Time.now + 4, Time.now + 4, file)
      notice = mod.pending_notice
      assert_includes notice, "app.rb (modified)"
    end
  end

  def test_reports_each_shift_once
    Dir.mktmpdir do |dir|
      file = File.join(dir, "lib.rb")
      File.write(file, "a = 1\n")
      mod = TLRuby::Mods::CodeShift.new(cwd: dir)
      mod.record("lib.rb")

      File.write(file, "a = 2\n")
      File.utime(Time.now + 2, Time.now + 2, file)
      assert_equal [["lib.rb", :modified]], mod.drain_shifts
      assert_empty mod.drain_shifts
    end
  end

  def test_deleted_or_unreadable_file_safe
    Dir.mktmpdir do |dir|
      file = File.join(dir, "temp.rb")
      File.write(file, "x = 1\n")
      mod = TLRuby::Mods::CodeShift.new(cwd: dir)
      mod.record("temp.rb")
      File.delete(file)

      assert_equal [["temp.rb", :deleted]], mod.drain_shifts
      assert_equal 0, mod.tracked_count
    end
  end

  def test_bounded_tracked_files
    Dir.mktmpdir do |dir|
      mod = TLRuby::Mods::CodeShift.new(cwd: dir, max_tracked: 3)
      5.times do |i|
        f = File.join(dir, "f#{i}.rb")
        File.write(f, "v = #{i}\n")
        mod.record(f)
      end
      assert_equal 3, mod.tracked_count
      # Out-of-workspace path is ignored
      refute mod.record("/etc/hosts")
    end
  end
end
