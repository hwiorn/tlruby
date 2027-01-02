# frozen_string_literal: true

require_relative "test_helper"

require "minitest/autorun"
require "tlruby/llm/message"
require "tlruby/session/entry"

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
      timestamp: 124
    )
    program_entry = TLRuby::Session::Entry.message(program)
    refute program_entry.key?("origin"), "non-human messages must not claim human origin"
    refute program_entry.key?("promptSource")
  end
end
