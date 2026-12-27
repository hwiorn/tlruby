# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/session/store"
require "tlruby/session/timers"
require "tlruby/tasks"

class SessionTimersTest < Minitest::Test
  Timers = TLRuby::Session::Timers
  Store = TLRuby::Session::Store
  Error = TLRuby::Session::Error

  def setup
    @store = Store.memory(cwd: Dir.pwd)
    @clock = Time.utc(2026)
    @timers = restore
  end

  def restore = Timers.new(@store, clock: -> { @clock })

  def test_atomic_claims_in_creation_order_with_one_wake_per_batch
    @timers.arm(1, 50, "late")
    first = @timers.arm(2, 10, "earlier")
    @timers.arm(3, 10, "twin")
    assert_equal 1.0, @timers.next_wait
    assert_raises(Error) { @timers.claim([first], automatic: true) }
    @clock += 100
    assert_equal [2, 3, 1], @timers.due.map(&:number)
    @timers.claim(@timers.due, automatic: true)
    assert_equal 1, restore.count
    assert_nil @timers.next_wait
    assert_equal :already_ended, @timers.cancel(1)
    assert_raises(Error) { @timers.claim([first], automatic: true) }
    assert_match(/interrupted|uncertain/i, restore.warning)
    assert_empty restore.pending
  end

  def test_rewind_and_copied_entries_do_not_resurrect_timers
    first = @timers.arm(1, 10, "original")
    before = @store.leaf_id
    assert_equal :cancelled, @timers.cancel(1)
    @store.move_to(before)
    assert_empty restore.pending
    @clock += 20
    assert_raises(Error) { @timers.claim([first], automatic: true) }
    other = Store.memory(cwd: Dir.pwd)
    other.append(@store.entries.first)
    assert_empty Timers.new(other).pending
  end

  def test_rewind_does_not_reuse_a_timer_number_from_an_inactive_branch
    owner = TLRuby::Tasks.new
    owner.attach(@store, mode: :screen)
    assert_equal 1, owner.schedule(100, "other branch")
    owner.close
    @store.move_to(nil)
    @store.record(TLRuby::LLM::UserMessage.new(content: "new branch"))
    owner.attach(@store, mode: :screen)
    assert_empty owner.snapshot
    assert_equal 2, owner.schedule(3, "current")
    assert_equal ["current"], restore.pending.map(&:task)
  ensure
    owner.close
  end

  def test_a_missing_or_damaged_store_cannot_arm_new_work
    Dir.mktmpdir do |folder|
      disk = Store.create(folder, cwd: Dir.pwd, warnings: $stderr)
      assert_raises(Error) { Timers.new(disk).arm(1, 1, "too early") }
    ensure
      disk.close
    end
    @timers.arm(1, 10, "original")
    @store.entries.first.fetch("data")["pid"] = 123
    damaged = restore
    assert_empty damaged.pending
    assert_match(/damaged/i, damaged.warning)
    assert_raises(Error) { damaged.arm(2, 1, "too late") }
  end

  def test_replay_requires_the_exact_persisted_types_and_a_real_utc_deadline
    @timers.arm(1, 10, "work")
    data = @store.entries.last.fetch("data")
    invalid = { "version" => 1.0, "sequence" => 1.0, "task" => "\u3000",
                "deadline" => "2026-02-31T10:00:00.000000000Z" }
    invalid.each do |key, value|
      before = data.fetch(key)
      data[key] = value
      damaged = restore
      assert_empty damaged.pending, key
      assert_match(/damaged/i, damaged.warning, key)
      data[key] = before
    end
  end

  def test_bad_tail_does_not_prevent_a_real_user_submission
    @timers.claim([], automatic: true)
    @timers.arm(1, 10, "do not restore")
    @store.entries.last.fetch("data")["sequence"] += 1
    damaged = restore
    assert_empty damaged.pending
    damaged.submitted
    assert_equal 0, damaged.count
    assert_raises(Error) { damaged.claim([], automatic: true) }
  end

  def test_equal_deadlines_keep_creation_order_independent_of_task_numbers
    @timers.arm(4, 10, "first")
    @timers.arm(2, 10, "second")
    @clock += 10
    assert_equal ["first", "second"], @timers.due.map(&:task)
    restored = restore
    restored.resume
    assert_equal ["first", "second"], restored.due.map(&:task)
  end

  def test_no_replay_on_restore_until_resume
    @timers.arm(1, 10, "saved")
    @store.append({ "type" => "compaction", "summary" => "short" })
    @clock += 20
    again = restore
    assert_empty again.due
    assert_nil again.next_wait
    assert_equal ["saved"], again.pending.map(&:task)
    again.resume
    assert_equal ["saved"], again.due.map(&:task)
    assert_equal :cancelled, again.cancel(1)
    assert_empty again.due
  end

  def test_only_a_user_submission_resets_the_durable_limit
    20.times { @timers.claim([], automatic: true) }
    again = restore
    assert_predicate again, :capped?
    assert_raises(Error) { again.claim([], automatic: true) }
    again.claim([], automatic: false)
    assert_equal 20, restore.count
    again.submitted
    assert_equal 0, restore.count
  end

  def test_on_disk_claim_rejects_failed_writes_and_restores_once
    Dir.mktmpdir do |folder|
      @store = Store.create(folder, cwd: Dir.pwd, warnings: $stderr)
      @store.record(TLRuby::LLM::UserMessage.new(content: "go"))
      timers = restore
      timers.arm(1, 1, "task")
      @clock += 2
      file = @store.path
      File.rename(file, "#{file}.saved")
      Dir.mkdir(file)
      begin
        assert_raises(Error) { timers.claim(timers.due, automatic: true) }
        assert_equal 0, timers.count
        assert_equal :waiting, timers.rows.first.state
      ensure
        Dir.rmdir(file)
        File.rename("#{file}.saved", file)
      end
      timers.claim(timers.due, automatic: true)
      @store.close
      @store = Store.open(file, cwd: Dir.pwd, warnings: $stderr)
      assert_equal 1, restore.count
      assert_empty restore.pending
    ensure
      @store.close
    end
  end
end
