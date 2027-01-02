# frozen_string_literal: true

require "json"

module TLRuby
  module PTC
    # Framed JSON-over-pipe worker executed in a bounded Ruby subprocess.
    module Worker
      class Sandbox
        def initialize(read_io, write_io)
          @read_io = read_io
          @write_io = write_io
          @seq = 0
        end

        def call_tool(name, arguments = {})
          @seq += 1
          @write_io.puts(JSON.generate({ "type" => "tool_call", "id" => @seq, "name" => name.to_s, "arguments" => arguments }))
          @write_io.flush
          line = @read_io.gets
          raise "parent closed tool channel" unless line

          reply = JSON.parse(line)
          raise "invalid tool reply" unless reply.is_a?(Hash)
          raise reply["error"].to_s if reply["error"]

          reply["result"]
        end
        # @dynamic tool
        alias tool call_tool

        def run_code(code)
          eval(code, binding, "(ptc)", 1)
        end
      end

      def self.main
        read_io = $stdin.dup
        write_io = $stdout.dup
        read_io.sync = true
        write_io.sync = true
        $stdin.reopen(File::NULL, "r")
        $stdout.reopen(File::NULL, "w")
        begin
          line = read_io.gets
          return unless line

          payload = JSON.parse(line)
          code = payload.is_a?(Hash) ? payload["code"].to_s : ""
          sandbox = Sandbox.new(read_io, write_io)
          value = sandbox.run_code(code)
          write_io.puts(JSON.generate({ "type" => "result", "ok" => true, "value" => value }))
          write_io.flush
        rescue Exception => error # rubocop:disable Lint/RescueException
          write_io.puts(JSON.generate({ "type" => "result", "ok" => false, "error" => "#{error.class}: #{error.message}" }))
          write_io.flush
        ensure
          read_io.close unless read_io.closed?
          write_io.close unless write_io.closed?
        end
      end
    end
  end
end

TLRuby::PTC::Worker.main if $PROGRAM_NAME == __FILE__
