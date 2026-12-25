# frozen_string_literal: true

require "fileutils"
require "support/session_files"

# Sessions on disk for a run of tlruby to find.
module SavedSessions
  include SessionFiles

  # Writes a session of one question and its answer for +project+ under +home+.
  def saved_session(home, project, id:, asked:, answer:, name: nil)
    folder = session_folder(home, project)
    FileUtils.mkdir_p(folder, mode: 0o700)
    records = [header(File.realpath(project), id: id),
               entry("message", "u1", nil, message: spoken_by("user", asked)),
               entry("message", "a1", "u1", message: spoken_by("assistant", answer, stopReason: "stop",
                                                              provider: "anthropic", model: "claude-opus-5-5",
                                                              api: "anthropic-messages"))]
    records << entry("session_info", "n1", "a1", name: name) if name
    write_session(File.join(folder, "2025-01-01T00-00-00-000Z_#{id.tr("^A-Za-z0-9-", "_")}.jsonl"), *records)
  end

  def spoken_by(role, text, **fields) = { role: role, content: [{ type: "text", text: text }], timestamp: 1, **fields }
end
