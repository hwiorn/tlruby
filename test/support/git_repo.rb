# frozen_string_literal: true

require "fileutils"
require "open3"

# git tidies a repository in the background after a commit, and the lock it
# writes then is in the way of the folder's removal. These go before the command
# of each git a test runs.
GIT_NO_MAINTENANCE = %w[-c gc.auto=0 -c maintenance.auto=false].freeze

# A repository of its own, cut off from the configuration of whoever runs the
# tests.
class Repo
  attr_reader :dir, :env, :home

  def initialize(root, path: ENV.fetch("PATH"))
    @dir = File.join(root, "repo")
    @home = File.join(root, "home")
    [dir, home].each { |made| FileUtils.mkdir_p(made) }
    @env = { "PATH" => path, "HOME" => home, "XDG_CONFIG_HOME" => home, "GIT_CONFIG_NOSYSTEM" => "1" }
  end

  def git(*args, at: dir)
    out, status = Open3.capture2e(env, "git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c",
                                  "init.defaultBranch=main", *GIT_NO_MAINTENANCE, *args, chdir: at,
                                  unsetenv_others: true)
    raise "git #{args.join(" ")}: #{out}" unless status.success?

    out
  end

  def write(name, content) = File.write(File.join(dir, name), content)

  def start(files = { "a.txt" => "one\ntwo\nthree\n" })
    git("init", "--quiet")
    files.each { |name, content| write(name, content) }
    git("add", "-A")
    git("commit", "--quiet", "-m", "first")
    self
  end
end

# A directory for PATH that holds a +git+ made of +script+.
def stub_git(root, script)
  bin = File.join(root, "bin")
  FileUtils.mkdir_p(bin)
  File.write(File.join(bin, "git"), "#!/bin/sh\n#{script}\n")
  File.chmod(0o755, File.join(bin, "git"))
  bin
end

def process_alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
end
