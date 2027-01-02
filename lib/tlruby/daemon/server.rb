# frozen_string_literal: true

require "fileutils"
require "json"
require "socket"

module TLRuby
  module Daemon
    # Shared Unix-socket background daemon hosting isolated sessions across
    # multiple TUI clients with clean detach/reattach and idle timeout support.
    class Server
      DEFAULT_IDLE_TIMEOUT = 1800.0

      # @dynamic socket_path, idle_timeout
      attr_reader :socket_path, :idle_timeout

      def initialize(socket_path:, idle_timeout: DEFAULT_IDLE_TIMEOUT)
        @socket_path = File.expand_path(socket_path)
        @idle_timeout = idle_timeout.to_f
        @sessions = {} #: Hash[String, Array[String]]
        @clients = [] #: Array[UNIXSocket]
        @mutex = Mutex.new
        @server = nil #: UNIXServer?
        @thread = nil #: Thread?
        @running = false
        @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @last_activity = @started_at
      end

      def running? = @running

      def start
        dir = File.dirname(@socket_path)
        FileUtils.mkdir_p(dir)
        File.chmod(0o700, dir)
        clean_stale_socket
        srv = UNIXServer.new(@socket_path)
        File.chmod(0o600, @socket_path)
        @server = srv
        @running = true
        @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @last_activity = @started_at
        @thread = Thread.new { accept_loop(srv) }
        self
      end

      def stop
        @running = false
        srv = @server
        @server = nil
        begin
          srv&.close
        rescue IOError
          nil
        end
        sockets = @mutex.synchronize do
          list = @clients.dup
          @clients.clear
          list
        end
        sockets.each do |sock|
          sock.close unless sock.closed?
        rescue IOError, SystemCallError
          nil
        end
        @thread&.join(1.0)
        @thread = nil
        begin
          File.delete(@socket_path)
        rescue Errno::ENOENT
          nil
        end
        true
      end

      def idle_exceeded?(now: Process.clock_gettime(Process::CLOCK_MONOTONIC))
        (now - @last_activity) >= @idle_timeout
      end

      private

      def clean_stale_socket
        return unless File.exist?(@socket_path)

        begin
          probe = UNIXSocket.new(@socket_path)
          probe.close
          raise "Daemon already running at #{@socket_path}"
        rescue Errno::ECONNREFUSED, Errno::ENOENT, Errno::ENOTSOCK
          # macOS says of a file that is no socket that it is none.
          File.delete(@socket_path) if File.exist?(@socket_path)
        end
      end

      def accept_loop(srv)
        while @running
          begin
            client = srv.accept
          rescue IOError, Errno::EBADF
            break
          end
          @mutex.synchronize { @clients << client }
          Thread.new(client) { |sock| handle_client(sock) }
        end
      end

      def handle_client(sock)
        while (line = sock.gets)
          @last_activity = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          req = JSON.parse(line)
          unless req.is_a?(Hash)
            safe_write(sock, { "ok" => false, "error" => "request must be a JSON object" })
            next
          end
          resp = dispatch(req)
          safe_write(sock, resp)
          break if req["op"] == "shutdown"
        end
      rescue JSON::ParserError
        safe_write(sock, { "ok" => false, "error" => "invalid json" })
      rescue IOError, SystemCallError
        nil
      ensure
        @mutex.synchronize { @clients.delete(sock) }
        begin
          sock.close unless sock.closed?
        rescue IOError
          nil
        end
      end

      def safe_write(sock, payload)
        sock.puts(JSON.generate(payload))
      rescue IOError, SystemCallError
        nil
      end

      def dispatch(req)
        op = req["op"].to_s
        sid = req["session_id"].to_s
        case op
        when "attach"
          count = @mutex.synchronize do
            list = (@sessions[sid] ||= [])
            list.size
          end
          { "ok" => true, "session_id" => sid, "count" => count }
        when "append"
          entry = req["entry"].to_s
          count = @mutex.synchronize do
            list = (@sessions[sid] ||= [])
            list << entry
            list.size
          end
          { "ok" => true, "session_id" => sid, "count" => count }
        when "history"
          items = @mutex.synchronize { (@sessions[sid] || []).dup }
          { "ok" => true, "session_id" => sid, "entries" => items }
        when "status"
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          {
            "ok" => true,
            "pid" => Process.pid,
            "uptime_s" => (now - @started_at).round(3),
            "sessions" => @mutex.synchronize { @sessions.size }
          }
        when "shutdown"
          Thread.new { stop }
          { "ok" => true }
        else
          { "ok" => false, "error" => "unknown op: #{op}" }
        end
      end
    end

    class Client
      def initialize(socket_path:)
        @socket_path = File.expand_path(socket_path)
        @socket = UNIXSocket.new(@socket_path)
      end

      def request(op, session_id: nil, entry: nil)
        payload = { "op" => op.to_s }
        payload["session_id"] = session_id if session_id
        payload["entry"] = entry if entry
        @socket.puts(JSON.generate(payload))
        raw = @socket.gets
        raise IOError, "daemon closed connection" unless raw

        JSON.parse(raw)
      end

      def close
        @socket.close unless @socket.closed?
      rescue IOError
        nil
      end
    end
  end
end
