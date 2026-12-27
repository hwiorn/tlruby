# frozen_string_literal: true

# Cases ported from Pi's write and file mutation queue tests
# (packages/coding-agent/test/tools.test.ts and file-mutation-queue.test.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc.

require "test_helper"
require "json"
require "open3"
require "rbconfig"
require "async"
require "support/timing"
require "support/tool_pipeline"
require "tlruby/tools/write"
require "tlruby/tools/edit"

class WriteTest < Minitest::Test
  include ToolPipeline

  ROOT = File.dirname(__dir__, 2)

  # A tool that notes when each call starts and ends, to watch the pipeline
  # order calls that name the same file.
  class Slow
    def initialize(events) = (@events = events)
    def name = "slow"
    def description = "waits a little"
    def parameters = { "type" => "object", "properties" => {} }
    def changed_path(arguments) = arguments["path"]

    def execute(arguments, signal:)
      @events << [:start, arguments["tag"]]
      sleep 0.02
      @events << [:end, arguments["tag"]]
      TLRuby::Tools::Result.text("ok")
    end
  end

  def setup
    @dir = Dir.mktmpdir("tlruby-write")
    @home = Dir.pwd
    Dir.chdir(@dir)
    @pipeline = builtin_pipeline(@dir)
  end

  def teardown
    Dir.chdir(@home)
    FileUtils.chmod_R(0o700, @dir)
    FileUtils.remove_entry(@dir)
  end

  def write_file(path, content, signal: nil)
    call_tool(@pipeline, "write", { "path" => path, "content" => content }, signal: signal)
  end

  def assert_written(path, result)
    assert_equal ["Successfully wrote to #{path}", false], [text_of(result), result.is_error]
  end

  # Runs a write in a child process whose files may not grow past +limit+ bytes.
  def write_under_a_size_limit(path, on_limit:, limit: 8192)
    script = <<~RUBY
      require "tlruby/tools/write"
      Signal.trap("XFSZ", "IGNORE") if ARGV[1] == "report"
      begin
        TLRuby::Tools::Write.new(cwd: Dir.pwd).execute({ "path" => ARGV[0], "content" => "n" * 100_000 }, signal: nil)
      rescue RuntimeError => error
        puts error.message
      end
    RUBY
    Open3.capture2e(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", script, path, on_limit.to_s,
                    rlimit_fsize: limit)
  end

  def test_writes_contents_and_reports_the_path_as_given
    result = write_file("a.txt", "Test content")

    assert_written "a.txt", result
    assert_equal "Test content", File.read("a.txt")
  end

  def test_writes_an_empty_file
    result = write_file("empty.txt", "")

    assert_written "empty.txt", result
    assert_equal 0, File.size("empty.txt")
    assert_equal 0, result.details.fetch(:bytesWritten)
  end

  def test_creates_missing_parent_directories
    result = write_file("nested/dir/test.txt", "Nested content")

    assert_written "nested/dir/test.txt", result
    assert_equal "Nested content", File.read("nested/dir/test.txt")
  end

  def test_refuses_a_directory
    FileUtils.mkdir("sub")
    result = write_file("sub", "x")

    assert result.is_error
    assert_match(/\AEISDIR: Is a directory, open '#{Regexp.escape(File.join(@dir, "sub"))}'\z/, text_of(result))
    assert_equal ["sub"], Dir.children(@dir)
    assert_empty Dir.children("sub")
  end

  def test_a_write_killed_midway_leaves_the_old_file_intact
    File.write("big.txt", "old content\n")
    _, status = write_under_a_size_limit(File.join(@dir, "big.txt"), on_limit: :die)

    assert status.signaled?, "the write was not interrupted: #{status.inspect}"
    assert_equal "old content\n", File.read("big.txt")
  end

  def test_reports_a_full_disk_and_keeps_the_old_file
    File.write("big.txt", "old content\n")
    output, status = write_under_a_size_limit(File.join(@dir, "big.txt"), on_limit: :report)

    assert status.success?, output
    assert_match(/\AEFBIG: File too large, write '/, output)
    assert_equal "old content\n", File.read("big.txt")
    assert_equal ["big.txt"], Dir.children(@dir)
    File.symlink("/dev/full", "full")
    result = write_file("full", "x")

    assert result.is_error
    assert_match(/\AENOSPC: No space left on device, write '/, text_of(result))
  end

  def test_a_path_starting_with_a_tilde_is_under_the_home_directory
    previous = Dir.home
    ENV["HOME"] = File.join(@dir, "home")
    result = write_file("~/notes/a.txt", "hi")

    assert_written "~/notes/a.txt", result
    assert_equal "hi", File.read(File.join(@dir, "home/notes/a.txt"))
    refute_path_exists File.join(@dir, "~")
  ensure
    ENV["HOME"] = previous
  end

  def test_reports_the_number_of_bytes_written
    result = write_file("a.txt", "héllo €\n")

    assert_equal 11, result.details.fetch(:bytesWritten)
    assert_equal 11, File.size("a.txt")
  end

  def test_keeps_the_mode_of_an_existing_file_and_follows_symlinks
    FileUtils.mkdir("real")
    File.write("real/a.sh", "old")
    File.chmod(0o750, "real/a.sh")
    File.symlink("real/a.sh", "link.sh")
    File.symlink("real/later.txt", "dangling.txt")
    write_file("link.sh", "new")
    write_file("dangling.txt", "made")

    assert File.symlink?("link.sh")
    assert File.symlink?("dangling.txt")
    assert_equal ["new", 0o750], [File.read("real/a.sh"), File.stat("real/a.sh").mode & 0o7777]
    assert_equal "made", File.read("real/later.txt")
    assert_equal %w[a.sh later.txt], Dir.children("real").sort
  end

  def test_a_new_file_gets_the_usual_mode
    write_file("a.txt", "x")

    assert_equal 0o666 & ~File.umask, File.stat("a.txt").mode & 0o777
  end

  def test_refuses_a_file_without_write_permission
    File.write("locked.txt", "old")
    File.chmod(0o444, "locked.txt")
    result = write_file("locked.txt", "new")

    assert result.is_error
    assert_match(/\AEACCES: Permission denied, open '/, text_of(result))
    assert_equal "old", File.read("locked.txt")
  end

  def test_writes_nothing_once_cancelled
    result = write_file("a.txt", "x", signal: Flag.new(true))

    assert_equal ["Operation aborted", true], [text_of(result), result.is_error]
    refute_path_exists "a.txt"
  end

  def test_a_cancel_while_the_diff_is_made_leaves_the_file_as_it_was
    File.write("a.txt", "old\n")
    signal = Flag.new(false)
    describe = TLRuby::Tools::EditDiff.method(:describe)
    TLRuby::Tools::EditDiff.define_singleton_method(:describe) do |*given|
      signal.aborted = true
      describe.call(*given)
    end

    result = write_file("a.txt", "new\n", signal: signal)

    assert_equal ["Operation aborted", true], [text_of(result), result.is_error]
    assert_equal "old\n", File.read("a.txt")
  ensure
    TLRuby::Tools::EditDiff.define_singleton_method(:describe, describe) if describe
  end

  def test_each_hunk_of_a_patch_says_which_lines_of_both_texts_it_covers
    old = Array.new(12) { "line#{_1 + 1}\n" }
    new = ["first\n", *old[0, 3], *old[4, 4], "eight and a half\n", *old[8, 3], "last\n"]

    patch = TLRuby::Tools::LineDiff.new(old.join, new.join).patch("a.txt", 0)

    assert_equal ["@@ -0,0 +1,1 @@", "@@ -4,1 +4,0 @@", "@@ -8,0 +9,1 @@", "@@ -12,1 +13,1 @@"],
                 patch.lines(chomp: true).grep(/\A@@/)
  end

  def run_together(paths)
    events = []
    pipeline = TLRuby::Tools::Pipeline.new(Registry.new([Slow.new(events)]))
    Sync do
      paths.map.with_index do |path, tag|
        Async { call_tool(pipeline, "slow", { "path" => path, "tag" => tag }) }
      end.each(&:wait)
    end
    events
  end

  def one_at_a_time = [[:start, 0], [:end, 0], [:start, 1], [:end, 1]]

  def test_calls_on_one_file_run_one_at_a_time_however_it_is_spelled
    FileUtils.mkdir("real")
    File.symlink("real", "linked")
    File.write("real/old.txt", "x")
    File.symlink("real/target.txt", "alias.txt")

    { "a new file through a linked directory" => %w[linked/new.txt real/new.txt],
      "a new file below missing directories" => %w[linked/a/b/new.txt real/a/b/new.txt],
      "two spellings of a new file" => ["#{@dir}/real/./other.txt", "#{@dir}/real/sub/../other.txt"],
      "an existing file through a link" => %w[linked/old.txt real/old.txt],
      "a link to a file not there yet" => %w[alias.txt real/target.txt] }.each do |name, paths|
      assert_equal one_at_a_time, run_together(paths), name
    end
  end

  def test_calls_on_two_hard_links_take_one_turn_at_a_time
    File.write("first", "text")
    File.link("first", "second")
    assert_equal one_at_a_time, run_together(%w[first second])
  end

  def test_calls_on_different_files_run_together
    assert_equal [[:start, 0], [:start, 1]], run_together(%w[a.txt b.txt]).first(2)
  end

  def test_no_queue_is_kept_for_a_file_no_call_is_using
    queue = TLRuby::Tools::FileQueue.new
    Sync do
      first = Async { queue.hold("a") { sleep 0.02 } }
      second = Async { queue.hold("a") { sleep 0.02 } }
      stopped = Async { queue.hold("a") { sleep 1 } }
      sleep 0.01
      refute_empty queue
      stopped.stop
      [first, second].each(&:wait)
    end

    assert_empty queue
  end

  def test_an_edit_and_a_write_of_one_file_run_in_the_order_asked
    File.write("a.txt", "one\n")
    Sync do
      [Async { call_tool(@pipeline, "edit", { "path" => "a.txt", "edits" => [{ "oldText" => "one", "newText" => "two" }] }) },
       Async { write_file("./a.txt", "three\n") }].each(&:wait)
    end

    assert_equal "three\n", File.read("a.txt")
  end

  def linked_twice(name, content)
    File.write(name, content)
    File.link(name, "other-#{name}")
    name
  end

  def test_a_concurrent_creator_wins_even_after_the_last_check
    @pipeline.start_files
    link = File.method(:link)
    File.define_singleton_method(:link) do |from, to|
      File.write(to, "somebody else")
      link.call(from, to)
    end
    result = write_file("target", "ours")

    assert_equal "somebody else", File.read("target")
    assert_equal ["target"], Dir.children(@dir)
    assert result.is_error
    assert_match(/\bread\b/i, text_of(result))
  ensure
    File.define_singleton_method(:link, link) if link
  end

  def test_the_revision_is_rechecked_after_the_diff_before_a_rename_or_an_in_place_write
    @pipeline.start_files
    File.write("single", "old")
    linked_twice("linked", "old")
    describe = TLRuby::Tools::EditDiff.method(:describe)
    TLRuby::Tools::EditDiff.define_singleton_method(:describe) do |path, *contents|
      mtime = File.mtime(path)
      File.write(path, "new")
      File.utime(mtime, mtime, path)
      describe.call(path, *contents)
    end

    %w[single linked].each do |path|
      read = call_tool(@pipeline, "read", { "path" => path })
      @pipeline.history.record(read.page)
      result = write_file(path, "ours")
      assert result.is_error, text_of(result)
      assert_match(/\bread\b/i, text_of(result))
      assert_equal "new", File.read(path)
    end
    assert_equal "new", File.read("other-linked")
    assert_equal %w[linked other-linked single], Dir.children(@dir).sort
  ensure
    TLRuby::Tools::EditDiff.define_singleton_method(:describe, describe) if describe
  end

  def test_a_new_hard_link_during_staging_is_not_split_by_a_rename
    @pipeline.start_files
    File.write("first", "original")
    @pipeline.history.record(call_tool(@pipeline, "read", { "path" => "first" }).page)
    history = TLRuby::Tools::FileHistory
    current = history.method(:current)
    history.define_singleton_method(:current) do |path|
      File.link(path, "second") if Dir.glob(".tlruby-*.tmp").any? && !File.exist?("second")
      current.call(path)
    end
    result = write_file("first", "changed")

    assert result.is_error, text_of(result)
    assert_match(/\bread\b/i, text_of(result))
    assert File.identical?("first", "second")
    assert_equal "original", File.read("first")
    assert_equal %w[first second], Dir.children(@dir).sort
  ensure
    history.define_singleton_method(:current, current) if current
  end

  def test_cancelling_at_the_last_digest_cannot_publish_a_receipt
    @pipeline.start_files
    File.write("read", "cancel")
    File.write("edit", "before")
    @pipeline.history.record(call_tool(@pipeline, "read", { "path" => "edit" }).page)
    signal = Flag.new(false)
    history = TLRuby::Tools::FileHistory
    revision = history.method(:revision)
    history.define_singleton_method(:revision) do |file, digest|
      signal.aborted = true if digest == Digest::SHA256.hexdigest("cancel")
      revision.call(file, digest)
    end

    operations = { "read" => {}, "write" => { "content" => "cancel" },
                   "edit" => { "edits" => [{ "oldText" => "before", "newText" => "cancel" }] } }
    answers = operations.map do |name, arguments|
      signal.aborted = false
      result = call_tool(@pipeline, name, arguments.merge("path" => name), signal: signal)
      [result.is_error, text_of(result), result.page.nil?]
    end
    assert_equal [[true, "Operation aborted", true]] * 3, answers
  ensure
    history.define_singleton_method(:revision, revision) if revision
  end

  def test_a_receipt_does_not_follow_a_replacement_with_the_same_bytes
    @pipeline.start_files
    File.write("replacement", "ours")
    after_publish(-> { File.rename("replacement", "target") }) do
      result = write_file("target", "ours")
      assert_written "target", result
      assert_nil result.page
    end

    retrying = write_file("target", "another write")
    assert retrying.is_error, text_of(retrying)
    assert_equal "ours", File.read("target")
  end

  def test_cancellation_during_publication_does_not_grant_a_receipt
    @pipeline.start_files
    signal = Flag.new(false)
    after_publish(-> { signal.aborted = true }) do
      result = write_file("target", "published", signal: signal)
      assert_equal ["Operation aborted", true], [text_of(result), result.is_error]
    end

    retrying = write_file("target", "another write")
    assert retrying.is_error, text_of(retrying)
    assert_equal "published", File.read("target")
  end

  # Place an outside action between publication and receipt of the result.
  def after_publish(action)
    writer = TLRuby::Tools::Files.method(:write)
    TLRuby::Tools::Files.define_singleton_method(:write) do |*given, **options|
      writer.call(*given, **options).tap { action.call }
    end
    yield
  ensure
    TLRuby::Tools::Files.define_singleton_method(:write, writer)
  end

  def test_a_file_with_one_name_is_replaced_by_a_finished_copy
    File.write("a.txt", "old")
    before = File.stat("a.txt").ino
    write_file("a.txt", "new")

    refute_equal before, File.stat("a.txt").ino
  end

  def test_a_file_with_more_than_one_name_keeps_them_all
    linked_twice("a.txt", "the old and longer content\n")
    before = File.stat("a.txt").ino
    result = write_file("a.txt", "new\n")

    assert_written "a.txt", result
    assert_equal ["new\n", "new\n"], [File.read("a.txt"), File.read("other-a.txt")]
    assert_equal [before, 2], [File.stat("a.txt").ino, File.stat("a.txt").nlink]
    assert_equal %w[a.txt other-a.txt], Dir.children(@dir).sort
  end

  def test_a_file_of_another_group_keeps_its_group_and_itself
    other = (Process.groups - [Process.egid]).first
    skip "this user has no second group to give a file" unless other

    File.write("a.txt", "old")
    File.chown(nil, other, "a.txt")
    before = File.stat("a.txt").ino
    write_file("a.txt", "new")

    assert_equal ["new", before, other], [File.read("a.txt"), File.stat("a.txt").ino, File.stat("a.txt").gid]
    assert_equal ["a.txt"], Dir.children(@dir)
  end

  def test_writes_a_writable_file_in_a_folder_that_is_not_writable
    FileUtils.mkdir("sealed")
    File.write("sealed/a.txt", "old")
    File.chmod(0o500, "sealed")
    result = write_file("sealed/a.txt", "new")

    assert_written "sealed/a.txt", result
    assert_equal "new", File.read("sealed/a.txt")
    result = write_file("sealed/more.txt", "new")
    assert_match(/\AEACCES: Permission denied, open '/, text_of(result))
    assert_equal ["a.txt"], Dir.children("sealed")
  end

  def test_a_file_that_may_be_written_but_not_read_is_written_in_place
    linked_twice("a.txt", "old")
    File.chmod(0o200, "a.txt")
    result = write_file("a.txt", "new")
    File.chmod(0o600, "a.txt")

    assert_written "a.txt", result
    assert_equal "new", File.read("other-a.txt")
  end

  def test_a_full_disk_leaves_a_file_written_in_place_as_it_was
    linked_twice("big.txt", "old content\n")
    output, status = write_under_a_size_limit(File.join(@dir, "big.txt"), on_limit: :report)

    assert status.success?, output
    assert_match(/\AEFBIG: File too large, write '/, output)
    assert_equal "old content\n", File.read("big.txt")
    assert_equal %w[big.txt other-big.txt], Dir.children(@dir).sort
  end

  def test_a_write_in_place_killed_while_growing_keeps_the_old_content
    linked_twice("big.txt", "old content\n")
    _, status = write_under_a_size_limit(File.join(@dir, "big.txt"), on_limit: :die)

    assert status.signaled?, "the write was not interrupted: #{status.inspect}"
    assert File.read("big.txt").start_with?("old content\n"), "the old content was overwritten first"
  end

  def test_a_stopped_write_in_place_is_finished
    path = File.join(@dir, linked_twice("big.txt", "old\n"))
    content = "n" * 64_000_000
    writer = Thread.new { TLRuby::Tools::Files.write(path, content) }
    sleep 0.0005 while File.size(path) == 4 && writer.alive?
    writer.kill.join

    assert File.binread(path) == content, "the file was left part old and part new"
  end

  def test_describes_itself_as_pi_does
    tool = TLRuby::Tools::Write.new(cwd: @dir)

    assert_equal "write", tool.name
    assert_equal "Write content to a file. Creates the file if it doesn't exist, overwrites if it does. " \
                 "Automatically creates parent directories.", tool.description
    assert_equal %w[path content], tool.parameters.fetch("required")
    assert_equal File.join(@dir, "a.txt"), tool.changed_path({ "path" => "a.txt" })
  end
end

class LineDiffTimeTest < Minitest::Test
  include Timing

  def test_the_patch_of_900_scattered_changes_costs_at_most_250_ms
    root = File.dirname(__dir__, 2)
    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(root, "lib"),
                                     File.join(root, "test/support/line_diff_times.rb"))

    assert_predicate status, :success?, output
    hunks, took = JSON.parse(output.lines.last)
    assert_equal 900, hunks
    assert_time(timing("the patch of 900 changes in 250,000 lines", [took]).worst, :<=, 250)
  end

  # A large diff is computed for a second or so: the screen has to go on
  # meanwhile. With the time a thread is given by default, a loop that looks
  # every 5 ms has its turn some five times in half a second.
  def test_the_event_loop_has_its_turns_while_a_file_tool_computes
    turns = 0
    Sync do |task|
      beat = task.async do
        loop do
          sleep 0.005
          turns += 1
        end
      end
      TLRuby::Tools::Files.apart do
        over = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
        nil while Process.clock_gettime(Process::CLOCK_MONOTONIC) < over
      end
      beat.stop
    end

    assert_time(turns, :>=, 15, "turns of the loop in half a second of computing")
  end
end
