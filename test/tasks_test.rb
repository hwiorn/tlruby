# frozen_string_literal: true

require "test_helper"
require "tlruby/tasks"
require "tlruby/session/store"
require "tlruby/tools/bash"
require "tlruby/tools/sandbox"

class TaskOwnershipTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("tlruby-owner")
    @tasks = TLRuby::Tasks.new
    @store = TLRuby::Session::Store.memory(cwd: @dir)
    @tasks.attach(@store, mode: :screen)
  end

  def teardown
    @tasks.close
    @store.close
    FileUtils.remove_entry(@dir)
  end

  def test_a_real_message_restarts_the_deadline_wait_after_wakes_were_blocked
    @tasks.schedule(300, "pending")
    @tasks.wait # Drain the existing attach and arm notification.
    @tasks.block_wakes
    waiter = Thread.new { @tasks.wait }
    @tasks.user_submitted
    assert waiter.join(1), "a blocked reactor must recheck the future deadline on submission"
    refute @tasks.pending?
    assert @tasks.busy?
  ensure
    @tasks.changed
    waiter&.join
  end

  def test_shutdown_during_launch_returns_abort_only_to_the_caller
    job = @tasks.reserve("starting", "not run", @dir, @dir, true)
    output = TLRuby::Tools::OutputAccumulator.new(dir: @dir, prefix: "scratch")
    waiting = Thread::Queue.new
    abort_launch = Thread::Queue.new
    signal = Object.new
    signal.define_singleton_method(:aborted?) do
      waiting.push(true)
      abort_launch.pop(timeout: 5)
      true
    end
    job.define_singleton_method(:cancel) do
      super().tap { abort_launch.push(true) }
    end
    caller_thread = Thread.new do
      job.follow(["/bin/false"], {}, 10.0, output, signal) { |_| }
    rescue RuntimeError => error
      error.message
    end
    assert waiting.pop(timeout: 5)
    @tasks.close
    assert_equal "Command aborted", caller_thread.value
    assert_empty @tasks.snapshot
    assert_empty Dir.children(@dir)
  ensure
    abort_launch&.push(true)
    caller_thread&.join
  end

  def test_setup_failure_after_wrapper_exec_cannot_publish_a_task
    return unless RUBY_PLATFORM.include?("linux")

    wrapper = TLRuby::Tools::Sandbox.new(cwd: @dir)
    assert wrapper.available?
    def wrapper.wrap(argv)
      super.tap { |args| args[3] = File.join(@cwd, "absent") }
    end
    tool = TLRuby::Tools::Bash.new(cwd: @dir, tmp_dir: @dir, sandbox: wrapper)
    assert_raises(SystemCallError) do
      tool.execute({ "command" => "echo ran > ran", "background" => true }, signal: nil, tasks: @tasks)
    end
    assert_empty @tasks.snapshot
    refute @tasks.busy?
    assert_empty Dir.children(@dir)
  ensure
    tool&.close
  end

  def test_promotion_keeps_one_private_copy_of_a_large_prefix
    tool = TLRuby::Tools::Bash.new(cwd: @dir, tmp_dir: @dir, sandbox: TLRuby::Tools::Sandbox.new(cwd: @dir))
    command = "echo started >> launches; head -c 98304 /dev/zero | tr '\\0' a; sleep 1"
    result = tool.execute({ "command" => command, "timeout" => 0.5 }, signal: nil, tasks: @tasks, call_id: "big")
    assert_match(/Task #1/, result.content.first.text)
    @tasks.wait until @tasks.pending?
    row = @tasks.snapshot.fetch(0)
    assert_equal "a" * 98_304, File.binread(row.path)
    assert_equal ["started"], File.readlines(File.join(@dir, "launches"), chomp: true)
    assert_equal ["launches", File.basename(row.path)], Dir.children(@dir).sort
    assert @tasks.busy?, "a completion racing the print host’s idle check must keep it alive"
    assert_equal 1, @tasks.claim(automatic: true) { |_| }.size
    assert_empty @tasks.claim(automatic: true) { |_| }
    refute @tasks.busy?
  ensure
    tool&.close
  end

  def test_promotion_transfers_the_same_open_file_and_mask_stream
    mask = TLRuby::KeyMask.new
    mask.add("masked-fake-token")
    output = TLRuby::Tools::OutputAccumulator.new(dir: @dir, prefix: "scratch", mask: mask)
    output.append("a" * 98_304 + "masked-fake-")
    first = File.stat(output.path)
    log = TLRuby::Tasks::Log.new(@dir)
    log.adopt(output)
    assert_nil output.path
    assert_equal first.ino, File.stat(log.path).ino
    log.append("token")
    log.finish
    assert_equal ["aa[redacted]", 98_314], log.page(-12, 12)
    refute_includes File.binread(log.path), "masked-fake-token"
  ensure
    log&.close
    output&.discard
  end

  def test_an_alias_of_the_foreground_spill_blocks_publication
    output = TLRuby::Tools::OutputAccumulator.new(dir: @dir, prefix: "scratch")
    output.append("a" * 98_304)
    File.link(output.path, File.join(@dir, "alias"))
    log = TLRuby::Tasks::Log.new(@dir)
    assert_raises(IOError) { log.adopt(output) }
    assert_nil log.path
  ensure
    log&.close
    output&.discard
  end

  def test_only_the_visible_foreground_call_can_be_promoted
    @tasks.reserve("first", "a", @dir, @dir, false)
    @tasks.reserve("second", "b", @dir, @dir, false)
    refute @tasks.promote("not running")
    assert @tasks.promote("first")
    refute @tasks.promote("first")
    assert @tasks.promote("second")
  end

  def test_a_real_exit_126_is_not_mistaken_for_a_failed_launch
    tool = TLRuby::Tools::Bash.new(cwd: @dir, tmp_dir: @dir, sandbox: TLRuby::Tools::Sandbox.new(cwd: @dir))
    result = tool.execute({ "command" => "exit 126", "background" => true }, signal: nil, tasks: @tasks)
    assert_match(/Task #1/, result.content.first.text)
    @tasks.wait until @tasks.pending?
    row = @tasks.snapshot.fetch(0)
    assert_equal 126, row.code
    assert_equal ["", 0], @tasks.page(row.key, 0, 100)
    File.rename(row.path, File.join(@dir, "first"))
    File.write(row.path, "replacement", perm: 0o600)
    assert_nil @tasks.page(row.key, 0, 100)
    File.unlink(row.path)
    File.symlink(File.join(@dir, "first"), row.path)
    assert_nil @tasks.page(row.key, 0, 100)
    @tasks.close
    assert_equal :stale, @tasks.cancel(row.key)
    assert_nil @tasks.page(row.key, 0, 100)
  ensure
    tool&.close
  end
end
