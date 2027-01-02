# frozen_string_literal: true

require_relative "test_helper"

require "minitest/autorun"
require "tmpdir"
require "tlruby/agent/children"
require "tlruby/session/store"

class EventLoopIOTest < Minitest::Test
  def test_store_append_writes_immediately_and_syncs_in_background
    Dir.mktmpdir do |dir|
      sync_threads = []
      sync_mutex = Mutex.new
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: StringIO.new)

      # Intercept fdatasync only on background sync call path by stubbing schedule target behavior
      caller_thread = Thread.current
      original_run = store.method(:run_sync_file)
      store.define_singleton_method(:run_sync_file) do |path, with_folder|
        sync_mutex.synchronize { sync_threads << Thread.current }
        original_run.call(path, with_folder)
      end

      store.record(TLRuby::LLM::UserMessage.new(content: "hello", timestamp: 1))
      path = store.path
      refute_nil path
      assert_includes File.read(path), "hello", "record must be readable immediately after append"

      store.record(TLRuby::LLM::AssistantMessage.new(model: "m", content: [TLRuby::LLM::Text.new("world")]))
      store.flush
      store.close

      assert_includes File.read(path), "world"
      refute_empty sync_threads, "background sync should run at least once"
      sync_threads.each do |t|
        refute_equal caller_thread, t, "fdatasync must not run on the caller/event-loop thread"
      end
    end
  end

  def test_children_journal_entries_caches_and_tracks_new_writes
    Dir.mktmpdir do |dir|
      budget = TLRuby::Agent::Budget.new(max_active: 2, max_depth: 2, max_submissions: 10)
      children = TLRuby::Agent::Children.new(budget: budget, root_dir: dir)

      children.journal_entry(
        ticket_id: "sess-g1-t1-c0",
        parent_session_id: "sess",
        generation: 1,
        assignment: "test task",
        state: :queued,
        effective_model: "test/model"
      )

      reads = 0
      original = TLRuby::Agent::Children.method(:open_child_journal)
      TLRuby::Agent::Children.define_singleton_method(:open_child_journal) do |**kwargs|
        reads += 1
        original.call(**kwargs)
      end
      begin
        first = children.journal_entries("sess-g1-t1-c0")
        assert_equal 1, first.size
        assert_equal "queued", first.last["state"]
        assert_equal 1, reads

        second = children.journal_entries("sess-g1-t1-c0")
        assert_equal 1, second.size
        assert_equal 1, reads, "second call should hit cache instead of disk"

        children.journal_entry(
          ticket_id: "sess-g1-t1-c0",
          parent_session_id: "sess",
          generation: 1,
          assignment: "test task",
          state: :running,
          effective_model: "test/model",
          in_flight_command: "rspec"
        )

        third = children.journal_entries("sess-g1-t1-c0")
        assert_equal 2, third.size
        assert_equal "running", third.last["state"]
        assert_equal "rspec", third.last["inFlightCommand"]
        assert_equal 1, reads, "new writes should update cache without re-reading disk"
      ensure
        TLRuby::Agent::Children.define_singleton_method(:open_child_journal, original)
      end
    end
  end

  def test_open_child_journal_rejects_symlinks_and_missing
    Dir.mktmpdir do |dir|
      children_dir = File.join(dir, "children")
      FileUtils.mkdir_p(children_dir)

      target = File.join(dir, "outside.jsonl")
      File.write(target, "{\"state\":\"running\"}\n")
      link = File.join(children_dir, "sym.jsonl")
      File.symlink(target, link)

      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir, ticket_id: "sym")
      end

      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir, ticket_id: "missing")
      end

      dir2 = File.join(dir, "root2")
      FileUtils.mkdir_p(dir2)
      File.symlink(children_dir, File.join(dir2, "children"))
      assert_raises(TLRuby::Agent::Children::UntrustedSession) do
        TLRuby::Agent::Children.open_child_journal(root_dir: dir2, ticket_id: "sym")
      end
    end
  end
end
