# frozen_string_literal: true

require_relative "test_helper"

require "minitest/autorun"
require "tmpdir"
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
    fake_agent = Object.new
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
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [])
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
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [])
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
      store = TLRuby::Session::Store.create(dir, cwd: dir, warnings: [])
      store.append(TLRuby::Session::Entry.message(TLRuby::LLM::UserMessage.new(content: "preview", timestamp: 1)))
      failed = store.append(TLRuby::Session::Entry.message(TLRuby::LLM::AssistantMessage.new(model: "test-model", content: [TLRuby::LLM::Text.new("partial")]))).first

      store.omit_failed_reply

      edit = store.entries.find { |entry| entry["type"] == "context_edit" }
      refute_nil edit
      assert_equal failed["id"], edit["targetId"]
      assert_nil edit["replacement"]
    end
  end
end
