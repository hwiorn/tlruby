# frozen_string_literal: true

require "json"
require "open3"
require "support/fake_llm"
require_relative "patience"

# Session files, and real exe/tlruby processes that write them.
module SessionFiles
  KILL_AT = File.expand_path("kill_at.rb", __dir__)
  TIMESTAMP = "2025-01-01T00:00:00.000Z"

  def header(cwd, id: "01890000-0000-7000-8000-000000000000", **fields)
    { type: "session", version: 3, id: id, timestamp: TIMESTAMP, cwd: cwd }.merge(fields)
  end

  # An entry as Pi writes one: its type, its place in the tree and +fields+.
  def entry(type, id, parent, **fields)
    { type: type, id: id, parentId: parent, timestamp: TIMESTAMP }.merge(fields)
  end

  def said(id, parent, role, text, **fields)
    content = [{ type: "text", text: text }]
    defaults = if role == "assistant"
                 { api: "anthropic-messages", provider: "anthropic", model: "claude-opus-5-5", stopReason: "stop" }
               else
                 {}
               end
    entry("message", id, parent, message: { role: role, content: content, timestamp: 1 }.merge(defaults, fields))
  end

  def write_session(path, *records)
    File.write(path, records.map { |record| "#{JSON.generate(record)}\n" }.join)
    path
  end

  # The records of a session file, leaving out lines that are not JSON.
  def records(path)
    File.readlines(path).filter_map do |line|
      JSON.parse(line)
    rescue JSON::ParserError
      nil
    end
  end

  # The text of each message, whether its content is one string or blocks.
  def texts(messages)
    messages.map do |message|
      content = message.content
      content.is_a?(String) ? content : content.grep(TLRuby::LLM::Text).map(&:text).join
    end
  end

  # Where a session for +cwd+ goes under +home+, as Pi lays it out.
  def session_folder(home, cwd)
    name = "--#{File.realpath(cwd).delete_prefix("/").tr("/\\:", "-")}--"
    File.join(home, ".tlruby", "agent", "sessions", name)
  end

  def session_files(home) = Dir.glob(File.join(home, ".tlruby", "agent", "sessions", "*", "*.jsonl")).sort

  def environment(url, home, at: nil)
    env = FakeLLM.environment(url, home)
    return env unless at

    env.merge("KILL_AT" => at, "RUBYOPT" => "#{ENV.fetch("RUBYOPT", "")} -r#{KILL_AT}")
  end

  # Runs the real command and returns its output, errors and status.
  def tlruby(url, home, *args, at: nil, **options)
    out, err, status = Open3.capture3(environment(url, home, at: at), FakeLLM::EXE, *args,
                                      stdin_data: "", binmode: true, **options)
    [out.force_encoding(Encoding::UTF_8), err.force_encoding(Encoding::UTF_8), status]
  end

  # The tool results the model was sent in the last message of +request+ that
  # has any.
  def tool_results(request)
    request.json.fetch("messages").reverse_each do |message|
      found = Array(message["content"]).grep(Hash).select { |block| block["type"] == "tool_result" }
      return found unless found.empty?
    end
    []
  end

  def wait_until(seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Patience.patient(seconds)
    until yield
      flunk "waited #{seconds} s in vain" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.005
    end
  end

  # Ends a process this test started and collects it.
  def finish(pid)
    Process.kill(:KILL, pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    # It had ended and been collected already.
  end

  # Runs the block in a forked process with its own limits and umask, and
  # returns what it wrote to the pipe.
  def apart
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.write(yield.to_s)
      writer.close
      exit!(0)
    rescue StandardError => error
      writer.write("#{error.class}: #{error.message}")
      writer.close
      exit!(1)
    end
    writer.close
    output = reader.read
    Process.wait(pid)
    output
  end
end
