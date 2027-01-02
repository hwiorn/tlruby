# frozen_string_literal: true

require "test_helper"
require "tlruby/tui/key_decoder"

class KeyDecoderTest < Minitest::Test
  def setup
    @decoder = TLRuby::TUI::KeyDecoder.new
  end

  def teardown = @decoder.close

  def decode(bytes)
    events = []
    @decoder.decode(bytes) { |event| events << event }
    events
  end

  def test_a_key_batch_finishes_before_a_later_response
    events = decode("\x16가")
    assert_equal %w[v 가], events.map { _1[:key] }
    assert_equal [:ctrl], events.first[:modifiers]
    assert_equal [:esc], decode("\e").map { _1[:key] }
    assert_equal [:left, :enter, "z"], decode("\e[D\rz").map { _1[:key] }
    assert_equal [:shift], decode("\e[13;2u").first[:modifiers]
    assert_equal :mouse, decode("\e[<0;1;3M").first[:type]
  end

  def test_close_reaps_the_decoder_even_when_its_last_input_was_incomplete
    pid = @decoder.instance_variable_get(:@pid)
    decode("\e[1;")
    @decoder.close
    assert_raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) }
  end

  def test_unicode_and_arrows_survive_network_fragments
    events = "한".b.bytes.flat_map { |b| decode(b.chr) }
    assert_equal ["한"], events.map { _1[:key] }
    assert_equal [:up], (decode("\e[") + decode("A")).map { _1[:key] }
  end

  def test_a_burst_larger_than_a_pty_buffer_finishes_in_order
    keys = "0123456789" * 1000
    assert_equal keys, decode(keys).map { _1[:key] }.join
  end

  def test_a_long_burst_is_cut_inside_no_key
    7.times do |offset|
      events = decode("#{"x" * offset}#{"\e[A\eb한" * 200}").drop(offset)
      assert_equal [[:up, nil], ["b", [:alt]], ["한", nil]] * 200,
                   events.map { |event| [event[:key], event[:modifiers]&.then { _1.empty? ? nil : _1 }] }, "offset #{offset}"
    end
  end
end
