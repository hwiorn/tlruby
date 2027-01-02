# frozen_string_literal: true

require_relative "../test_helper"

require "minitest/autorun"
require "tmpdir"
require "tlruby/tui/links"

class LinksTest < Minitest::Test
  def test_http_and_https_urls_with_trailing_punctuation
    line = "See (https://example.com/foo/bar?a=1), or http://example.org."
    assert_equal "https://example.com/foo/bar?a=1", TLRuby::TUI::Links.at(line, 10)
    assert_equal "http://example.org", TLRuby::TUI::Links.at(line, 48)
    assert_nil TLRuby::TUI::Links.at(line, 0)
  end

  def test_markdown_link_returns_target
    line = "Read [the docs](https://example.com/docs) now"
    assert_equal "https://example.com/docs", TLRuby::TUI::Links.at(line, 8)
    assert_nil TLRuby::TUI::Links.at(line, 0)
  end

  def test_file_url_absolute_and_relative_paths
    Dir.mktmpdir do |dir|
      file = File.join(dir, "notes.md")
      File.write(file, "hi")

      file_url = "Open file://#{file}#L10"
      assert_equal File.expand_path(file), TLRuby::TUI::Links.at(file_url, 10, cwd: dir)

      abs_line = "Edit #{file}:12:3 please"
      assert_equal File.expand_path(file), TLRuby::TUI::Links.at(abs_line, 8, cwd: dir)

      rel_line = "Check notes.md:5 for details"
      assert_equal File.expand_path(file), TLRuby::TUI::Links.at(rel_line, 8, cwd: dir)

      missing_line = "Missing /definitely/does/not/exist/file.txt"
      assert_nil TLRuby::TUI::Links.at(missing_line, 12, cwd: dir)
    end
  end

  def test_hangul_prefix_column_offset
    line = "링크: https://example.com/kr"
    # "링크: " = 2 + 2 + 1 + 1 = 6 cells
    assert_nil TLRuby::TUI::Links.at(line, 2)
    assert_equal "https://example.com/kr", TLRuby::TUI::Links.at(line, 8)
  end

  def test_rejects_javascript_scheme_in_markdown_link
    line = "Bad [click](javascript:alert(1))"
    assert_nil TLRuby::TUI::Links.at(line, 8)
  end

  def test_conversation_mouse_click_opens_link
    require "tlruby/tui/conversation"
    require "tlruby/tui/effects"
    require "tlruby/tui/motion"
    conv = TLRuby::TUI::Conversation.new(TLRuby::TUI::Effects.new(TLRuby::TUI::Motion.new({})), mouse: true, cwd: Dir.pwd)
    conv.transcript.add([[:assistant, "Visit https://example.com/guide now\n"]])
    rows = conv.rows(60, 10)
    row_idx = rows.index { |r| r.map(&:first).join.include?("https://example.com/guide") }
    refute_nil row_idx
    col = rows[row_idx].map(&:first).join.index("https://") + 4

    conv.mouse({ type: :mouse, action: :down, button: :left, column: col, row: row_idx, modifiers: [] }, 1.0)
    req = conv.mouse({ type: :mouse, action: :up, button: :left, column: col, row: row_idx, modifiers: [] }, 1.1)
    refute_nil req
    assert_equal :open_link, req.kind
    assert_equal "https://example.com/guide", req.value
  end
end
