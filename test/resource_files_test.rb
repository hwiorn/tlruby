# frozen_string_literal: true

# The parse cases are adapted from Pi (packages/coding-agent/test/
# frontmatter.test.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "test_helper"
require "tlruby/resource_files"

class ResourceFilesTest < Minitest::Test
  Files = TLRuby::ResourceFiles

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-resources"))
  end

  def teardown = FileUtils.remove_entry(@dir)

  def parse(content) = Files.parse(content, "/x/SKILL.md")

  def refused(content)
    assert_raises(Files::Invalid) { parse(content) }
  end

  def test_keys_are_read_and_the_body_is_trimmed
    found = parse("---\nname: \"skill-name\"\ndescription: 'A desc'\nfoo-bar: value\n---\n\nBody text")

    assert_equal({ "name" => "skill-name", "description" => "A desc", "foo-bar" => "value" }, found.data)
    assert_equal "Body text", found.body
  end

  def test_line_ends_and_a_byte_order_mark_are_normalised
    found = parse("\uFEFF---\r\nname: test\r\n---\r\nLine one\r\nLine two")

    assert_equal({ "name" => "test" }, found.data)
    assert_equal "Line one\nLine two", found.body
  end

  def test_a_block_scalar_keeps_its_lines
    found = parse("---\ndescription: |\n  Line one\n  Line two\n---\n\nBody")

    assert_equal "Line one\nLine two\n", found.data["description"]
  end

  def test_a_missing_or_unclosed_front_matter_leaves_the_text_as_it_is
    ["Just text\nsecond line", "---\nname: test\nBody without terminator", "\n  body  \n"].each do |content|
      assert_equal({}, parse(content).data)
      assert_equal content, parse(content).body
    end
  end

  def test_empty_comment_only_or_listed_front_matter_has_no_keys
    ["---\n# just a comment\n---\nBody", "---\n---\nBody", "---\n- a\n- b\n---\nBody"].each do |content|
      assert_equal({}, parse(content).data)
      assert_equal "Body", parse(content).body
    end
  end

  def test_invalid_yaml_names_the_file_and_the_line
    error = refused("---\nfoo: [bar\n---\nBody")

    assert_match %r{\A/x/SKILL\.md: front matter is not valid YAML at line \d+ column \d+}, error.message
  end

  def test_aliases_and_custom_types_are_refused
    assert_match "aliases", refused("---\na: &x [1]\nb: *x\n---\n").message
    assert_match "type that is not allowed", refused("---\na: !ruby/object:Object {}\n---\n").message
    assert_match "type that is not allowed", refused("---\na: :symbol\n---\n").message
  end

  def test_a_date_is_an_ordinary_value
    assert_equal "d", parse("---\ndescription: d\ncreated: 2026-12-25\nat: 2026-12-25 10:00:00\n---\n")
      .data["description"]
  end

  def test_nesting_too_deep_to_load_is_an_error_and_not_a_crash
    deep = 20_000

    refused("---\na: #{"[" * deep}#{"]" * deep}\n---\n")
  end

  def test_front_matter_over_the_limit_is_refused_and_names_the_file
    large = "---\ndescription: #{"a" * Files::FRONT_MATTER_BYTES}\n---\nBody"
    path = File.join(@dir, "SKILL.md")
    File.write(path, large)

    assert_match "larger than", refused(large).message
    error = assert_raises(Files::Invalid) { Files.front_matter(path) }
    assert_includes error.message, path
    assert_match "larger than", error.message
  end

  def test_only_the_head_of_a_file_is_needed_for_its_front_matter
    path = File.join(@dir, "SKILL.md")
    File.write(path, "---\ndescription: short\n---\n#{"body line\n" * 100_000}")

    assert_equal({ "description" => "short" }, Files.front_matter(path))
  end

  def test_a_file_that_cannot_be_read_says_so
    path = File.join(@dir, "missing")

    [-> { Files.read(path) }, -> { Files.front_matter(path) }].each do |reading|
      error = assert_raises(Files::Unreadable) { reading.call }
      assert_includes error.message, path
    end
    File.mkfifo(path)
    assert_match "not a regular file", assert_raises(Files::Unreadable) { Files.read(path) }.message
  end

  def test_shown_text_has_no_control_characters
    raw = "a\e[31mred\e[0m\u0007\u009B b\r\n\tc\e]0;title\a"

    assert_equal "ared b c", Files.clean(raw)
    assert_equal "ared b\n\tc", Files.clean_lines(raw)
    assert_equal "ok", Files.clean("o\xFFk".b)
  end
end
