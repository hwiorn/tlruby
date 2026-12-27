# frozen_string_literal: true

# A synthetic MCP server on standard input and output, for the tests only. Run
# as a program with --spec FILE, it answers as the JSON of FILE says and writes
# every message it gets to the log the spec names. Required, it writes the
# configuration that starts it and reads that log back.
require "json"

module McpServer
  PROGRAM = File.expand_path(__FILE__)

  # As if the user had previously allowed just these final arguments. The
  # fixture never answers permission requests from the conversation itself.
  def self.grant(cwd, folder, name, arguments)
    require "tlruby"
    require "tlruby/tools/policy"
    policy = TLRuby::Tools::Policy.new(cwd: cwd, folder: folder, session_id: "fixture",
                                       confirm: ->(*) { :always })
    call = TLRuby::LLM::ToolCall.new(id: "fixture", name: name, arguments: arguments)
    granted = policy.permit(call, nil)
    raise "grant refused: #{granted}" unless granted.is_a?(TLRuby::Tools::Policy::Permit)
  end

  # A tool definition as tools/list carries it.
  def self.tool(name, description: "#{name} of the fake server", schema: nil)
    schema ||= { "type" => "object", "properties" => { "say" => { "type" => "string" } }, "required" => ["say"] }
    { "name" => name, "description" => description, "inputSchema" => schema }
  end

  # Writes +dir+/mcp.json, in Pi's format, with one entry for each server, and
  # returns the path of each server's log by name. A server is a Hash with
  # "tools" (definitions, sent as they are), and optionally "delays" (seconds
  # by method), "stderr" (a line written at start) and "args" (further literal
  # arguments of the command). The specs and logs are kept in +dir+.
  def self.configure(dir, servers)
    require "rbconfig"
    require "fileutils"
    FileUtils.mkdir_p(dir)
    logs = {}
    entries = servers.to_h do |name, server|
      spec = File.join(dir, "mcp-#{name}.spec.json")
      logs[name] = File.join(dir, "mcp-#{name}.log")
      File.write(spec, JSON.generate(server.except("args").merge("log" => logs[name])))
      [name, { "command" => RbConfig.ruby, "args" => [PROGRAM, "--spec", spec, *server.fetch("args", [])] }]
    end
    File.write(File.join(dir, "mcp.json"), JSON.generate("mcpServers" => entries))
    logs
  end

  # The events of a log: {"event" => "start", "pid", "argv"}, then
  # {"event" => "message", "message"} for each line received, then
  # {"event" => "exit", "reason" => "eof" or "term"}. Empty when the server was
  # never started.
  def self.events(log)
    File.exist?(log) ? File.readlines(log, chomp: true).map { |line| JSON.parse(line) } : []
  end

  def self.messages(log, method = nil)
    all = events(log).filter_map { |event| event["message"] }
    method ? all.select { |message| message["method"] == method } : all
  end

  def self.running?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  # Kills, by process id, what a failed test left running of its own servers.
  def self.reap(logs)
    logs.each do |log|
      events(log).select { |event| event["event"] == "start" }.each do |event|
        Process.kill(:KILL, event["pid"]) if running?(event["pid"])
      rescue Errno::ESRCH
        # It ended between the look and the signal.
      end
    end
  end

  # The server itself.
  class Session
    def initialize(spec, argv)
      @spec = spec
      @argv = argv
    end

    def run
      record("event" => "start", "pid" => Process.pid, "argv" => @argv)
      $stderr.puts(@spec["stderr"]) if @spec["stderr"]
      trap(:TERM) do
        File.write(@spec.fetch("log"), "#{JSON.generate("event" => "exit", "reason" => "term")}\n", mode: "a")
        exit!(0)
      end
      $stdout.sync = true
      $stdin.each_line { |line| take(JSON.parse(line)) }
      record("event" => "exit", "reason" => "eof")
    end

    private

    def record(event) = File.write(@spec.fetch("log"), "#{JSON.generate(event)}\n", mode: "a")

    def take(message)
      record("event" => "message", "message" => message)
      return unless message.key?("id") && message.key?("method")

      sleep(@spec.dig("delays", message["method"]) || 0)
      $stdout.puts(JSON.generate({ "jsonrpc" => "2.0", "id" => message["id"] }.merge(answer(message))))
    end

    def answer(message)
      params = message["params"] || {}
      case message["method"]
      when "initialize"
        { "result" => { "protocolVersion" => params["protocolVersion"], "capabilities" => { "tools" => {} },
                        "serverInfo" => { "name" => "fake", "version" => "1" } } }
      when "tools/list" then { "result" => { "tools" => @spec.fetch("tools") } }
      when "tools/call" then { "result" => { "content" => [{ "type" => "text", "text" => called(params) }] } }
      when "ping" then { "result" => {} }
      else { "error" => { "code" => -32_601, "message" => "Method not found" } }
      end
    end

    # What a call says back: which process ran it, and with what.
    def called(params)
      "child=#{Process.pid} tool=#{params["name"]} arguments=#{JSON.generate(params["arguments"])}"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  abort "usage: mcp_server.rb --spec FILE [argument ...]" unless ARGV[0] == "--spec" && ARGV[1]

  McpServer::Session.new(JSON.parse(File.read(ARGV[1])), ARGV.dup).run
end
