# frozen_string_literal: true

require "tmpdir"
require_relative "../test_helper"
require "tlruby/daemon/server"

class DaemonServerTest < Minitest::Test
  def test_multi_client_session_isolation_and_reattach
    Dir.mktmpdir do |dir|
      sock_dir = File.join(dir, "run")
      sock = File.join(sock_dir, "tlruby.sock")
      server = TLRuby::Daemon::Server.new(socket_path: sock, idle_timeout: 5.0).start

      begin
        assert_equal 0o700, File.stat(sock_dir).mode & 0o777
        assert_equal 0o600, File.stat(sock).mode & 0o777

        c1 = TLRuby::Daemon::Client.new(socket_path: sock)
        c2 = TLRuby::Daemon::Client.new(socket_path: sock)

        assert c1.request("attach", session_id: "s1")["ok"]
        assert c2.request("attach", session_id: "s2")["ok"]
        c1.request("append", session_id: "s1", entry: "msg-1")
        c2.request("append", session_id: "s2", entry: "other-1")

        # Detach c1 and reattach with a brand-new client c3
        c1.close
        c3 = TLRuby::Daemon::Client.new(socket_path: sock)
        hist = c3.request("history", session_id: "s1")
        assert_equal ["msg-1"], hist["entries"]
        status = c3.request("status")
        assert_equal 2, status["sessions"]
        c2.close
        c3.close
      ensure
        server.stop
      end
      refute File.exist?(sock)
    end
  end

  def test_stale_socket_recovery_and_idle_timeout
    Dir.mktmpdir do |dir|
      sock = File.join(dir, "stale.sock")
      File.write(sock, "")
      server = TLRuby::Daemon::Server.new(socket_path: sock, idle_timeout: 0.05).start
      begin
        assert server.running?
        assert server.idle_exceeded?(now: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.0)

        # Non-object JSON returns clean error without crashing client thread
        raw_sock = UNIXSocket.new(sock)
        raw_sock.puts("[]")
        resp = JSON.parse(raw_sock.gets)
        refute resp["ok"]
        assert_includes resp["error"], "JSON object"
        raw_sock.close
      ensure
        server.stop
      end
    end
  end
end
