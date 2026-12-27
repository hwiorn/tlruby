# frozen_string_literal: true

require "open3"
require "tmpdir"
require_relative "../test_helper"
require "tlruby/kernel"
require "tlruby/mods/snapshot"

class SnapshotModTest < Minitest::Test
  def init_git_repo(dir)
    Open3.capture3("git", "-C", dir, "init", "-q")
    Open3.capture3("git", "-C", dir, "config", "user.name", "Test")
    Open3.capture3("git", "-C", dir, "config", "user.email", "test@example.com")
    File.write(File.join(dir, "app.rb"), "v1\n")
    Open3.capture3("git", "-C", dir, "add", "app.rb")
    Open3.capture3("git", "-C", dir, "commit", "-q", "-m", "init")
  end

  def test_undo_and_redo_restore_workspace
    Dir.mktmpdir do |dir|
      init_git_repo(dir)
      kernel = TLRuby::Kernel.new
      mod = TLRuby::Mods::Snapshot.new(cwd: dir, enabled: true)
      kernel.load(mod)
      assert_same mod, kernel.service("snapshot")

      # Capture v1, then edit app.rb and create extra.rb
      snap1 = mod.capture(label: "before-edit")
      refute_nil snap1
      File.write(File.join(dir, "app.rb"), "v2\n")
      File.write(File.join(dir, "extra.rb"), "new file\n")

      msg = mod.undo
      assert_includes msg, snap1.id
      assert_equal "v1\n", File.read(File.join(dir, "app.rb"))
      refute File.exist?(File.join(dir, "extra.rb"))

      msg2 = mod.redo_last
      assert_includes msg2, "Reapplied"
      assert_equal "v2\n", File.read(File.join(dir, "app.rb"))
      assert_equal "new file\n", File.read(File.join(dir, "extra.rb"))
      kernel.unload(mod.name)
    end
  end

  def test_does_not_touch_user_git_index
    Dir.mktmpdir do |dir|
      init_git_repo(dir)
      File.write(File.join(dir, "staged.rb"), "staged\n")
      Open3.capture3("git", "-C", dir, "add", "staged.rb")
      File.write(File.join(dir, "untracked.rb"), "untracked\n")

      mod = TLRuby::Mods::Snapshot.new(cwd: dir, enabled: true)
      mod.capture(label: "check")
      out, _err, _st = Open3.capture3("git", "-C", dir, "diff", "--cached", "--name-only")
      assert_equal "staged.rb", out.strip
      mod.cleanup!
    end
  end

  def test_non_git_workspace_safe
    Dir.mktmpdir do |dir|
      mod = TLRuby::Mods::Snapshot.new(cwd: dir, enabled: true)
      assert_nil mod.capture
      assert_includes mod.undo, "not a git workspace"
    end
  end

  def test_snapshot_retention_cap
    Dir.mktmpdir do |dir|
      init_git_repo(dir)
      mod = TLRuby::Mods::Snapshot.new(cwd: dir, enabled: true, max_snapshots: 2)
      3.times { |i| mod.capture(label: "t#{i}") }
      assert_equal 2, mod.undo_stack.size
      mod.cleanup!
    end
  end
end
