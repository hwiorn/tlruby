# frozen_string_literal: true

require "test_helper"
require "tlruby/mcp/stdio"
require "tmpdir"
require "rbconfig"

class McpStdioTest < Minitest::Test
  def with_child(source)
    Dir.mktmpdir do |dir|
      child = TLRuby::MCP::Stdio.new([RbConfig.ruby, "-e", source], cwd: dir, env: {})
      yield child, dir
    ensure
      child&.close
    end
  end

  def test_command_without_arguments_never_goes_through_a_shell
    Dir.mktmpdir do |dir|
      program = File.join(dir, "server; touch unexpected")
      File.write(program, "#!/bin/sh\nread line\necho '{\"id\":1,\"jsonrpc\":\"2.0\",\"result\":true}'\n", perm: 0o700)
      child = TLRuby::MCP::Stdio.new([program], cwd: dir, env: {})
      assert child.exchange({ "id" => 1 }, timeout: 2.0).fetch("result")
      refute_path_exists File.join(dir, "unexpected")
    ensure
      child&.close
    end
  end

  def test_ids_are_correlated_and_stderr_is_not_protocol
    with_child(<<~'CHILD') do |child, _dir|
      require "json"
      $stdout.sync = true
      message = JSON.parse($stdin.gets)
      $stderr.puts("x" * 200_000)
      puts JSON.generate(jsonrpc: "2.0", id: 1, result: "old")
      puts JSON.generate(jsonrpc: "2.0", id: message.fetch("id"), result: "new")
    CHILD
      assert_equal "new", child.exchange({ "id" => 2 }, timeout: 2.0).fetch("result")
    end
  end

  def test_a_blocked_child_is_stopped_and_reaped
    with_child('File.write("pid", Process.pid); sleep 60') do |child, dir|
      assert_raises(IOError) { child.exchange({ "id" => 2 }, timeout: 0.5) }
      pid = Integer(File.read(File.join(dir, "pid")))
      child.close
      assert_raises(Errno::ESRCH) { Process.kill(0, pid) }
    end
  end

  def test_a_line_that_exceeds_the_bound_fails_even_without_a_newline
    with_child('$stdout.write("x" * 2_200_000); sleep 60') do |child, _dir|
      assert_raises(TLRuby::MCP::Failure) { child.exchange({ "id" => 2 }, timeout: 3.0) }
    end
  end
end
