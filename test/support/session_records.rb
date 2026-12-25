# frozen_string_literal: true

# Writes session files as tlruby and Pi write them: one compact JSON object to a
# line, "type" first.

require "fileutils"
require "json"

module SessionRecords
  STAMP = "2025-01-01T00:00:00.000Z"

  def head(id, cwd: "/work") = { "type" => "session", "version" => 3, "id" => id, "timestamp" => STAMP, "cwd" => cwd }

  def record(type, id, parent, **fields)
    { "type" => type, "id" => id, "parentId" => parent, "timestamp" => STAMP }.merge(fields.transform_keys(&:to_s))
  end

  def spoken(id, parent, role, content, **fields)
    record("message", id, parent, message: { "role" => role, "content" => content }.merge(fields.transform_keys(&:to_s)))
  end

  def words(text) = [{ "type" => "text", "text" => text }]

  def write_records(path, *records, at: nil)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, records.map { |one| "#{JSON.generate(one)}\n" }.join)
    File.utime(at, at, path) if at
    path
  end

  # A session of one question, named after it when +name+ is given.
  def write_talk(folder, id, question, name: nil, at: nil, cwd: "/work")
    records = [head(id, cwd: cwd), spoken("u1", nil, "user", words(question)),
               spoken("a1", "u1", "assistant", words("answer"), stopReason: "stop")]
    records << record("session_info", "n1", "a1", name: name) if name
    write_records(File.join(folder, "#{id}.jsonl"), *records, at: at)
  end
end
