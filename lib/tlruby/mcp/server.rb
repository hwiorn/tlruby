# frozen_string_literal: true

require_relative "client"
require_relative "launch"
require_relative "status"

module TLRuby
  module MCP
    # Each transport belongs to one server of one conversation. A retry may
    # restore availability but must never replay a possibly completed call.
    class Server
      # @dynamic launch
      attr_reader :launch

      def initialize(launch, folder, warnings, &valid)
        @launch = launch
        @folder = folder
        @warnings = warnings
        @valid = valid
        @lock = Thread::Mutex.new
        @state = :connecting
        @client = nil #: Client?
        @catalog = {} #: Hash[String, definition]
        @error = nil #: String?
        @worker = nil #: Thread?
      end

      def start
        @worker = Thread.new { open(false) }
      end

      def wait(seconds)
        @worker&.join(seconds) if seconds.positive?
      end

      def status
        @lock.synchronize do
          Status.new(@launch.name, @launch.source, @state, @catalog.keys, @error, @launch.http?)
        end
      end

      def catalog = @lock.synchronize { @catalog }

      def close
        client, worker = @lock.synchronize do
          @state = :closed
          [@client, @worker] #: [Client?, Thread?]
        end
        client&.close
        worker&.join
      end

      def call(name, spec, arguments, signal)
        client = @lock.synchronize { @client if @state == :connected && @catalog[name] == spec }
        return Tools::Result.text("MCP tool unavailable or changed", is_error: true) unless client

        request(client, name, arguments, signal)
      end

      private

      def request(client, name, args, signal)
        task = Thread.new do
          Thread.current.report_on_exception = false
          client.call(name, args) do
            @valid.call && !signal&.aborted? && @lock.synchronize { @state == :connected && @client.equal?(client) }
          end
        end
        begin
          until task.join(0.01)
            if signal&.aborted?
              recover(client, false)
              return Tools::Result.text("Operation aborted", is_error: true)
            end
          end
          task.value
        rescue LoginRequired
          recover(client, true)
          Tools::Result.text(login_hint, is_error: true)
        rescue IOError, SystemCallError
          recover(client, false)
          Tools::Result.text("MCP connection lost; the call was not retried", is_error: true)
        rescue Failure
          Tools::Result.text("MCP tool request failed", is_error: true)
        ensure
          task.kill if task.alive?
        end
      end

      def login_hint
        return "Use /mcp to log in to #{@launch.name} for this project." if @launch.source == "project"

        "Run tlruby mcp login #{@launch.name} to log in."
      end

      def recover(client, login)
        @lock.synchronize do
          return unless @client.equal?(client) && @state == :connected

          @state = :connecting
          @worker = Thread.new do
            client.close
            if login
              fail_with(:needs_login, login_hint)
            else
              open(true)
            end
          end
        end
      end

      def open(retrying)
        attempts = retrying ? [0.1, 0.3, 0.6] : [0.0]
        attempts.each do |delay|
          sleep delay if delay.positive?
          return if @lock.synchronize { @state == :closed }

          begin
            connect
            return
          rescue IOError, SystemCallError
            next
          end
        end
        fail_with(:failed, "Connection failed")
      rescue LoginRequired
        fail_with(:needs_login, login_hint)
      rescue Failure, SystemCallError, ArgumentError
        fail_with(:failed, "Server not available")
      end

      def connect
        raise Failure, "Launch inputs changed" unless @valid.call

        client = Client.new(@launch.connect(@folder))
        keep = false
        begin
          @lock.synchronize do
            return if @state == :closed

            @client = client
          end
          catalog = client.discover
          @lock.synchronize do
            return if @state == :closed

            @catalog = catalog
            @state = :connected
          end
          keep = true
        ensure
          client.close unless keep
        end
      end

      def fail_with(state, reason)
        @lock.synchronize do
          return if @state == :closed

          @state = state
          @error = reason
          @warnings << "MCP server #{@launch.name} is not connected: #{reason}"
        end
      end
    end
  end
end
