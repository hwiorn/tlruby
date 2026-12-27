# frozen_string_literal: true

require "test_helper"
require "support/homes"
require "tlruby/command_hooks"

class CommandHooksTest < Minitest::Test
  include Homes

  def hook(command)
    entry = { "type" => "command", "command" => command }
    events = { "SessionStart" => [{ "hooks" => [entry] }] }
    TLRuby::CommandHooks.parse(events, cwd: @cwd, origin: "settings.json").first
  end

  def test_project_commands_must_name_their_target_unambiguously
    ["env sh script", ". script", "exec sh script", "sh -c script", "sh *", "sh ../script"].each do |command|
      assert_raises(TLRuby::CommandHooks::Invalid, command) { hook(command).capture { "exit" } }
    end
  end

  def test_a_direct_project_command_uses_the_exact_captured_bytes_and_literal_arguments
    target = put("work/test.sh", "#!/bin/sh\nexit 0\n", mode: 0o700)
    command = hook("./test.sh 'one two'")
    expected = File.read(target)
    assert_equal Digest::SHA256.hexdigest(expected), command.capture { |path| File.read(path) }
    File.write(target, "exit 1")
    argv = command.launch(@home)
    assert_equal expected, File.read(argv.first)
    refute_equal target, argv.first
    assert_equal "one two", argv.last
  end
end
