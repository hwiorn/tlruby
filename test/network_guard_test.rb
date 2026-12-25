# frozen_string_literal: true

require "test_helper"
require "socket"
require "rbconfig"
require "support/fake_llm"

# No test reaches a server that is not on this machine: the test process and
# every tlruby it starts refuse the connection before anything is looked up or
# sent. The names and addresses here lead nowhere even without the guard:
# ".invalid" is never resolved and 192.0.2.0/24 is kept for documentation.
class NetworkGuardTest < Minitest::Test
  HOST = "provider.invalid"
  ADDRESS = "192.0.2.1"
  REFUSAL = /tlruby tests reach only this machine, not ([^\s)]+)/

  def refused(&block)
    error = assert_raises(StandardError, &block)

    assert_match REFUSAL, error.message
    error.message[REFUSAL, 1]
  end

  def test_every_way_to_connect_or_to_look_up_a_name_is_refused
    assert_equal HOST, refused { TCPSocket.new(HOST, 443) }
    assert_equal ADDRESS, refused { TCPSocket.open(ADDRESS, 443) }
    assert_equal HOST, refused { Socket.tcp(HOST, 443) }
    assert_equal HOST, refused { Addrinfo.getaddrinfo(HOST, 443) }
    assert_equal HOST, refused { Addrinfo.tcp(HOST, 443) }
    assert_equal HOST, refused { IPSocket.getaddress(HOST) }
    assert_equal ADDRESS, refused { Socket.new(:INET, :STREAM).connect(Socket.pack_sockaddr_in(443, ADDRESS)) }
    assert_equal ADDRESS, refused { Addrinfo.tcp(ADDRESS, 443).connect }
    assert_equal HOST, refused { UDPSocket.new.send("x", 0, HOST, 53) }
    require "net/http"
    assert_equal HOST, refused { Net::HTTP.start(HOST, 443, use_ssl: true) { nil } }
  end

  def test_this_machine_is_reached_as_before
    server = TCPServer.new("127.0.0.1", 0)
    ["127.0.0.1", "localhost"].each { |host| TCPSocket.new(host, server.addr[1]).close }
    path = File.join(Dir.mktmpdir("tlruby-guard"), "s")
    unix = UNIXServer.new(path)
    Socket.unix(path, &:close)
  ensure
    server&.close
    unix&.close
    FileUtils.remove_entry(File.dirname(path)) if path
  end

  # What a child says when it tries, and what its guard wrote down.
  def child(env, *command, home:)
    Dir.mktmpdir("tlruby-guard") do |dir|
      log = File.join(dir, "network.log")
      out, status = Open3.capture2e(env.merge("TLRUBY_TEST_NETWORK_LOG" => log), *command, chdir: home)
      [out, status, File.exist?(log) ? File.readlines(log).map { |line| line.split("\t").first } : []]
    end
  end

  def test_a_child_with_no_base_url_and_a_fake_key_is_refused_before_anything_leaves
    Dir.mktmpdir("tlruby-guard-home") do |home|
      env = FakeLLM.environment("http://127.0.0.1:1", home, { "ANTHROPIC_BASE_URL" => nil })
      # First without tlruby: a child that is not guarded must not go on to the
      # command, which would reach the provider.
      probe = "require 'socket'; TCPSocket.new(#{HOST.inspect}, 443)"
      out, _status, record = child(env, RbConfig.ruby, "-e", probe, home: home)

      assert_match REFUSAL, out, "a child of the tests is not guarded"
      assert_equal [HOST], record
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"))
      File.write(File.join(home, ".tlruby", "agent", "settings.json"), '{ "retry": { "enabled": false } }')
      out, status, record = child(env, FakeLLM::EXE, "-p", "hi", home: home)

      refute_predicate status, :success?, out
      assert_includes out, "tlruby tests reach only this machine, not api.anthropic.com"
      assert_equal ["api.anthropic.com"], record.uniq
    end
  end

  def test_a_copy_of_the_project_is_guarded_too
    ProjectCopy.open do |copy|
      out, = copy.run(RbConfig.ruby, "-e", "require 'socket'; TCPSocket.new(#{HOST.inspect}, 443)")

      assert_match REFUSAL, out
    end
  end

  def test_a_proxy_of_the_environment_is_not_used
    assert_empty ENV.keys.grep(/\A(?:https?|all)_proxy\z/i)
  end
end
