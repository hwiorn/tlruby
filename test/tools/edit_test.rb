# frozen_string_literal: true

# Cases ported from Pi's edit tests (packages/coding-agent/test/tools.test.ts and
# edit-tool-legacy-input.test.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc.

require "test_helper"
require "json"
require "support/tool_pipeline"

class EditTest < Minitest::Test
  include ToolPipeline

  def setup
    @dir = Dir.mktmpdir("tlruby-edit")
    @home = Dir.pwd
    Dir.chdir(@dir)
    @pipeline = builtin_pipeline(@dir)
  end

  def teardown
    Dir.chdir(@home)
    FileUtils.chmod_R(0o700, @dir)
    FileUtils.remove_entry(@dir)
  end

  def edit(path, edits, signal: nil) = call_tool(@pipeline, "edit", { "path" => path, "edits" => edits }, signal: signal)

  def change(old, new) = { "oldText" => old, "newText" => new }

  def write(path, content)
    File.binwrite(path, content)
    path
  end

  def content_of(path) = File.binread(path).force_encoding(Encoding::UTF_8)

  # The reason an edit failed, together with what the file holds afterwards.
  def outcome(path, edits)
    result = edit(path, edits)
    [result.is_error, text_of(result), content_of(path)]
  end

  def test_leaves_the_file_alone_when_one_edit_fails
    write("a.rb", "one\ntwo\n")
    result = edit("a.rb", [change("one", "1"), change("three", "3")])

    assert_equal ["Could not find edits[1] in a.rb. The oldText must match exactly including all whitespace and newlines.",
                  "one\ntwo\n"],
                 [text_of(result), content_of("a.rb")], "file changed after a failed edit"
    assert result.is_error
    assert_equal ["a.rb"], Dir.children(@dir)
  end

  def test_replaces_text_and_shows_the_change
    write("edit.txt", "Hello, world!")
    result = edit("edit.txt", [change("world", "testing")])

    assert_equal ["Successfully replaced 1 block(s) in edit.txt.", false], [text_of(result), result.is_error]
    assert_equal "Hello, testing!", content_of("edit.txt")
    assert_equal "-1 Hello, world!\n+1 Hello, testing!", result.details.fetch(:diff)
    assert_equal 1, result.details.fetch(:firstChangedLine)
    assert_equal "--- edit.txt\n+++ edit.txt\n@@ -1,1 +1,1 @@\n-Hello, world!\n\\ No newline at end of file\n" \
                 "+Hello, testing!\n\\ No newline at end of file\n", result.details.fetch(:patch)
  end

  def test_the_patch_rebuilds_the_edited_file
    original = (1..60).map { |i| "line #{i}\n" }.join
    write("p.txt", original)
    result = edit("p.txt", [change("line 3\n", ""), change("line 30\n", "line thirty\nline 30b\n"),
                            change("line 60\n", "the end")])
    edited = content_of("p.txt")
    write("p.txt", original)
    File.write("p.patch", result.details.fetch(:patch))
    _, status = Open3.capture2e("git", "apply", "-p0", "p.patch")

    assert status.success?
    assert_equal edited, content_of("p.txt")
  end

  def test_reports_text_that_is_not_in_the_file
    write("a.txt", "Hello, world!")

    assert_equal [true, "Could not find the exact text in a.txt. The old text must match exactly including all " \
                        "whitespace and newlines.", "Hello, world!"],
                 outcome("a.txt", [change("nonexistent", "testing")])
  end

  def test_refuses_text_found_in_two_places
    write("a.txt", "foo bar foo")

    assert_equal [true, "Found 2 occurrences of the text in a.txt. The text must be unique. Please provide more " \
                        "context to make it unique.", "foo bar foo"],
                 outcome("a.txt", [change("foo", "baz")])
    write("b.txt", "one\nfoo\nfoo\nfoo\n")
    assert_equal "Found 3 occurrences of edits[1] in b.txt. Each oldText must be unique. Please provide more " \
                 "context to make it unique.", text_of(edit("b.txt", [change("one", "1"), change("foo", "f")]))
  end

  def test_refuses_overlapping_edits
    write("a.txt", "one\ntwo\nthree\n")

    assert_equal [true, "edits[0] and edits[1] overlap in a.txt. Merge them into one edit or target disjoint regions.",
                  "one\ntwo\nthree\n"],
                 outcome("a.txt", [change("one\ntwo\n", "ONE\nTWO\n"), change("two\nthree\n", "TWO\nTHREE\n")])
  end

  def test_matches_lf_text_in_a_crlf_file_and_keeps_crlf
    write("a.txt", "first\r\nsecond\r\nthird\r\n")
    result = edit("a.txt", [change("second\n", "REPLACED\n")])

    refute result.is_error, text_of(result)
    assert_equal "first\r\nREPLACED\r\nthird\r\n", content_of("a.txt")
    write("b.txt", "first\r\nsecond\r\nthird")
    edit("b.txt", [change("second\nthird", "2a\r\n2b\nthird!")])
    assert_equal "first\r\n2a\r\n2b\r\nthird!", content_of("b.txt")
  end

  def test_keeps_line_endings_and_lone_carriage_returns_as_they_were
    { "a\r\nb\r\n" => ["b\n", "c\nd\n", "a\r\nc\r\nd\r\n"],
      "a\nb\n" => ["b\n", "c\r\nd\n", "a\nc\nd\n"],
      "a\nb\r\nX = 1\r\n" => ["X = 1", "X = 2", "a\nb\r\nX = 2\r\n"],
      "a\rb\n" => ["b", "c", "a\rc\n"],
      "x\rdel\nkeep\n" => ["del", "\nnew", "x\r\n\nnew\nkeep\n"] }.each do |before, (old, new, after)|
      write("m.txt", before)
      result = edit("m.txt", [change(old, new)])

      refute result.is_error, "#{before.inspect}: #{text_of(result)}"
      assert_equal after, content_of("m.txt"), before.inspect
    end
  end

  def test_finds_duplicates_across_line_ending_styles
    write("a.txt", "hello\r\nworld\r\n---\r\nhello\nworld\n")

    assert_match(/Found 2 occurrences/, text_of(edit("a.txt", [change("hello\nworld\n", "replaced\n")])))
  end

  def test_keeps_a_byte_order_mark
    write("a.txt", "\uFEFFfirst\r\nsecond\r\nthird\r\n")
    edit("a.txt", [change("first", "1st"), change("third", "3rd")])

    assert_equal "\uFEFF1st\r\nsecond\r\n3rd\r\n", content_of("a.txt")
  end

  def test_falls_back_to_fuzzy_matching
    { "line one   \nline two\t\n" => ["line one\nline two\n", "replaced\n", "replaced\n"],
      "Hello\uFF0C world\uFF01\n" => ["Hello, world!", "Hi", "Hi\n"],
      "\uFF21\uFF22\uFF23\uFF11\uFF12\uFF13\ncafe\u0301\n" => ["ABC123\ncaf\u00E9\n", "x\n", "x\n"],
      "it\u2019s \u201Cquoted\u201D\n" => ["it's \"quoted\"", "done", "done\n"],
      "range 1\u20132 \u2014 ok\n" => ["range 1-2 - ok", "done", "done\n"],
      "a\u00A0b\u3000c\n" => ["a b c", "d", "d\n"] }.each do |before, (old, new, after)|
      write("f.txt", before)
      result = edit("f.txt", [change(old, new)])

      refute result.is_error, "#{before.inspect}: #{text_of(result)}"
      assert_equal after, content_of("f.txt"), before.inspect
    end
  end

  def test_prefers_an_exact_match_over_a_fuzzy_one
    write("a.txt", "const x = 'exact';\nconst y = 'other';\n")
    edit("a.txt", [change("const x = 'exact';", "const x = 'changed';")])

    assert_equal "const x = 'changed';\nconst y = 'other';\n", content_of("a.txt")
  end

  def test_refuses_duplicates_that_appear_after_normalization
    write("a.txt", "hello world   \nhello world\t\n")

    assert_match(/Found 2 occurrences/, text_of(edit("a.txt", [change("hello world\n", "replaced\n")])))
  end

  def test_a_fuzzy_edit_leaves_untouched_lines_as_they_were
    before = "keep \u201Cthis\u201D   \ntarget \u2019line\u2019  \nalso\u00A0keep\t\n"
    write("a.txt", before)
    edit("a.txt", [change("target 'line'", "changed")])

    assert_equal "keep \u201Cthis\u201D   \nchanged\nalso\u00A0keep\t\n", content_of("a.txt")
  end

  def test_matches_every_edit_against_the_original_file
    write("a.txt", "foo\nbar\nbaz\n")
    result = edit("a.txt", [change("foo\n", "foo bar\n"), change("bar\n", "BAR\n")])

    assert_equal "Successfully replaced 2 block(s) in a.txt.", text_of(result)
    assert_equal "foo bar\nBAR\nbaz\n", content_of("a.txt")
  end

  def test_collapses_unchanged_lines_between_changes
    write("a.txt", (1..600).map { |i| format("line %03d\n", i) }.join)
    result = edit("a.txt", [100, 300, 500].map { |i| change(format("line %03d\n", i), format("LINE %03d\n", i)) })
    diff = result.details.fetch(:diff).split("\n")

    assert_includes diff, "-100 line 100"
    assert_includes diff, "+500 LINE 500"
    assert_includes diff, "  96 line 096"
    assert_includes diff, "     ..."
    refute_includes diff, " 250 line 250"
    assert_operator diff.size, :<, 50
    assert_equal 100, result.details.fetch(:firstChangedLine)
  end

  def test_refuses_an_empty_edit_list_and_empty_old_text
    write("a.txt", "hello\n")

    assert_equal "Edit tool input is invalid. edits must contain at least one replacement.",
                 text_of(edit("a.txt", []))
    assert_equal "oldText must not be empty in a.txt.", text_of(edit("a.txt", [change("", "x")]))
    assert_equal "edits[1].oldText must not be empty in a.txt.",
                 text_of(edit("a.txt", [change("hello", "x"), change("", "y")]))
    assert_equal "hello\n", content_of("a.txt")
  end

  def test_refuses_edits_that_change_nothing
    write("a.txt", "hello\n")

    assert_equal "No changes made to a.txt. The replacement produced identical content. This might indicate an " \
                 "issue with special characters or the text not existing as expected.",
                 text_of(edit("a.txt", [change("hello", "hello")]))
  end

  def test_reports_a_missing_file
    result = edit("missing.txt", [change("a", "b")])

    assert_equal ["Could not edit file: missing.txt. Error code: ENOENT.", true], [text_of(result), result.is_error]
  end

  def test_refuses_a_file_without_write_permission
    write("locked.txt", "hello\n")
    File.chmod(0o444, "locked.txt")

    assert_equal [true, "Could not edit file: locked.txt. Error code: EACCES.", "hello\n"],
                 outcome("locked.txt", [change("hello", "world")])
  end

  def test_edits_a_writable_file_in_a_folder_that_is_not_writable
    FileUtils.mkdir("sealed")
    write("sealed/a.txt", "hello\n")
    File.chmod(0o500, "sealed")
    result = edit("sealed/a.txt", [change("hello", "world")])

    refute result.is_error, text_of(result)
    assert_equal "world\n", content_of("sealed/a.txt")
  end

  # tlruby leaves Pi here: Pi reads such a file with U+FFFD for what is not
  # UTF-8 and writes that back, which destroys it far from the edit.
  def assert_refused_as_not_utf8(name, content, old)
    write(name, content)
    before = File.binread(name)
    result = edit(name, [change(old, "changed")])

    assert_equal ["Could not edit file: #{name}. It is not valid UTF-8, so writing it back would damage it. " \
                  "Convert it to UTF-8 first, or change it with bash.", true],
                 [text_of(result), result.is_error]
    assert_equal before, File.binread(name), "#{name} was changed"
  end

  def test_refuses_to_edit_a_euc_kr_file
    assert_refused_as_not_utf8("euc-kr.c", "int total; // 합계\n".encode("EUC-KR"), "total")
  end

  def test_refuses_to_edit_a_utf16_file
    assert_refused_as_not_utf8("utf16.txt", "\uFEFFhello\n".encode("UTF-16LE"), "h\u0000e\u0000")
  end

  def test_refuses_to_edit_a_file_with_one_stray_byte
    assert_refused_as_not_utf8("latin.txt", "first line\ncaf\xE9\nlast line\n".b, "first line")
  end

  def test_accepts_edits_sent_as_a_json_string
    [JSON.generate([change("before", "after")]), JSON.generate(change("before", "after")),
     change("before", "after")].each do |edits|
      write("a.txt", "before\n")
      result = edit("a.txt", edits)

      assert_equal "Successfully replaced 1 block(s) in a.txt.", text_of(result), edits.inspect
      assert_equal "after\n", content_of("a.txt")
    end
  end

  def test_a_string_that_is_not_json_is_refused_by_the_schema
    write("a.txt", "before\n")
    result = edit("a.txt", "not json")

    assert result.is_error
    assert_match(/\AValidation failed for tool "edit":/, text_of(result))
    assert_equal "before\n", content_of("a.txt")
  end

  def test_folds_a_top_level_old_and_new_text_into_the_edits
    write("legacy.txt", "one\ntwo\n")
    result = call_tool(@pipeline, "edit",
                       { "path" => "legacy.txt", "oldText" => "two", "newText" => "2",
                         "edits" => [change("one", "1")] })

    assert_equal "Successfully replaced 2 block(s) in legacy.txt.", text_of(result)
    assert_equal "1\n2\n", content_of("legacy.txt")
    result = call_tool(@pipeline, "edit", { "path" => "legacy.txt", "oldText" => "1", "newText" => "one" })
    assert_equal "Successfully replaced 1 block(s) in legacy.txt.", text_of(result)
  end

  def test_a_failure_says_why_and_how_to_fix_it
    write("a.txt", "x x\n")

    assert_match(/Found 2 occurrences.*provide more context to make it unique/, text_of(edit("a.txt", [change("x", "y")])))
    assert_match(/Could not find.*must match exactly including all whitespace and newlines/,
                 text_of(edit("a.txt", [change("z", "y")])))
    assert_match(/overlap.*Merge them into one edit or target disjoint regions/,
                 text_of(edit("a.txt", [change("x x", "y"), change("x\n", "y")])))
  end

  def test_writes_through_a_symlink_to_the_real_file
    FileUtils.mkdir("real")
    write("real/a.txt", "old\n")
    File.symlink("real/a.txt", "link.txt")
    edit("link.txt", [change("old", "new")])

    assert File.symlink?("link.txt")
    assert_equal "new\n", content_of("real/a.txt")
  end

  def test_keeps_the_file_mode_and_leaves_no_temporary_file
    write("run.sh", "echo old\n")
    File.chmod(0o751, "run.sh")
    edit("run.sh", [change("old", "new")])

    assert_equal 0o751, File.stat("run.sh").mode & 0o7777
    assert_equal ["run.sh"], Dir.children(@dir)
  end

  def test_finds_a_file_named_with_a_narrow_space_when_asked_with_a_plain_one
    write("shot 10.00\u202FAM.txt", "old\n")
    result = edit("shot 10.00 AM.txt", [change("old", "new")])

    refute result.is_error, text_of(result)
    assert_equal "new\n", content_of("shot 10.00\u202FAM.txt")
  end

  def test_changes_nothing_once_cancelled
    write("a.txt", "old\n")
    result = edit("a.txt", [change("old", "new")], signal: Flag.new(true))

    assert_equal ["Operation aborted", "old\n"], [text_of(result), content_of("a.txt")]
  end

  def test_refuses_a_directory
    FileUtils.mkdir("sub")
    result = edit("sub", [change("a", "b")])

    assert result.is_error
    assert_match(/\AEISDIR: /, text_of(result))
  end

  def test_describes_itself_as_pi_does
    tool = TLRuby::Tools::Edit.new(cwd: @dir)

    assert_equal "edit", tool.name
    assert tool.description.start_with?("Edit a single file using exact text replacement. Every edits[].oldText must")
    assert_equal %w[path edits], tool.parameters.fetch("required")
    assert_equal %w[oldText newText], tool.parameters.dig("properties", "edits", "items", "required")
    assert_equal %w[edits path], tool.parameters.fetch("properties").keys.sort
    assert_equal File.join(@dir, "a.txt"), tool.changed_path({ "path" => "a.txt" })
  end
end
