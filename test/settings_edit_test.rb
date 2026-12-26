# frozen_string_literal: true

require "test_helper"
require "json"
require "support/another_writer"
require "tlruby/settings_edit"

class SettingsEditTest < Minitest::Test
  include AnotherWriter

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-edit"))
    @path = File.join(@dir, "settings.json")
  end

  def teardown = FileUtils.remove_entry(@dir)

  def set(before, name = "a", value = "off")
    File.write(@path, before) if before
    TLRuby::SettingsEdit.set(@path, "skillOverrides", name, value)
    File.read(@path)
  end

  def test_each_layout_keeps_what_was_there
    {
      "{}" => "{\n  \"skillOverrides\": {\n    \"a\": \"off\"\n  }\n}",
      "{}\n" => "{\n  \"skillOverrides\": {\n    \"a\": \"off\"\n  }\n}\n",
      "{\"x\":1}" => "{\"x\":1, \"skillOverrides\": {\"a\": \"off\"}}",
      "{\n\t\"x\": 1\n}\n" => "{\n\t\"x\": 1,\n\t\"skillOverrides\": {\n\t  \"a\": \"off\"\n\t}\n}\n",
      "{\n  \"skillOverrides\": {}\n}" => "{\n  \"skillOverrides\": {\n    \"a\": \"off\"\n  }\n}",
      "{\"skillOverrides\": {\"b\": \"on\"}}" => "{\"skillOverrides\": {\"b\": \"on\", \"a\": \"off\"}}",
      "{\"skillOverrides\": {\"a\" : \"on\" , \"b\": \"on\"}}" => "{\"skillOverrides\": {\"a\" : \"off\" , \"b\": \"on\"}}",
      "{\"skillOverrides\": null, \"x\": \"}\\\"{\"}" => "{\"skillOverrides\": {\"a\": \"off\"}, \"x\": \"}\\\"{\"}",
      "{\n  \"x\": [1, {\"y\": \"]\"}]\n}\n" =>
        "{\n  \"x\": [1, {\"y\": \"]\"}],\n  \"skillOverrides\": {\n    \"a\": \"off\"\n  }\n}\n"
    }.each { |before, after| assert_equal after, set(before), before.inspect }
  end

  def test_a_missing_file_is_made_private_with_the_one_setting
    @path = File.join(@dir, "agent/settings.json")

    assert_equal "{\n  \"skillOverrides\": {\n    \"a\": \"off\"\n  }\n}\n", set(nil)
    assert_equal 0o600, File.stat(@path).mode & 0o777
    assert_equal %w[settings.json settings.json.lock], Dir.children(File.dirname(@path)).sort
  end

  def test_the_files_mode_and_a_link_to_it_are_kept
    real = File.join(@dir, "dotfiles.json")
    File.write(real, "{}")
    File.chmod(0o640, real)
    File.symlink(real, @path)

    set(nil)

    assert File.symlink?(@path)
    assert_equal({ "skillOverrides" => { "a" => "off" } }, JSON.parse(File.read(real)))
    assert_equal 0o640, File.stat(real).mode & 0o777
  end

  def test_a_change_waits_for_the_other_writer_and_keeps_what_it_wrote
    { -> { TLRuby::SettingsEdit.set(@path, "skillOverrides", "a", "off") } =>
        { "theme" => "dark", "skillOverrides" => { "a" => "off" } },
      -> { TLRuby::SettingsEdit.set_top(@path, "tone", "plain") } => { "theme" => "dark", "tone" => "plain" } }
      .each do |change, wanted|
        File.write(@path, "{}")

        while_another_writes(@path, { "theme" => "dark" }) { change.call }

        assert_equal wanted, JSON.parse(File.read(@path))
      end
  end

  def test_a_lock_that_is_kept_leaves_the_file_alone_and_says_so
    File.write(@path, "{}")

    error = while_the_lock_is_kept(@path) do
      assert_raises(TLRuby::SettingsEdit::Failed) { TLRuby::SettingsEdit.set_top(@path, "theme", "dark") }
    end

    assert_equal "cannot be written (another process holds its lock)", error.message
    assert_equal "{}", File.read(@path)
  end

  def test_a_file_that_is_no_object_is_left_alone
    ["[1]", "{", "\"x\"", "// mine\n{}", "{\"a\": \xff}".b].each do |content|
      File.binwrite(@path, content)

      error = assert_raises(TLRuby::SettingsEdit::Failed) { set(nil) }

      assert_match "cannot be written", error.message
      assert_equal content.b, File.binread(@path)
    end
  end
end
