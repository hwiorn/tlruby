# frozen_string_literal: true

# What an approval request over ACP waits for, takes as an answer and shows.

require "test_helper"
require "async"
require "tlruby"
require "tlruby/acp/connection"
require "tlruby/acp/messages"
require "tlruby/agent/cancel"
require "support/acp_app"

class ApprovalConnectionTest < Minitest::Test
  # A client that takes every line, or none at all.
  class Output
    attr_reader :lines

    def initialize(stalled: false)
      @stalled = stalled
      @lines = []
    end

    def write(line, key: nil)
      Thread::Queue.new.pop if @stalled

      @lines << line
    end

    def each_line = nil
  end

  class Log
    attr_reader :text

    def initialize = @text = +""

    def puts(line) = @text << line << "\n"
  end

  def setup
    @log = Log.new
    @cancel = TLRuby::Agent::Cancel.new
  end

  def connection(output = Output.new) = TLRuby::ACP::Connection.new(output, @log)

  def request(connection, seconds:, params: {})
    connection.request("session/request_permission", params, cancel: @cancel, seconds: seconds)
  end

  class NullHandler
    def request(_name, _params, _id) = nil
    def notification(_name, _params) = nil
  end

  def late_answer(connection, id = 1)
    line = JSON.generate({ jsonrpc: "2.0", id: id, result: { outcome: { outcome: "selected", optionId: "allow" } } })
    connection.send(:receive, "#{line}\n", NullHandler.new)
  end

  def assert_forgotten(connection)
    late_answer(connection)

    assert_includes @log.text, "not waiting for one"
  end

  def test_an_unanswered_request_expires_and_its_late_answer_is_ignored
    Sync do
      made = connection

      assert_equal :expired, request(made, seconds: 0.05)
      assert_forgotten(made)
    end
  end

  def test_a_cancel_ends_the_wait_while_the_request_cannot_be_sent
    Sync do
      made = connection(Output.new(stalled: true))
      Async do
        sleep 0.02
        @cancel.abort!
      end

      assert_equal :cancelled, Async::Task.current.with_timeout(2) { request(made, seconds: 30) }
      assert_forgotten(made)
    end
  end

  def test_the_deadline_covers_the_sending
    Sync do
      made = connection(Output.new(stalled: true))

      assert_equal :expired, Async::Task.current.with_timeout(2) { request(made, seconds: 0.05) }
      assert_forgotten(made)
    end
  end

  def test_nothing_is_sent_when_no_time_is_left_or_the_turn_was_cancelled
    Sync do
      output = Output.new
      made = connection(output)

      assert_equal :expired, request(made, seconds: 0)
      @cancel.abort!
      assert_equal :cancelled, request(made, seconds: 30)
      assert_empty output.lines
    end
  end

  def test_a_request_that_cannot_be_written_is_not_waited_for
    Sync do
      made = connection

      assert_raises(JSON::GeneratorError, EncodingError) { request(made, seconds: 30, params: { text: "\xff" }) }
      assert_forgotten(made)
    end
  end

  def test_an_answer_with_an_error_field_approves_nothing
    selected = { "outcome" => { "outcome" => "selected", "optionId" => "allow" } }
    offered = TLRuby::ACP::Messages::CONFIRM_OPTIONS

    [nil, false, {}, { "message" => "no" }].each do |error|
      answer = { "id" => 1, "result" => selected, "error" => error }

      assert_equal :deny, TLRuby::ACP::Messages.chosen(answer, offered), error.inspect
      refute_nil TLRuby::ACP::Messages.refusal(answer), error.inspect
    end
    assert_nil TLRuby::ACP::Messages.refusal({ "id" => 1, "result" => selected })
  end

  def test_an_expired_request_says_that_no_answer_came
    assert_equal :deny, TLRuby::ACP::Messages.chosen(:expired, TLRuby::ACP::Messages::CONFIRM_OPTIONS)
    assert_match(/no answer .*in time/, TLRuby::ACP::Messages.refusal(:expired))
  end

  def test_the_request_shows_the_whole_call_with_keys_masked_and_controls_visible
    key = "sk-approval-secret-123456789"
    TLRuby::KeyMask::SHARED.add(key)
    arguments = { "command" => "echo #{key}\nrm \u007F\u202Ex", "timeout" => 5 }
    call = TLRuby::LLM::ToolCall.new(id: "t1", name: "bash", arguments: arguments.dup)

    sent = TLRuby::ACP::Messages.permission("s", "t1", "Reason: it changes something.", call)
    title, raw = sent[:toolCall].values_at(:title, :rawInput)

    assert title.start_with?("Reason: it changes something.\n\nbash\n"), title
    assert_includes title, 'command: "echo [redacted]\nrm <U+007F><U+202E>x"'
    assert_includes title, "\ntimeout: 5"
    refute_includes JSON.generate(sent), key
    assert_equal({ "command" => "echo [redacted]\nrm \u007F\u202Ex", "timeout" => 5 }, raw)
    assert_equal arguments, call.arguments
  end

  # A harmless phrase that stands in for a key the client must never be shown.
  PHRASE = "violet squash"

  # Runs one turn in a real ACP child that knows PHRASE as its key, and in which
  # the model makes the one +call+. Approval requests are answered "allow".
  # Yields the folder the tool worked in and everything the client was sent.
  def acp_turn(call)
    Dir.mktmpdir("tlruby-acp-mask") do |folder|
      home, work = %w[home work].map { |name| File.join(folder, name).tap { |path| Dir.mkdir(path) } }
      replies = [FakeLLM.tool_events(call), FakeLLM.text_events("done")].map { |events| FakeLLM.reply(events) }
      FakeLLM.run(*replies) do |url, _server|
        app = ACPApp.new(url, home, env: { "ANTHROPIC_API_KEY" => PHRASE })
        app.initialize!
        turn_to_end(app, app.prompt(app.new_session(work), "go"))
        assert_empty app.violations
        yield work, app.messages
      ensure
        app&.close
      end
    end
  end

  def turn_to_end(app, prompt)
    loop do
      message = app.read
      break if message["id"] == prompt && !message.key?("method")
      next unless message["method"] == "session/request_permission"

      app.answer(message["id"], { outcome: { outcome: "selected", optionId: "allow" } })
    end
  end

  def surfaces(messages)
    messages.filter_map do |message|
      params = message["params"]
      case message["method"]
      when "session/request_permission" then ["request_permission", params]
      when "session/update"
        update = params["update"]
        next unless update["toolCallId"]

        [[update["sessionUpdate"], update["status"]].compact.join(" "), update]
      end
    end
  end

  def assert_phrase_hidden(shown)
    leaked = shown.filter_map { |surface, payload| surface if JSON.generate(payload).include?(PHRASE) }

    assert_empty leaked, "the key phrase reached these ACP surfaces"
  end

  def test_a_command_is_shown_with_the_key_masked_while_it_runs_unchanged
    command = "echo #{PHRASE} visible-words > made.txt; cat made.txt"

    acp_turn(["call_1", "bash", { "command" => command }]) do |work, messages|
      assert_equal "#{PHRASE} visible-words\n", File.read(File.join(work, "made.txt"))

      shown = surfaces(messages)
      assert_phrase_hidden(shown)

      masked = command.sub(PHRASE, TLRuby::KeyMask::HIDDEN)
      pending = shown.assoc("tool_call pending").fetch(1)

      assert_equal({ "command" => masked }, pending["rawInput"])
      assert_includes pending["title"], "visible-words"
      assert_includes pending["title"], TLRuby::KeyMask::HIDDEN
      assert_includes JSON.generate(shown.assoc("tool_call_update completed")), "visible-words"
    end
  end

  def test_a_written_file_is_shown_with_the_key_masked_and_keeps_its_content
    content = "first line\n#{PHRASE} visible-words\n"

    acp_turn(["call_1", "write", { "path" => "notes.txt", "content" => content }]) do |work, messages|
      assert_equal content, File.read(File.join(work, "notes.txt"))

      shown = surfaces(messages)
      assert_phrase_hidden(shown)

      masked = content.sub(PHRASE, TLRuby::KeyMask::HIDDEN)
      pending = shown.assoc("tool_call pending").fetch(1)
      completed = shown.assoc("tool_call_update completed").fetch(1)
      diff = completed["content"].find { |block| block["type"] == "diff" }

      assert_equal({ "path" => "notes.txt", "content" => masked }, pending["rawInput"])
      assert_equal masked, diff["newText"]
    end
  end
end
