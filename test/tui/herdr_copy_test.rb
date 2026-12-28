# frozen_string_literal: true

require_relative "../test_helper"

require "minitest/autorun"
require "tmpdir"
require "tlruby/clipboard"
require "tlruby/config"
require "tlruby/tui/buttons"
require "tlruby/tui/conversation"
require "tlruby/tui/effects"
require "tlruby/tui/motion"
require "tlruby/tui/terminal_progress"

class HerdrCopyTest < Minitest::Test
  def test_config_enables_mouse_by_default_in_herdr_and_honors_explicit_false
    Dir.mktmpdir do |dir|
      plain = TLRuby::Config.load(home: dir, cwd: dir, env: {}, folder: dir)
      assert_equal true, plain.mouse

      in_herdr = TLRuby::Config.load(home: dir, cwd: dir, env: { "HERDR_ENV" => "1" }, folder: dir)
      assert_equal true, in_herdr.mouse

      by_term = TLRuby::Config.load(home: dir, cwd: dir, env: { "TERM_PROGRAM" => "herdr" }, folder: dir)
      assert_equal true, by_term.mouse

      File.write(File.join(dir, "settings.json"), '{"mouse": false}')
      explicit_off = TLRuby::Config.load(home: dir, cwd: dir, env: { "HERDR_ENV" => "1" }, folder: dir)
      assert_equal false, explicit_off.mouse
    end
  end

  def test_clipboard_emits_osc52_in_herdr_and_normalizes_utf8
    called = []
    cb = TLRuby::Clipboard.new(
      env: { "HERDR_ENV" => "1", "LC_ALL" => "C" },
      platform: "arm64-darwin",
      which: ->(_name) { nil }
    )
    written = cb.write("한글 테스트 🚀")
    assert_nil written.failure
    assert written.sequence&.start_with?("\e]52;c;"), "expected OSC 52 sequence in herdr"
    assert_empty called
  end

  def test_mouse_drag_release_without_button_and_ctrl_x_prefer_selection
    effects = TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({}))
    conv = TLRuby::TUI::Conversation.new(effects, mouse: true)
    conv.transcript.said(:assistant, "한글 선택 복사 테스트\n")
    conv.rows(80, 10)

    conv.mouse({ type: :mouse, action: :down, button: :left, column: 1, row: 1, modifiers: [] }, 1.0)
    conv.mouse({ type: :mouse, action: :drag, button: nil, column: 10, row: 1, modifiers: [] }, 1.1)
    req = conv.mouse({ type: :mouse, action: :up, button: nil, column: 10, row: 1, modifiers: [] }, 1.2)

    assert_equal :copy, req&.kind
    refute_empty req.value.to_s
    assert_equal req.value, conv.selection_text

    copy_req = conv.key(["app.message.copy"], nil)
    assert_equal :copy, copy_req&.kind
    assert_equal req.value, copy_req.value
  end

  def test_buttons_shift_keeps_block_sources_aligned
    sb = TLRuby::TUI::Scrollback.new(->(line, w) { TLRuby::TUI::Cells.layout(line, w, :dark) })
    btns = TLRuby::TUI::Buttons.new(sb, width: ->(c) { TLRuby::TUI::Cells.width(c) })
    btns.attach(1, :user) { "hello" }
    btns.shift(1)

    assert_nil btns.source(1)
    assert_equal "hello", btns.source(2)
  end

  def test_terminal_progress_recognizes_herdr
    tp = TLRuby::TUI::TerminalProgress.new({ "TERM_PROGRAM" => "herdr" })
    assert tp.title?
    assert tp.notify?
  end
end
