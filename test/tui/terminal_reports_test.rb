# frozen_string_literal: true

require "test_helper"
require "support/images"
require "tlruby/tui/terminal_reports"

class TerminalReportsTest < Minitest::Test
  include TestImages

  def read(limit = 8192)
    transfer = TLRuby::TUI::TerminalClipboard.new(limit: limit)
    query = transfer.receive(:support, "2")
    @id = query[/id=([a-z0-9]+)/, 1]
    refute_nil @id
    transfer.receive(:clipboard, "type=read:id=#{@id}:status=OK")
    transfer
  end

  def give(transfer, payload, mime = "image/png")
    transfer.receive(:clipboard, "type=read:id=#{@id}:status=DATA:mime=#{[mime].pack("m0")};#{payload}")
  end

  def done(transfer)
    transfer.receive(:clipboard, "type=read:id=#{@id}:status=DONE")
    transfer.result
  end

  def test_packet_limits_reject_before_decoding_a_picture
    transfer = read(48)
    49.times { give(transfer, "YQ==") }
    assert_kind_of TLRuby::Clipboard::Failed, transfer.result
    transfer = read
    give(transfer, ["a" * 4097].pack("m0"))
    assert_kind_of TLRuby::Clipboard::Failed, transfer.result
    transfer = read(1_000_000)
    20_000.times { give(transfer, "YQ==") }
    assert_kind_of TLRuby::Clipboard::Failed, transfer.result
  end

  def test_wrong_type_invalid_padding_repeated_status_and_duplicate_keys_never_complete
    ["!!!!", "Zg", "YQ= ", "aW1h\nge==", ""].each do |bad|
      transfer = read
      give(transfer, bad)
      assert_kind_of TLRuby::Clipboard::Failed, transfer.result
    end
    transfer = read
    give(transfer, [png(3, 3)].pack("m0"), "image/jpeg")
    assert_kind_of TLRuby::Clipboard::Failed, done(transfer)
    ["status=OK", "status=DATA:status=DONE", "status=DATA:mime=bad", "status=NO"].each do |tail|
      transfer = read
      transfer.receive(:clipboard, "type=read:id=#{@id}:#{tail}")
      assert_kind_of TLRuby::Clipboard::Failed, transfer.result
    end
  end

  def test_out_of_order_packets_and_late_packets_cannot_replace_a_picture
    transfer = read
    bytes = png(4, 7)
    transfer.receive(:clipboard, "type=read:id=other:status=EPERM")
    assert_nil transfer.result, "a denial for another request was accepted"
    give(transfer, [bytes].pack("m0"))
    assert_equal bytes, done(transfer).data
    give(transfer, "!!!!")
    assert_equal bytes, done(transfer).data
    transfer = TLRuby::TUI::TerminalClipboard.new
    transfer.receive(:support, "0")
    assert_kind_of TLRuby::Clipboard::Failed, transfer.result
  end

  def frames(pieces)
    seen = []
    framer = TLRuby::TUI::TerminalReports.new
    pieces.each do |part|
      framer.feed(part) do |kind, body|
        if kind == :keys && seen.last&.first == :keys
          seen.last.last << body
        else
          seen << [kind, body.dup]
        end
      end
    end
    seen
  end

  def test_each_boundary_preserves_ordinary_keys_before_and_after_a_reply
    raw = "한\e[A\e[?5522;2$y\e]5522;test\e\\\e[<0;1;3M!".b
    expected = [[:keys, "한\e[A".b], [:support, "2"], [:clipboard, "test"], [:keys, "\e[<0;1;3M!"]]
    raw.size.times { |i| assert_equal expected, frames([raw.byteslice(0, i), raw.byteslice(i..)]) }
    assert_equal expected, frames(raw.bytes.map(&:chr))
    assert_equal [[:keys, "\e"], [:clipboard, "test"], [:keys, "a"]], frames(["\e\e]5522;test\e\\a"])
  end

  def test_pasted_reports_and_oversized_or_nested_control_strings_are_not_keys
    assert_equal [[:keys, "z"]], frames(["\e[200~\e]5522;evil\a\e[201~z"])
    assert_equal [[:paste, "abc"]], frames(["\e[200~abc\e[2", "01~"])
    assert_equal [[:invalid, ""], [:keys, "z"]], frames(["\e]5522;#{'a' * 8192}", "abc\e\\z"])
    assert_equal [[:invalid, ""], [:keys, "z"]], frames(["\e]5522;\e]5522;abc\aTEXT\az"])
  end

  def test_expired_reports_drain_through_the_real_end_not_into_keys
    ["\a", "\e\\", "\e[103;5u", "\e[103;5:1u"].each do |ending|
      reports = TLRuby::TUI::TerminalReports.new
      clock = 1.0
      reports.define_singleton_method(:now) { clock }
      events = []
      push = ->(part) { reports.feed(part) { |kind, body| events << [kind, body] } }
      push.call("\e]5522;type=read:id=X:status=DATA;m")
      clock = 4.0
      push.call("")
      clock = 8.0
      push.call("")
      push.call("YQ==")
      ending.bytes.each { |byte| push.call(byte.chr) }
      push.call("ok")
      assert_equal [[:invalid, ""], [:keys, "ok"]], events
    end
  end
end
