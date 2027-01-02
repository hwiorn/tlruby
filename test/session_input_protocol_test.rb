# frozen_string_literal: true

require_relative "test_helper"

require "minitest/autorun"
require "tmpdir"
require "json"
require "tlruby/llm/message"
require "tlruby/session/entry"
require "tlruby/session/store"
require "tlruby/session/input_lock"
require "tlruby/tui/waiting"
require "tlruby/tui/app"

class SessionInputProtocolTest < Minitest::Test
  def test_duplicate_identical_inputs_get_distinct_queue_op_id_and_monotonic_seq
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-1")
      app = TLRuby::TUI::App.allocate
      app.instance_variable_set(:@session, store)

      ref1 = app.send(:record_queue_op, "enqueue", "1", origin: { "kind" => "human" })
      ref2 = app.send(:record_queue_op, "enqueue", "1", origin: { "kind" => "human" })
      ref3 = app.send(:record_queue_op, "enqueue", "cancel", origin: { "kind" => "human" })

      assert_equal [1, 2, 3], [ref1[1], ref2[1], ref3[1]]
      assert_equal 3, [ref1[0], ref2[0], ref3[0]].uniq.size
      refute_empty ref1[0]

      ops = store.entries.select { |entry| entry["type"] == "queue-operation" }
      assert_equal 3, ops.size
      assert_equal ref1[0], ops[0]["queueOpId"]
      assert_equal 1, ops[0]["queueSeq"]
      assert_equal ref2[0], ops[1]["queueOpId"]
      assert_equal 2, ops[1]["queueSeq"]
      assert_equal ref3[0], ops[2]["queueOpId"]
      assert_equal 3, ops[2]["queueSeq"]
      assert_equal "cancel", ops[2]["content"]
    end
  end

  def test_queue_seq_continues_monotonically_from_existing_session_entries
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-2")
      store.append(
        { "type" => "queue-operation", "operation" => "enqueue", "content" => "1",
          "queueOpId" => "existing-op", "queueSeq" => 7 },
        keep: false, sync: true
      )
      path = store.path
      store.close

      reloaded = TLRuby::Session::Store.open(path, cwd: dir, warnings: [])
      app = TLRuby::TUI::App.allocate
      app.instance_variable_set(:@session, reloaded)

      ref = app.send(:record_queue_op, "enqueue", "1", origin: { "kind" => "human" })
      assert_equal 8, ref[1]
      refute_equal "existing-op", ref[0]
    end
  end

  def test_user_message_carries_queue_op_id_and_seq_outside_wire_payload
    msg = TLRuby::LLM::UserMessage.new(
      content: [TLRuby::LLM::Text.new("1")],
      timestamp: 100,
      origin: { "kind" => "human" },
      prompt_source: "queued",
      queue_op_id: "op-abc",
      queue_seq: 4
    )
    entry = TLRuby::Session::Entry.message(msg)
    assert_equal "op-abc", entry["queueOpId"]
    assert_equal 4, entry["queueSeq"]
    refute entry["message"].key?(:queueOpId), "wire payload must not include queueOpId"
    refute entry["message"].key?(:queueSeq), "wire payload must not include queueSeq"

    unattributed = TLRuby::LLM::UserMessage.new(content: [TLRuby::LLM::Text.new("forged")], timestamp: 101)
    unattributed_entry = TLRuby::Session::Entry.message(unattributed)
    refute unattributed_entry.key?("origin")
    refute unattributed_entry.key?("queueOpId")
    refute unattributed_entry.key?("queueSeq")
  end

  def test_waiting_steer_forwards_queue_occurrence_and_tracks_dequeue_refs
    steered = []
    fake_agent = Object.new
    fake_agent.define_singleton_method(:steer) { |msg| steered << msg }
    fake_agent.define_singleton_method(:unqueue) { steered.slice!(0, steered.size) || [] }

    waiting = TLRuby::TUI::Waiting.new
    waiting.steer(fake_agent, [TLRuby::LLM::Text.new("1")], "1",
                  origin: { "kind" => "human" }, prompt_source: "queued",
                  queue_op_id: "op-1", queue_seq: 1)
    waiting.follow("cancel", queue_op_id: "op-2", queue_seq: 2)

    assert_equal "op-1", steered[0].queue_op_id
    assert_equal 1, steered[0].queue_seq

    taken, refs = waiting.take_queued_with_refs(fake_agent)
    assert_equal 2, taken.size
    assert_equal [["op-1", 1], ["op-2", 2]], refs
  end

  def test_input_lock_serializes_and_fails_closed_on_timeout_and_session_mismatch
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      session_path = File.join(dir, "session.jsonl")
      File.write(session_path, "")

      # Happy path + re-entrant acquisition on same thread
      entered = false
      TLRuby::Session::InputLock.with_lock(session_path, expected_session_id: "s1", current_session_id: "s1") do
        TLRuby::Session::InputLock.with_lock(session_path, expected_session_id: "s1", current_session_id: "s1") do
          entered = true
        end
      end
      assert entered

      # Stale / forked session mismatch fails closed
      err = assert_raises(TLRuby::Session::Error) do
        TLRuby::Session::InputLock.with_lock(session_path, expected_session_id: "s1", current_session_id: "s2-forked") {}
      end
      assert_match(/session.*mismatch/i, err.message)

      # Timeout fails closed when another process/fd holds LOCK_EX
      holder = File.open(TLRuby::Session::InputLock.lock_path(session_path), File::RDWR | File::CREAT, 0o600)
      holder.flock(File::LOCK_EX)
      begin
        timeout_err = assert_raises(TLRuby::Session::Error) do
          TLRuby::Session::InputLock.with_lock(session_path, timeout: 0.05) {}
        end
        assert_match(/lock.*timeout/i, timeout_err.message)
      ensure
        holder.flock(File::LOCK_UN)
        holder.close
      end
    end
  end

  def test_record_queue_op_fails_closed_when_input_lock_is_held
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-lock")
      store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "preview", timestamp: 1)),
                   sync: true)

      lock_path = TLRuby::Session::InputLock.lock_path(store.path)
      holder = File.open(lock_path, File::RDWR | File::CREAT, 0o600)
      holder.flock(File::LOCK_EX)
      begin
        app = TLRuby::TUI::App.allocate
        app.instance_variable_set(:@session, store)
        app.instance_variable_set(:@input_lock_timeout, 0.05)

        assert_raises(TLRuby::Session::Error) do
          app.send(:record_queue_op, "enqueue", "cancel", origin: { "kind" => "human" })
        end
        assert_empty store.entries.select { |entry| entry["type"] == "queue-operation" }
      ensure
        holder.flock(File::LOCK_UN)
        holder.close
      end
    end
  end

  def test_input_lock_rejects_symlink_hardlink_loose_perms_and_inode_swap
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      session_path = File.join(dir, "session.jsonl")
      File.write(session_path, "")
      lock_path = TLRuby::Session::InputLock.lock_path(session_path)

      # Symlink rejected
      target = File.join(dir, "target.lock")
      File.write(target, "")
      File.chmod(0o600, target)
      File.symlink(target, lock_path)
      err = assert_raises(TLRuby::Session::Error) do
        TLRuby::Session::InputLock.with_lock(session_path) {}
      end
      assert_match(/symlink|unavailable|too many levels/i, err.message)
      File.unlink(lock_path)

      # Hardlink (nlink > 1) rejected
      File.write(lock_path, "")
      File.chmod(0o600, lock_path)
      hardlink = File.join(dir, "hardlink.lock")
      File.link(lock_path, hardlink)
      err = assert_raises(TLRuby::Session::Error) do
        TLRuby::Session::InputLock.with_lock(session_path) {}
      end
      assert_match(/hardlink/i, err.message)
      File.unlink(hardlink)

      # Loose permissions rejected
      File.chmod(0o644, lock_path)
      err = assert_raises(TLRuby::Session::Error) do
        TLRuby::Session::InputLock.with_lock(session_path) {}
      end
      assert_match(/permissive/i, err.message)
      File.chmod(0o600, lock_path)

      # Inode replacement while lock is held rejected
      replacement = File.join(dir, "replacement.lock")
      File.write(replacement, "")
      File.chmod(0o600, replacement)
      err = assert_raises(TLRuby::Session::Error) do
        TLRuby::Session::InputLock.with_lock(session_path) do
          File.rename(replacement, lock_path)
        end
      end
      assert_match(/inode replaced/i, err.message)
    end
  end

  def test_idle_send_off_propagates_queue_op_id_and_seq_to_user_message
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-idle")
      captured = nil
      fake_agent = Object.new
      fake_agent.define_singleton_method(:run) do |prompts, **_kwargs|
        captured = prompts.first
      end

      app = TLRuby::TUI::App.allocate
      app.instance_variable_set(:@session, store)
      app.instance_variable_set(:@agent, fake_agent)
      app.instance_variable_set(:@human_prompts, {})
      app.instance_variable_set(:@queue_op_refs, {})
      app.instance_variable_set(:@running, false)
      app.instance_variable_set(:@waiting, TLRuby::TUI::Waiting.new)
      app.instance_variable_set(:@history, Object.new.tap { |h| h.define_singleton_method(:add) { |_t| } })
      fake_view = Object.new.tap { |v| v.define_singleton_method(:bottom) {} }
      app.instance_variable_set(:@transcript, Object.new.tap do |t|
        t.define_singleton_method(:view) { fake_view }
        t.define_singleton_method(:said) { |*_a, **_k| }
      end)
      app.define_singleton_method(:sendable?) { |**_k| true }
      app.define_singleton_method(:changed) { |**_k| }
      app.define_singleton_method(:content_of) { |text| [TLRuby::LLM::Text.new(text)] }
      app.define_singleton_method(:words) { |parts| parts.map(&:text).join }
      app.define_singleton_method(:ask_executables) { |&block| block.call }
      app.define_singleton_method(:hooked_content) { |content, _kind| content }
      app.define_singleton_method(:breathe) {}
      app.define_singleton_method(:receive) { |_ev| }
      app.define_singleton_method(:attempt) { |**_k, &block| block&.call }
      app.define_singleton_method(:start) do |contents|
        content = contents.first
        human_source = @human_prompts.delete(content.object_id)
        op_ref = @queue_op_refs.delete(content.object_id)
        TLRuby::Modes::Print.ask(@agent, @session, content,
                                 origin: (human_source ? { "kind" => "human" } : { "kind" => "program" }),
                                 prompt_source: human_source,
                                 queue_op_id: op_ref&.first,
                                 queue_seq: op_ref&.last)
      end

      app.send(:send_off, "1")
      ops = store.entries.select { |entry| entry["type"] == "queue-operation" }
      assert_equal 1, ops.size
      refute_nil captured
      assert_equal ops[0]["queueOpId"], captured.queue_op_id
      assert_equal ops[0]["queueSeq"], captured.queue_seq
      assert_equal({ "kind" => "human" }, captured.origin)
      assert_equal "typed", captured.prompt_source
    end
  end

  def test_duplicate_text_leading_input_and_cancellation_preserve_exact_occurrences
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-dup")
      waiting = TLRuby::TUI::Waiting.new
      fake_agent = Object.new
      steered = []
      fake_agent.define_singleton_method(:steer) { |msg| steered << msg }
      fake_agent.define_singleton_method(:unqueue) { steered.slice!(0, steered.size) || [] }

      app = TLRuby::TUI::App.allocate
      app.instance_variable_set(:@session, store)
      app.instance_variable_set(:@agent, fake_agent)
      app.instance_variable_set(:@waiting, waiting)
      app.define_singleton_method(:words) { |parts| parts.map(&:text).join }
      app.define_singleton_method(:give_back) { |_items| }

      # Leading "1", duplicate "1", then pending cancellation "cancel"
      op1, seq1 = app.send(:record_queue_op, "enqueue", "1", origin: { "kind" => "human" })
      waiting.follow("1", queue_op_id: op1, queue_seq: seq1)

      op2, seq2 = app.send(:record_queue_op, "enqueue", "1", origin: { "kind" => "human" })
      waiting.follow("1", queue_op_id: op2, queue_seq: seq2)

      op3, seq3 = app.send(:record_queue_op, "enqueue", "cancel", origin: { "kind" => "human" })
      waiting.follow("cancel", queue_op_id: op3, queue_seq: seq3)

      app.send(:dequeue)

      ops = store.entries.select { |entry| entry["type"] == "queue-operation" }
      enqueues = ops.select { |entry| entry["operation"] == "enqueue" }
      dequeues = ops.select { |entry| entry["operation"] == "dequeue" }
      assert_equal [[op1, seq1], [op2, seq2], [op3, seq3]], enqueues.map { |e| [e["queueOpId"], e["queueSeq"]] }
      assert_equal [[op1, seq1], [op2, seq2], [op3, seq3]], dequeues.map { |e| [e["queueOpId"], e["queueSeq"]] }
    end
  end

  def test_append_sync_propagates_fdatasync_error_and_isolates_per_path
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      failing = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-io-fail")
      healthy = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-io-ok")
      failing_path = failing.path

      # Trigger fdatasync failure only for failing_path
      File.prepend(Module.new do
        define_method(:fdatasync) do
          raise Errno::EIO, "simulated disk error" if path == failing_path

          super()
        end
      end)

      err = assert_raises(TLRuby::Session::Error) do
        failing.append(
          { "type" => "queue-operation", "operation" => "enqueue", "content" => "cancel",
            "queueOpId" => "op-io", "queueSeq" => 1 },
          keep: false, sync: true
        )
      end
      assert_match(/simulated disk error|cannot save/i, err.message)
      assert_empty failing.entries.select { |e| e["type"] == "queue-operation" },
                   "keep: false must roll back entry when fdatasync fails"

      # Healthy session path must NOT be poisoned by failing_path's sync error
      healthy.append(
        { "type" => "queue-operation", "operation" => "enqueue", "content" => "ok",
          "queueOpId" => "op-ok", "queueSeq" => 1 },
        keep: false, sync: true
      )
      assert_equal 1, healthy.entries.count { |e| e["type"] == "queue-operation" }
    end
  end

  def test_input_lock_with_locks_orders_canonically_without_deadlock
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      path_a = File.join(dir, "a.jsonl")
      path_b = File.join(dir, "b.jsonl")
      File.write(path_a, "")
      File.write(path_b, "")

      results = Queue.new
      t1 = Thread.new do
        10.times do
          TLRuby::Session::InputLock.with_locks([path_b, path_a], timeout: 2.0) { sleep 0.002 }
        end
        results << :t1_ok
      end
      t2 = Thread.new do
        10.times do
          TLRuby::Session::InputLock.with_locks([path_a, path_b], timeout: 2.0) { sleep 0.002 }
        end
        results << :t2_ok
      end

      t1.join(5)
      t2.join(5)
      assert_equal %i[t1_ok t2_ok], [results.pop, results.pop].sort
    end
  end

  def test_record_queue_op_fails_closed_if_session_switches_while_waiting_for_lock
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      old_store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-old")
      new_store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-new")
      old_store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "preview", timestamp: 1)),
                       sync: true)

      lock_path = TLRuby::Session::InputLock.lock_path(old_store.path)
      holder = File.open(lock_path, File::RDWR | File::CREAT, 0o600)
      holder.flock(File::LOCK_EX)

      app = TLRuby::TUI::App.allocate
      app.instance_variable_set(:@session, old_store)
      app.instance_variable_set(:@input_lock_timeout, 2.0)

      swap_thread = Thread.new do
        sleep 0.05
        # Simulate fork/resume replacing @session while record_queue_op waits for the lock
        app.instance_variable_set(:@session, new_store)
        holder.flock(File::LOCK_UN)
        holder.close
      end

      err = assert_raises(TLRuby::Session::Error) do
        app.send(:record_queue_op, "enqueue", "cancel", origin: { "kind" => "human" })
      end
      swap_thread.join(2)
      assert_match(/session mismatch/i, err.message)
      assert_empty old_store.entries.select { |e| e["type"] == "queue-operation" }
      assert_empty new_store.entries.select { |e| e["type"] == "queue-operation" }
    end
  end

  def test_go_to_session_serializes_switch_with_input_lock
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      old_store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-switch-old")
      new_store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-switch-new")
      old_store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "p1", timestamp: 1)),
                       sync: true)
      new_store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "p2", timestamp: 2)),
                       sync: true)

      lock_path = TLRuby::Session::InputLock.lock_path(new_store.path)
      holder = File.open(lock_path, File::RDWR | File::CREAT, 0o600)
      holder.flock(File::LOCK_EX)
      begin
        switched = false
        fake_live = Object.new
        fake_live.define_singleton_method(:switch) { |_s| switched = true; [new_store, nil, Object.new] }
        fake_transcript = Object.new
        fake_transcript.define_singleton_method(:mark) { 0 }
        fake_transcript.define_singleton_method(:since) { |_m| [] }

        app = TLRuby::TUI::App.allocate
        app.instance_variable_set(:@live, fake_live)
        app.instance_variable_set(:@session, old_store)
        app.instance_variable_set(:@transcript, fake_transcript)
        app.instance_variable_set(:@input_lock_timeout, 0.05)
        app.define_singleton_method(:of_another_folder?) { |_s| false }
        app.define_singleton_method(:leave_run) {}
        app.define_singleton_method(:tell_leaving) { |_r, _p| }
        app.define_singleton_method(:take_up_session) { |_s, _a, _k| }
        app.define_singleton_method(:tell_arrived) { |_r, _p, session: nil| }

        assert_raises(TLRuby::Session::Error) do
          app.send(:go_to_session, "fork") { new_store }
        end
        refute switched, "go_to_session must not switch session while target .input.lock is held"
      ensure
        holder.flock(File::LOCK_UN)
        holder.close
      end
    end
  end

  def test_store_flush_propagates_background_fdatasync_error
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-flush-fail")
      store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "hello", timestamp: 1)),
                   sync: true)
      target = store.path

      File.prepend(Module.new do
        define_method(:fdatasync) do
          raise Errno::EIO, "flush disk error" if path == target

          super()
        end
      end)

      store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "later", timestamp: 2)),
                   sync: false)

      err = assert_raises(TLRuby::Session::Error) { store.flush }
      assert_match(/flush disk error|cannot save/i, err.message)
    end
  end

  def test_waiting_sent_steering_does_not_drift_later_dequeue_refs
    steered = []
    fake_agent = Object.new
    fake_agent.define_singleton_method(:steer) { |msg| steered << msg }
    fake_agent.define_singleton_method(:unqueue) { steered.slice!(0, steered.size) || [] }

    waiting = TLRuby::TUI::Waiting.new
    first = [TLRuby::LLM::Text.new("first")]
    second = [TLRuby::LLM::Text.new("second")]
    waiting.steer(fake_agent, first, "first", origin: { "kind" => "human" }, prompt_source: "queued",
                  queue_op_id: "op-1", queue_seq: 1)
    waiting.steer(fake_agent, second, "second", origin: { "kind" => "human" }, prompt_source: "queued",
                  queue_op_id: "op-2", queue_seq: 2)
    waiting.follow("third", queue_op_id: "op-3", queue_seq: 3)

    # First steering item is delivered and removed
    steered.shift
    assert_equal true, waiting.sent(first)

    taken, refs = waiting.take_queued_with_refs(fake_agent)
    assert_equal 2, taken.size
    assert_equal [["op-2", 2], ["op-3", 3]], refs
  end

  def test_waiting_requeue_preserves_queue_op_id_and_seq
    steered = []
    fake_agent = Object.new
    fake_agent.define_singleton_method(:steer) { |msg| steered << msg }
    fake_agent.define_singleton_method(:unqueue) { steered.slice!(0, steered.size) || [] }

    waiting = TLRuby::TUI::Waiting.new
    content = [TLRuby::LLM::Text.new("1")]
    waiting.steer(fake_agent, content, "1", origin: { "kind" => "human" }, prompt_source: "queued",
                  queue_op_id: "op-requeue", queue_seq: 9)
    waiting.requeue(fake_agent)

    assert_equal ["op-requeue", 9], waiting.take_lined_ref(waiting.next_lined)
  end

  def test_input_lock_reentrant_detects_inode_swap
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      session_path = File.join(dir, "session.jsonl")
      File.write(session_path, "")
      lock_path = TLRuby::Session::InputLock.lock_path(session_path)
      replacement = File.join(dir, "replacement.lock")
      File.write(replacement, "")
      File.chmod(0o600, replacement)

      err = assert_raises(TLRuby::Session::Error) do
        TLRuby::Session::InputLock.with_lock(session_path) do
          File.rename(replacement, lock_path)
          TLRuby::Session::InputLock.with_lock(session_path) {}
        end
      end
      assert_match(/inode replaced/i, err.message)
    end
  end

  def test_sync_thread_death_fails_closed_on_wait_for_sync
    Dir.mktmpdir("tlruby-input-proto") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "sess-dead-sync")
      path = store.path
      dead = Thread.new {}
      dead.join
      store.instance_variable_set(:@sync_thread, dead)
      store.instance_variable_set(:@sync_files, { path => false })

      err = assert_raises(TLRuby::Session::Error) do
        store.send(:wait_for_sync, path: path, raise_on_error: true)
      end
      assert_match(/sync thread stopped/i, err.message)
    end
  end
end
