# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "rbconfig"
require "tmpdir"

# No test reads the real home folder, whatever a default falls back to.
ENV["HOME"] = Dir.mktmpdir("tlruby-test-home")
%w[TLRUBY_PROFILE TLRUBY_CODING_AGENT_DIR PI_CODING_AGENT_DIR].each { |name| ENV.delete(name) }
Minitest.after_run { FileUtils.rm_rf(ENV.fetch("HOME")) }

# A home folder of its own for each test, with a work folder inside it.
module Homes
  LIB = File.expand_path("../../lib", __dir__)

  def setup
    @home = File.realpath(Dir.mktmpdir("tlruby-home"))
    @cwd = File.join(@home, "work")
    Dir.mkdir(@cwd)
  end

  def teardown
    system("chmod", "-R", "u+rwX", @home)
    FileUtils.rm_rf(@home)
  end

  def put(path, content, mode: nil)
    full = File.join(@home, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.binwrite(full, content.is_a?(String) ? content : JSON.generate(content))
    File.chmod(mode, full) if mode
    full
  end

  def read(path) = File.binread(File.join(@home, path))

  def json(path) = JSON.parse(read(path))

  # The first lines of a script a child process of a test runs.
  def child_head
    "$LOAD_PATH.unshift(#{LIB.dump})\n" \
      "require \"tlruby/config\"\nrequire \"tlruby/profile\"\nrequire \"tlruby/folder_import\"\n"
  end

  # Every entry below +folder+ with its kind, mode, time and bytes.
  def snapshot(folder)
    root = File.join(@home, folder)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: root).sort.to_h do |name|
      full = File.join(root, name)
      stat = File.lstat(full)
      held = if stat.symlink? then File.readlink(full)
             elsif stat.file? && stat.readable? then Digest::SHA256.file(full).hexdigest
             end
      [name, [stat.ftype, stat.mode, stat.mtime, held]]
    end
  end
end
