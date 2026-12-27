# frozen_string_literal: true

require "json"
require "open3"
require "acp/sdk"
require_relative "acp_schema"
require_relative "fake_llm"
require_relative "patience"

# The editor's end of `tlruby --acp`: a real process and its pipes. Every line
# tlruby writes is kept and checked against the official schema, and the same
# object is what the acp-sdk client reads from and writes to.
class ACPApp
  PATIENCE = Patience.patient(10)

  # Lines tlruby wrote, and lines sent to it.
  attr_reader :received, :sent, :process

  def initialize(url, home, env: {}, command: FakeLLM::EXE, args: ["--acp"])
    @stdin, @stdout, stderr, @process = Open3.popen3(FakeLLM.environment(url, home, env), command, *args, chdir: home)
    [@stdin, @stdout].each(&:binmode)
    @stdin.sync = true
    @received = []
    @sent = []
    @errors = +""
    @error_reader = Thread.new do
      stderr.each_line { |line| @errors << line.force_encoding(Encoding::UTF_8).scrub }
    end
    @stderr = stderr
    @next_id = 0
    @readers = []
  end

  def errors = @errors.dup

  # --- what Transport::Stdio of acp-sdk uses ---

  def each_line
    while (line = read_line(nil))
      yield line
    end
  rescue IOError
    # The test closed the pipes.
  end

  def write(text)
    @sent << text.dup
    @stdin.write(text)
  end

  def flush = @stdin.flush

  # An acp-sdk client over these pipes. +permission+ answers approval requests.
  def client(permission: ->(_request) { raise "this test expects no approval request" }, capabilities: nil)
    connection = ACP::ClientConnection.build(
      transport: ACP::Transport::Stdio.new(input: self, output: self), permission: permission,
      logger: Logger.new
    )
    @readers << connection.start
    reply = connection.connect(ACP::Types::InitializeRequest.new(protocol_version: 1,
                                                                 client_capabilities: capabilities))
    raise "agent did not answer initialize: #{reply.message}" if reply.is_a?(ACP::RequestError)

    connection
  end

  # --- a client that sends whatever it is told to ---

  # One line of tlruby's, parsed, or nil when it closed its stdout.
  def read(patience = PATIENCE)
    line = read_line(patience)
    line && JSON.parse(line)
  end

  # Reads until a message the block accepts, and returns it.
  def read_until(patience = PATIENCE)
    loop do
      message = read(patience) or raise "tlruby closed its output; stderr: #{errors}"
      return message if yield message
    end
  end

  def response_to(id, patience = PATIENCE)
    read_until(patience) { |message| message["id"] == id && !message.key?("method") }
  end

  # Allows once, in whatever order they come, the approval requests a test
  # expects, each given as [session, tool call id, arguments]. Any other one
  # fails the test.
  def consent(*expected)
    left = expected.dup
    until left.empty?
      asked = read_until { |message| message["method"] == "session/request_permission" }
      found = [asked.dig("params", "sessionId"), *asked.dig("params", "toolCall").values_at("toolCallId", "rawInput")]
      at = left.index(found) or raise "unexpected approval request: #{found}"
      left.delete_at(at)
      answer(asked.fetch("id"), { outcome: { outcome: "selected", optionId: "allow" } })
    end
  end

  def raw(line)
    write("#{line}\n")
  end

  def notify(method, params) = raw(JSON.generate({ jsonrpc: "2.0", method: method, params: params }))

  # Sends a request and returns its id.
  def ask(method, params)
    id = (@next_id += 1)
    raw(JSON.generate({ jsonrpc: "2.0", id: id, method: method, params: params }))
    id
  end

  def answer(id, result) = raw(JSON.generate({ jsonrpc: "2.0", id: id, result: result }))

  def call(method, params) = response_to(ask(method, params))

  def initialize!(capabilities = {})
    call("initialize", { protocolVersion: 1, clientCapabilities: capabilities })
  end

  def new_session(cwd, servers = [])
    call("session/new", { cwd: cwd, mcpServers: servers }).fetch("result").fetch("sessionId")
  end

  def prompt(session, text)
    ask("session/prompt", { sessionId: session, prompt: [{ type: "text", text: text }] })
  end

  # --- what was said ---

  def messages = @received.map { |line| JSON.parse(line) }

  def updates(session = nil)
    messages.filter_map do |message|
      next unless message["method"] == "session/update"

      message["params"]["update"] if session.nil? || message["params"]["sessionId"] == session
    end
  end

  def texts(kind = "agent_message_chunk", session = nil)
    updates(session).filter_map { |update| update.dig("content", "text") if update["sessionUpdate"] == kind }
  end

  # Where the schema is broken, over everything tlruby wrote.
  def violations(schema = ACPSchema.new)
    asked = @sent.map { |line| parsed(line) }.grep(Hash).select { |sent| sent["method"] }
    methods = asked.to_h { |sent| [sent["id"], sent["method"]] }
    @received.flat_map do |line|
      message = parsed(line)
      next ["not a line of JSON: #{line[0, 200].inspect}"] unless message && line.end_with?("\n")

      schema.problems(message, asked: methods[message["id"]]).map { |problem| "#{problem} in #{line[0, 300]}" }
    end
  end

  # Closes tlruby's input and waits for it to end. Returns its exit status.
  def close(patience = PATIENCE)
    @stdin.close unless @stdin.closed?
    status = finished(patience)
    @error_reader.join(Patience.patient(1))
    @readers.each { |reader| reader.join(Patience.patient(1)) }
    [@stdout, @stderr].each { |io| io.close unless io.closed? }
    status
  end

  def hang_up = @stdout.close

  private

  # The exit status, or nil after killing a tlruby that did not end in time.
  def finished(patience)
    return @process.value if @process.join(patience)

    Process.kill(:KILL, @process.pid)
    @process.join
    nil
  end

  def read_line(patience)
    @stdout.timeout = patience
    line = @stdout.gets
    return nil unless line

    line.force_encoding(Encoding::UTF_8)
    @received << line
    line
  end

  def parsed(line)
    JSON.parse(line)
  rescue JSON::ParserError
    nil
  end

  # acp-sdk logs what it cannot read, which fails the test that caused it.
  class Logger
    def warn(message) = Kernel.warn("acp-sdk: #{message}")
    alias error warn
    alias info warn

    def debug(_message) = nil
  end
end
