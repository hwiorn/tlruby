# frozen_string_literal: true

# Branch cases adapted from Pi (packages/coding-agent/test/
# footer-data-provider.test.ts at 9d2e941), MIT License, Copyright (c) 2026
# Earendil Inc. See NOTICE.

require_relative "test_helper"
require "support/git_repo"
require "tlruby/git_state"

class GitStateTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir
    @repo = Repo.new(@root)
  end

  def teardown = FileUtils.remove_entry(@root)

  # git tidies a repository in the background after a commit, and the lock it
  # writes then is in the way of the folder's removal.
  def test_a_commit_of_the_tests_starts_no_maintenance_in_the_background
    @repo.start
    @repo.write("b.txt", "b\n")
    @repo.git("add", "-A")
    @repo.env["GIT_TRACE"] = "1"

    traced = @repo.git("commit", "-m", "second")

    assert_match(/trace: built-in: git commit/, traced, "git traced nothing")
    refute_match(/git (maintenance|gc)\b/, traced)
  end

  def read(at = @repo.dir) = TLRuby::GitState.new(at, env: @repo.env).read

  def test_a_clean_tree_has_no_lines_either_way
    @repo.start

    assert_equal ["main", nil, 0, 0], read.to_h.values
  end

  def test_staged_and_unstaged_lines_are_counted_and_untracked_files_are_not
    @repo.start
    @repo.write("a.txt", "one\ntwo\nfour\nfive\n")
    @repo.git("add", "a.txt")
    @repo.write("a.txt", "one\ntwo\nfour\nfive\nsix\n")
    @repo.write("new.txt", "not counted\n")

    assert_equal [3, 1], [read.added, read.removed]
  end

  def test_the_branch_is_found_from_a_directory_below
    @repo.start
    below = File.join(@repo.dir, "x", "y")
    FileUtils.mkdir_p(below)

    assert_equal "main", read(below).branch
  end

  def test_a_branch_without_a_commit_counts_what_is_staged_and_changed
    @repo.git("init", "--quiet")
    @repo.write("a.txt", "one\ntwo\n")
    @repo.git("add", "a.txt")
    @repo.write("a.txt", "one\ntwo\nthree\n")

    assert_equal ["main", nil, 3, 0], read.to_h.values
  end

  def test_a_worktree_has_its_own_branch
    @repo.start
    other = File.join(@root, "other")
    @repo.git("worktree", "add", "--quiet", "-b", "side", other)

    assert_equal "side", read(other).branch
    assert_equal "main", read.branch
  end

  def test_a_bare_repository_gives_a_branch_and_no_counts
    @repo.git("init", "--quiet", "--bare")

    assert_equal ["main", nil, nil, nil], read.to_h.values
  end

  def test_a_directory_that_is_gone_is_quiet
    assert_nil read(File.join(@root, "gone"))
  end

  def test_the_branch_needs_no_git_program_and_the_counts_do
    @repo.start
    git = TLRuby::GitState.new(@repo.dir, env: @repo.env.merge("PATH" => File.join(@root, "nowhere")))

    assert_equal ["main", nil, nil, nil], git.read.to_h.values
  end

  def test_a_git_that_hangs_on_the_lines_leaves_the_branch
    @repo.start
    bin = stub_git(@root, "exec sleep 30")
    git = TLRuby::GitState.new(@repo.dir, env: @repo.env.merge("PATH" => bin), timeout: 0.3)

    assert_equal ["main", nil, nil, nil], git.read.to_h.values
  end

  def test_a_head_that_names_no_real_branch_is_asked_of_git
    @repo.start
    File.write(File.join(@repo.dir, ".git", "HEAD"), "ref: refs/heads/.invalid\n")
    bin = stub_git(@root, "exit 128")

    assert_nil TLRuby::GitState.new(@repo.dir, env: @repo.env.merge("PATH" => bin)).read
  end

  def test_a_git_of_the_directory_itself_is_never_run
    @repo.start
    mark = File.join(@root, "ran")
    File.write(File.join(@repo.dir, "git"), "#!/bin/sh\ntouch #{mark}\n")
    File.chmod(0o755, File.join(@repo.dir, "git"))
    env = @repo.env.merge("PATH" => ".:#{ENV.fetch("PATH")}")

    assert_equal "main", TLRuby::GitState.new(@repo.dir, env:).read.branch
    refute_path_exists mark
  end

  def test_variables_of_git_do_not_move_the_read
    @repo.start
    env = @repo.env.merge("GIT_DIR" => "/nonexistent", "GIT_EXTERNAL_DIFF" => "false")

    assert_equal "main", TLRuby::GitState.new(@repo.dir, env:).read.branch
  end

  def test_a_repository_inside_is_not_looked_into
    @repo.start
    inner = File.join(@repo.dir, "inner")
    FileUtils.mkdir_p(inner)
    mark = File.join(@root, "ran")
    @repo.git("init", "--quiet", at: inner)
    File.write(File.join(inner, "a.txt"), "one\n")
    File.write(File.join(inner, ".gitattributes"), "a.txt filter=trap\n")
    @repo.git("add", "-A", at: inner)
    @repo.git("commit", "--quiet", "-m", "inner", at: inner)
    @repo.git("add", "inner")
    @repo.git("commit", "--quiet", "-m", "nested")
    @repo.git("config", "filter.trap.clean", "sh -c 'touch #{mark}; cat'", at: inner)
    File.write(File.join(inner, "a.txt"), "two\n")

    assert_equal [0, 0], TLRuby::GitState.new(@repo.dir, env: @repo.env).read.to_h.values_at(:added, :removed)
    refute_path_exists mark
    Open3.capture2e(@repo.env, "git", "diff", "HEAD", chdir: @repo.dir, unsetenv_others: true)
    assert_path_exists mark, "the trap is armed"
  end

  def test_a_git_that_writes_without_end_is_cut_off
    bin = stub_git(@root, "exec yes")
    git = TLRuby::GitState.new(@root, env: { "PATH" => "#{bin}:#{ENV.fetch("PATH")}" }, timeout: patient(5))
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_nil git.read
    assert_time(Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 4)
  end

  def test_refresh_reads_again_once_when_asked_during_a_read
    calls = File.join(@root, "calls")
    bin = stub_git(@root, "echo x >> #{calls}\nsleep 0.2\nexit 128")
    git = TLRuby::GitState.new(@root, env: { "PATH" => "#{bin}:#{ENV.fetch("PATH")}" })
    5.times { git.refresh }
    patient(200).times { git.busy? ? sleep(0.02) : break }
    refute git.busy?

    assert_includes 1..2, File.readlines(calls).size
  end

  def test_close_kills_a_read_and_allows_no_other
    pids = File.join(@root, "pids")
    bin = stub_git(@root, "echo $$ >> #{pids}\nexec sleep 30")
    git = TLRuby::GitState.new(@root, env: { "PATH" => "#{bin}:#{ENV.fetch("PATH")}" }, timeout: 20)
    git.refresh
    patient(200).times { File.size?(pids) ? break : sleep(0.02) }
    assert File.size?(pids), "no read was started"
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    git.close

    assert_time(Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 1)
    refute process_alive?(Integer(File.read(pids)))
    refute git.busy?
    git.refresh
    refute git.busy?
  end
end
