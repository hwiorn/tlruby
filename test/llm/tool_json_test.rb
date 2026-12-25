# frozen_string_literal: true

require "test_helper"
require "tlruby/llm/message"

# The JSON a model writes: nothing in it may stop a line from being written.
class ToolJSONTest < Minitest::Test
  ToolJSON = TLRuby::LLM::ToolJSON

  def refused(text)
    arguments, error = ToolJSON.parse_arguments(text)
    assert_equal({}, arguments, text[0, 40])
    error.to_s
  end

  def partial(text) = ToolJSON.partial(text)

  def test_a_number_that_is_not_finite_is_an_invalid_argument
    %w[1e999 -1e400].each do |number|
      assert_includes refused("{\"a\":[{\"b\":#{number}}]}"), "a number too large for JSON"
    end
    assert_includes refused('{"a":NaN}'), "Received arguments"
  end

  def test_arguments_nested_too_deep_to_be_written_again_are_invalid
    assert_includes refused("{\"a\":#{"[" * 98}#{"]" * 98}}"), "nesting"
    arguments, error = ToolJSON.parse_arguments("{\"a\":#{"[" * 60}#{"]" * 60}}")

    assert_nil error
    refute_empty arguments
  end

  def test_a_lone_surrogate_and_a_key_given_twice_are_invalid_arguments
    ['{"a":"\ud800"}', '{"a":"\udc00"}', '{"\ud800":1}', '{"a":1,"a":2}'].each do |text|
      assert_includes refused(text), "Received arguments"
    end
  end

  def test_a_very_long_number_is_read
    arguments, error = ToolJSON.parse_arguments("{\"a\":#{"9" * 5_000},\"b\":0.#{"9" * 5_000}}")

    assert_equal [nil, 5_000, 1.0], [error, arguments["a"].to_s.size, arguments["b"]]
  end

  # A character beyond the first plane is two escapes, which arrive apart.
  def test_half_a_character_that_is_still_arriving_is_left_out
    assert_equal({ "a" => "x" }, partial('{"a":"x\ud83d'))
    assert_equal({ "a" => "x" }, partial('{"a":"x\ud83d\ude'))
    assert_equal({ "a" => "x😀" }, partial('{"a":"x\ud83d\ude00'))
  end

  def test_unfinished_arguments_never_raise_and_hold_nothing_json_cannot
    assert_equal({ "b" => 2 }, partial('{"b":2,"a":1e999'))
    assert_equal({ "b" => 2 }, partial('{"b":2,"a":"\udc00","c":3'))
    assert_equal({}, partial('{"\ud800":1'))
    assert_equal({ "b" => 1 }, partial('{"b":1,"a":007'))
    assert_equal({ "a" => {} }, partial('{"a":{"x":007,"y":1},"z":2'), "what follows is not put elsewhere")
    assert_operator JSON.generate(partial("{\"a\":#{"[" * 200_000}"), max_nesting: false).count("["), :<, 70
  end
end
