# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "tlruby/mcp/launch"

class McpLaunchTest < Minitest::Test
  def test_a_literal_argument_and_a_program_replacement_cannot_share_an_approval
    Dir.mktmpdir do |root|
      local = File.join(root, "run.rb")
      File.write(local, "puts 1")
      config = { "command" => RbConfig.ruby, "args" => ["run.rb", "--token", "hidden"],
                 "env" => { "KEY" => "secret" } }
      build = -> { TLRuby::MCP::Launch.new("echo", "project", config, root) }
      first = build.call
      assert_equal first.digest, build.call.digest
      assert_includes first.shown, "run.rb"
      refute_match(/hidden|secret/, first.shown)
      File.write(local, "puts 2")
      refute_equal first.digest, build.call.digest
      config.fetch("env")["KEY"] = "changed"
      assert_equal "secret", first.definition.fetch("env").fetch("KEY")
      File.delete(local)
      File.symlink(RbConfig.ruby, local)
      assert_raises(TLRuby::MCP::Failure) { build.call }
    end
  end
end
