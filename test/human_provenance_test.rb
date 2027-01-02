# frozen_string_literal: true

require_relative "test_helper"

require "minitest/autorun"
require "tmpdir"
require "tlruby"
require "tlruby/agent/loop"
require "tlruby/llm/message"
require "tlruby/session/entry"
require "tlruby/session/store"
require "tlruby/tui/waiting"
require "tlruby/tui/app"

class HumanProvenanceTest < Minitest::Test
  def test_user_message_records_origin_only_when_explicitly_human
    typed = TLRuby::LLM::UserMessage.new(
      content: [TLRuby::LLM::Text.new("1")],
      timestamp: 123,
      origin: { "kind" => "human" },
      prompt_source: "typed"
    )
    entry = TLRuby::Session::Entry.message(typed)
    assert_equal({ "kind" => "human" }, entry["origin"])
    assert_equal "typed", entry["promptSource"]
    refute entry["message"].key?(:origin), "wire message payload must not include origin"
    refute entry["message"].key?(:promptSource), "wire message payload must not include promptSource"

    program = TLRuby::LLM::UserMessage.new(
      content: [TLRuby::LLM::Text.new("Continue goal")],
      timestamp: 124,
      origin: { "kind" => "program" }
    )
    program_entry = TLRuby::Session::Entry.message(program)
    assert_equal({ "kind" => "program" }, program_entry["origin"])
    refute program_entry.key?("promptSource")

    unattributed = TLRuby::LLM::UserMessage.new(
      content: [TLRuby::LLM::Text.new("Legacy or shell")],
      timestamp: 125
    )
    unattributed_entry = TLRuby::Session::Entry.message(unattributed)
    refute unattributed_entry.key?("origin"), "non-human messages must not claim human origin"
    refute unattributed_entry.key?("promptSource")

    queued = TLRuby::LLM::UserMessage.new(
      content: [TLRuby::LLM::Text.new("1")],
      timestamp: 126,
      origin: { "kind" => "human" },
      prompt_source: "queued"
    )
    queued_entry = TLRuby::Session::Entry.message(queued)
    assert_equal({ "kind" => "human" }, queued_entry["origin"])
    assert_equal "queued", queued_entry["promptSource"]
  end

  def test_waiting_steer_forwards_origin_and_prompt_source
    steered = []
    fake_agent = TLRuby::Agent::Loop.allocate
    fake_agent.define_singleton_method(:steer) { |msg| steered << msg }

    waiting = TLRuby::TUI::Waiting.new
    content = [TLRuby::LLM::Text.new("cancel")]
    waiting.steer(fake_agent, content, "cancel", origin: { "kind" => "human" }, prompt_source: "queued")
    waiting.steer(fake_agent, [TLRuby::LLM::Text.new("plain")], "plain")

    assert_equal 2, steered.size
    assert_equal({ "kind" => "human" }, steered[0].origin)
    assert_equal "queued", steered[0].prompt_source
    assert_nil steered[1].origin
    assert_nil steered[1].prompt_source
  end

  def test_record_queue_op_writes_enqueue_and_dequeue_with_origin
    Dir.mktmpdir("tlruby-provenance") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: StringIO.new)
      app = TLRuby::TUI::App.allocate
      app.instance_variable_set(:@session, store)
      app.instance_variable_set(:@retries, 0)

      app.send(:record_queue_op, "enqueue", "1", origin: { "kind" => "human" })
      app.send(:record_queue_op, "dequeue", [TLRuby::LLM::Text.new("1")])
      app.send(:record_queue_op, "enqueue", "")

      ops = store.entries.select { |entry| entry["type"] == "queue-operation" }
      assert_equal 2, ops.size
      assert_equal "enqueue", ops[0]["operation"]
      assert_equal "1", ops[0]["content"]
      assert_equal({ "kind" => "human" }, ops[0]["origin"])
      assert_equal "dequeue", ops[1]["operation"]
      assert_equal "1", ops[1]["content"]
      refute ops[1].key?("origin")
    end
  end

  def test_branch_and_move_to_exclude_abandoned_branch_records
    Dir.mktmpdir("tlruby-provenance") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: StringIO.new)
      first = store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "preview", timestamp: 1))).first
      abandoned = store.append(TLRuby::Session::Entry.message(TLRuby::LLM::AssistantMessage.new(model: "test-model", content: [TLRuby::LLM::Text.new("old reply")]))).first

      store.move_to(first["id"])
      kept = store.append(TLRuby::Session::Entry.message(TLRuby::LLM::AssistantMessage.new(model: "test-model", content: [TLRuby::LLM::Text.new("new reply")]))).first

      branch_ids = store.branch.map { |entry| entry["id"] }
      assert_includes branch_ids, first["id"]
      assert_includes branch_ids, kept["id"]
      refute_includes branch_ids, abandoned["id"]
    end
  end

  def test_omit_failed_reply_emits_context_edit_targeting_assistant_id
    Dir.mktmpdir("tlruby-provenance") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: StringIO.new)
      store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "preview", timestamp: 1)))
      failed = store.append(TLRuby::Session::Entry.message(TLRuby::LLM::AssistantMessage.new(model: "test-model", content: [TLRuby::LLM::Text.new("partial")]))).first

      store.omit_failed_reply

      edit = store.entries.find { |entry| entry["type"] == "context_edit" }
      refute_nil edit
      assert_equal failed["id"], edit["targetId"]
      assert_nil edit["replacement"]
    end
  end

  def test_append_sync_persists_queue_operation_before_first_message
    Dir.mktmpdir("tlruby-provenance") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: StringIO.new)
      refute_nil store.path
      refute File.exist?(store.path)

      store.append({ "type" => "queue-operation", "operation" => "enqueue", "content" => "cancel", "origin" => { "kind" => "human" } },
                   keep: false, sync: true)

      assert File.exist?(store.path), "sync queue-operation must create session file even before first message"
      lines = File.readlines(store.path, chomp: true).map { |line| JSON.parse(line) }
      assert_equal "session", lines.first["type"]
      assert_equal "queue-operation", lines.last["type"]
      assert_equal "enqueue", lines.last["operation"]
      assert_equal "cancel", lines.last["content"]
      assert_equal({ "kind" => "human" }, lines.last["origin"])
    end
  end

  def test_record_queue_op_uses_keep_false_and_sync_true
    calls = []
    fake_session = Object.new
    fake_session.define_singleton_method(:append) do |entry, keep:, sync:|
      calls << { entry: entry, keep: keep, sync: sync }
    end

    app = TLRuby::TUI::App.allocate
    app.instance_variable_set(:@session, fake_session)
    app.send(:record_queue_op, "enqueue", "cancel", origin: { "kind" => "human" })

    assert_equal 1, calls.size
    assert_equal false, calls[0][:keep]
    assert_equal true, calls[0][:sync]
    assert_equal "enqueue", calls[0][:entry]["operation"]
    assert_equal({ "kind" => "human" }, calls[0][:entry]["origin"])
  end

  def test_send_off_fails_closed_and_rolls_back_on_session_error
    failing_session = Object.new
    failing_session.define_singleton_method(:append) { |*_args, **_kwargs| raise TLRuby::Session::Error, "disk full" }

    # Idle path: must not call start, must clear @human_prompts and @echoed_user
    idle_started = false
    fake_history = Object.new.tap { |h| h.define_singleton_method(:add) { |_t| } }
    fake_view = Object.new.tap { |v| v.define_singleton_method(:bottom) {} }
    fake_transcript = Object.new.tap do |t|
      t.define_singleton_method(:view) { fake_view }
      t.define_singleton_method(:said) { |*_args, **_kwargs| }
    end

    idle_app = TLRuby::TUI::App.allocate
    idle_app.instance_variable_set(:@session, failing_session)
    idle_app.instance_variable_set(:@agent, Object.new)
    idle_app.instance_variable_set(:@history, fake_history)
    idle_app.instance_variable_set(:@running, false)
    idle_app.instance_variable_set(:@human_prompts, {})
    idle_app.instance_variable_set(:@echoed_user, "cancel")
    idle_app.instance_variable_set(:@transcript, fake_transcript)
    idle_app.define_singleton_method(:sendable?) { |**_kwargs| true }
    idle_app.define_singleton_method(:changed) { |**_kwargs| }
    idle_app.define_singleton_method(:content_of) { |text| [TLRuby::LLM::Text.new(text)] }
    idle_app.define_singleton_method(:words) { |parts| parts.map(&:text).join }
    idle_app.define_singleton_method(:ask_executables) { |&block| block.call }
    idle_app.define_singleton_method(:hooked_content) { |content, _kind| content }
    idle_app.define_singleton_method(:start) { |_msgs| idle_started = true }
    given_back = []
    idle_app.define_singleton_method(:give_back) { |contents| given_back.concat(contents) }

    assert_raises(TLRuby::Session::Error) { idle_app.send(:send_off, "cancel") }
    refute idle_started, "idle send_off must not start run when queue-operation append fails"
    assert_empty idle_app.instance_variable_get(:@human_prompts)
    assert_nil idle_app.instance_variable_get(:@echoed_user)
    assert_equal ["cancel"], given_back, "what was typed must not be lost"

    # Running path: must not follow/steer, must clear @human_prompts
    followed = false
    steered = false
    fake_waiting = Object.new
    fake_waiting.define_singleton_method(:follow) { |_c| followed = true }
    fake_waiting.define_singleton_method(:steer) { |*_args, **_kwargs| steered = true }

    running_app = TLRuby::TUI::App.allocate
    running_app.instance_variable_set(:@session, failing_session)
    running_app.instance_variable_set(:@history, fake_history)
    running_app.instance_variable_set(:@running, true)
    running_app.instance_variable_set(:@taking, true)
    running_app.instance_variable_set(:@agent, Object.new.tap { |a| a.define_singleton_method(:idle_wait?) { false } })
    running_app.instance_variable_set(:@waiting, fake_waiting)
    running_app.instance_variable_set(:@human_prompts, {})
    running_app.instance_variable_set(:@transcript, fake_transcript)
    running_app.define_singleton_method(:sendable?) { |**_kwargs| true }
    running_app.define_singleton_method(:changed) { |**_kwargs| }
    running_app.define_singleton_method(:content_of) { |text| [TLRuby::LLM::Text.new(text)] }
    running_app.define_singleton_method(:words) { |parts| parts.map(&:text).join }
    running_app.define_singleton_method(:hooked_content) { |content, _kind| content }
    running_app.define_singleton_method(:give_back) { |contents| given_back.concat(contents) }

    assert_raises(TLRuby::Session::Error) { running_app.send(:send_off, "cancel") }
    refute followed, "running send_off must not follow when queue-operation append fails"
    refute steered, "running send_off must not steer when queue-operation append fails"
    assert_equal %w[cancel cancel], given_back, "what was typed must not be lost"
    assert_empty running_app.instance_variable_get(:@human_prompts)
  end

  # Writing the record lets the rest of the program go on, and the run may end
  # meanwhile: a message that waited for it then waited for ever.
  def test_a_message_recorded_while_the_run_ends_is_sent_and_does_not_wait
    %i[send_off sort_out].each do |way|
      app = TLRuby::TUI::App.new(cwd: Dir.pwd, model: "m", thinking: "off", motion: TLRuby::TUI::Motion.new({}))
      app.instance_variable_set(:@agent, TLRuby::Agent::Loop.allocate)
      app.instance_variable_set(:@running, true)
      app.instance_variable_set(:@taking, true)
      started = []
      app.define_singleton_method(:sendable?) { |**_| true }
      app.define_singleton_method(:record_queue_op) { |*_, **_| @running = @taking = false }
      app.define_singleton_method(:start) { |contents, **_| started << contents }
      way == :send_off ? app.send(:send_off, "late") : app.send(:sort_out, "late", waits: true)

      assert_equal [[]], started, way
      assert_predicate app.instance_variable_get(:@waiting), :pending?, way
    end
  end

  def test_dequeue_restores_items_to_editor_and_surfaces_session_error
    attempts = 0
    failing_session = Object.new
    failing_session.define_singleton_method(:append) do |entry, **_kwargs|
      attempts += 1
      raise TLRuby::Session::Error, "disk full" if entry["content"] == "first"
    end

    item1 = [TLRuby::LLM::Text.new("first")]
    item2 = [TLRuby::LLM::Text.new("second")]
    fake_waiting = Object.new
    fake_waiting.define_singleton_method(:take_queued) { |_agent| [item1, item2] }

    restored = nil
    app = TLRuby::TUI::App.allocate
    app.instance_variable_set(:@session, failing_session)
    app.instance_variable_set(:@waiting, fake_waiting)
    app.instance_variable_set(:@agent, Object.new)
    app.define_singleton_method(:words) { |parts| parts.map(&:text).join }
    app.define_singleton_method(:give_back) { |items| restored = items }

    error = assert_raises(TLRuby::Session::Error) { app.send(:dequeue) }
    assert_match(/disk full/, error.message)
    assert_equal 2, attempts, "dequeue must attempt to record every dequeued item even if one fails"
    assert_equal [item1, item2], restored, "dequeue must still restore items to the editor on Session::Error"
  end

  def test_tell_arrived_includes_switched_session_id_and_path
    fired = []
    events = Object.new
    events.define_singleton_method(:fire) { |name, &block| fired << [name, block.call] }

    Dir.mktmpdir("tlruby-provenance") do |dir|
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [], id: "forked-id")
      app = TLRuby::TUI::App.allocate
      app.define_singleton_method(:events) { events }

      app.send(:tell_arrived, "fork", "/old/session.jsonl", session: store)

      assert_equal 1, fired.size
      name, payload = fired.first
      assert_equal "session_start", name
      assert_equal "fork", payload[:reason]
      assert_equal "/old/session.jsonl", payload[:previous_session_file]
      assert_equal "forked-id", payload[:session_id]
      assert_equal store.path, payload[:session_path]
    end
  end
end
