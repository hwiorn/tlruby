# frozen_string_literal: true

require "test_helper"
require "support/session_files"
require "tlruby/llm/message"
require "tlruby/session/store"

# Cases marked "Pi:" are ported from packages/coding-agent/test/session-manager
# (file-operations, migration, save-entry, build-context) at 9d2e941.
class SessionStoreTest < Minitest::Test
  include SessionFiles

  Store = TLRuby::Session::Store
  LLM = TLRuby::LLM
  ISO = /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/

  def setup
    @dir = Dir.mktmpdir("tlruby-session")
    @path = File.join(@dir, "session.jsonl")
    @warnings = StringIO.new
    @stores = []
  end

  def teardown
    @stores.each(&:close)
    File.chmod(0o700, *Dir.glob(File.join(@dir, "**", "*/")))
    FileUtils.rm_rf(@dir)
  end

  def open_session(path = @path)
    store = Store.open(path, cwd: @dir, warnings: @warnings)
    @stores << store
    store
  end

  def reopen(store)
    store.close
    open_session(store.path)
  end

  def user(text) = LLM::UserMessage.new(content: [LLM::Text.new(text)])

  def answer(*content, stop: "stop")
    message = LLM::AssistantMessage.new(model: "claude-opus-5-5", content: content, stop_reason: stop)
    message.usage.input = 12
    message.usage.output = 5
    message
  end

  def call(id, name = "bash") = LLM::ToolCall.new(id: id, name: name, arguments: { "command" => "true" })

  def result(id, text = "ok", name: "bash", **options)
    LLM::ToolResultMessage.new(tool_call_id: id, tool_name: name, content: [LLM::Text.new(text)], **options)
  end

  def conversation(store, *messages)
    store.start(provider: "anthropic", model: "claude-opus-5-5")
    messages.each { |message| store.record(message) }
    store
  end

  # Pi: "returns empty array for non-existent file", "does not create a file for
  # setup-only entries".
  def test_a_new_session_writes_nothing_until_something_is_said
    store = conversation(open_session)

    refute_path_exists @path
    assert_empty store.messages
  end

  # Pi: "creates the file when the first user message is appended".
  def test_the_first_message_writes_the_records_pi_writes
    conversation(open_session, user("hi"), answer(LLM::Text.new("hello")))

    head, model, thinking, first, second = records(@path)
    assert_equal ["session", 3, @dir], head.values_at("type", "version", "cwd")
    assert_equal %w[type version id timestamp cwd], head.keys
    assert_match(/\A\h{8}-\h{4}-7\h{3}-\h{4}-\h{12}\z/, head["id"])
    assert_equal ["model_change", nil, "anthropic", "claude-opus-5-5"],
                 model.values_at("type", "parentId", "provider", "modelId")
    assert_equal ["thinking_level_change", model["id"], "off"],
                 thinking.values_at("type", "parentId", "thinkingLevel")
    assert_equal %w[type id parentId timestamp message], first.keys
    assert_equal thinking["id"], first["parentId"]
    assert_equal first["id"], second["parentId"]
    [model, thinking, first, second].each do |written|
      assert_match(/\A\h{8}\z/, written["id"])
      assert_match ISO, written["timestamp"]
    end
    assert_equal ["user", [{ "type" => "text", "text" => "hi" }]], first["message"].values_at("role", "content")
    assert_kind_of Integer, first.dig("message", "timestamp")
    assert_equal %w[input output cacheRead cacheWrite totalTokens cost], second.dig("message", "usage").keys
    assert_equal %w[input output cacheRead cacheWrite total], second.dig("message", "usage", "cost").keys
    assert_equal 17, second.dig("message", "usage", "totalTokens")
  end

  # Pi: "appends without rewriting after the file has been created".
  def test_later_messages_are_appended_and_earlier_lines_are_not_rewritten
    store = conversation(open_session, user("one"))
    before = File.binread(@path)
    inode = File.stat(@path).ino

    store.record(answer(LLM::Text.new("two")))

    assert File.binread(@path).start_with?(before)
    assert_equal inode, File.stat(@path).ino
  end

  # Pi: "truncates and rewrites empty file with valid header", "subsequent loads
  # of initialized empty file work correctly".
  def test_an_empty_session_is_given_a_header_and_opens_with_no_messages
    File.write(@path, "")
    store = open_session

    assert_equal ["session"], records(@path).map { |record| record["type"] }
    assert_empty store.messages
    again = reopen(store)
    assert_equal records(@path).first["id"], again.id
    assert_empty again.messages
  end

  # Pi: "returns empty array for file without valid session header", "for
  # malformed JSON", "does not modify an unterminated non-session file", "throws
  # and preserves non-empty file without valid header".
  def test_a_file_that_is_not_a_session_is_refused_and_left_as_it_is
    ["{\"type\":\"message\",\"id\":\"1\"}\n", "not json\n", "{\"type\":\"event\",\"data\":\"x\"}\n",
     "{\"type\":\"message\",\"id\":\"1\"}", "{\"type\":\"session\",\"id\":7}\n", "[]\n"].each do |content|
      File.binwrite(@path, content)

      error = assert_raises(TLRuby::Session::Error) { open_session }
      assert_equal "Session file is not a valid tlruby session: #{@path}", error.message
      assert_equal content, File.binread(@path)
    end
  end

  # Pi: "skips malformed lines but keeps valid ones".
  def test_a_line_that_is_not_json_is_skipped_and_said
    write_session(@path, header(@dir), said("a1", nil, "user", "one"))
    File.write(@path, "not json\n", mode: "a")
    File.write(@path, "#{JSON.generate(said("a2", "a1", "assistant", "two"))}\n", mode: "a")

    store = open_session

    assert_equal %w[one two], texts(store.messages)
    assert_equal "warning: skipped 1 unreadable line in #{@path} (line 3)\n", @warnings.string
    assert_includes File.read(@path), "not json\n"
  end

  # What Pi does with a broken line in the middle of a chain: what hangs from the
  # lost entry no longer reaches what came before it.
  def test_history_behind_a_lost_line_is_left_out_and_said
    write_session(@path, header(@dir), said("a1", nil, "user", "one"))
    File.write(@path, "{\"type\":\"mess\n", mode: "a")
    File.write(@path, "#{JSON.generate(said("a3", "a2", "user", "three"))}\n", mode: "a")

    store = open_session

    assert_equal ["three"], texts(store.messages)
    assert_includes @warnings.string, "skipped 1 unreadable line"
    assert_includes @warnings.string, "the conversation before a missing entry is left out"
  end

  # Pi: "adds a newline after an unterminated valid record".
  def test_an_unterminated_valid_record_is_kept_and_closed_with_a_newline
    write_session(@path, header(@dir), said("a1", nil, "user", "one"))
    content = File.binread(@path)
    File.binwrite(@path, content.chomp)

    assert_equal ["one"], texts(open_session.messages)
    assert_equal content, File.binread(@path)
  end

  # Pi: "adds a newline after an unterminated malformed final fragment".
  def test_an_unterminated_fragment_is_dropped_and_the_next_record_has_its_own_line
    write_session(@path, header(@dir), said("a1", nil, "user", "one"))
    File.write(@path, "{\"type\":\"message\"", mode: "a")
    content = File.binread(@path)

    store = open_session

    assert_equal "#{content}\n", File.binread(@path)
    assert_equal ["one"], texts(store.messages)
    assert_includes @warnings.string, "skipped 1 unreadable line"
    store.record(answer(LLM::Text.new("two")))
    assert_equal %w[one two], texts(reopen(store).messages)
  end

  # Pi: "reads cwd from a session with leading blank lines", "leading malformed
  # lines", "a multi-buffer header".
  def test_the_header_is_found_after_blank_and_broken_lines
    ["\n  \n", "not json\n{broken json\n", ""].each do |prefix|
      File.write(@path, "#{prefix}#{JSON.generate(header("/stored/project", id: "a" * 8192))}\n")
      store = open_session

      assert_equal ["/stored/project", "a" * 8192], [store.cwd, store.id]
      store.close
    end
  end

  def test_hostile_content_never_breaks_a_load
    deep = "#{"[" * 100_000}#{"]" * 100_000}"
    hostile = [
      JSON.generate(said("h1", nil, "user", "x" * 5_000_000)),
      "{\"type\":\"message\",\"id\":\"h2\",\"parentId\":\"h1\",\"message\":#{deep}}",
      JSON.generate(entry("message", "h3", "h1", message: "text")),
      JSON.generate(entry("message", "h4", "h3", message: { role: "assistant", content: 5 })),
      JSON.generate(entry("message", "h5", "h4", message: { role: "user", content: [1, { type: "image" }] })),
      JSON.generate(entry("message", "h6", "h5", message: { role: 7 })),
      JSON.generate(entry("compaction", "h7", "h6", summary: 3, firstKeptEntryId: [])),
      JSON.generate(entry("context_edit", "h8", "h7", targetId: {}, replacement: 4)),
      "{\"type\":\"message\",\"id\":9,\"parentId\":{}}",
      "\u0000\u0000\u0000",
      "{\"type\":\"custom\",\"id\":\"h9\",\"parentId\":\"h8\",\"data\":\"\\u0000\"}",
      "{\"type\":\"message\",\"id\":\"h10\",\"parentId\":\"h9\",\"message\":{\"role\":\"user\",\"content\":\"\xff\xfe\"}}",
      "null", "\"session\"", "1e999999", ""
    ]
    File.binwrite(@path, "#{JSON.generate(header(@dir))}\n#{hostile.map { |line| "#{line.b}\n" }.join}")

    store = open_session

    messages = store.resume
    assert messages.all? { |message| message.content.is_a?(Array) || message.content.is_a?(String) }
    assert_includes @warnings.string, "unreadable line"
    assert_match(/left \d+ unreadable entr(y|ies) out of the conversation/, @warnings.string)
    store.record(user("after"))
    assert_equal "after", texts(reopen(store).messages).last
  end

  def test_a_cycle_of_parents_does_not_hang
    write_session(@path, header(@dir), said("a1", "a2", "user", "one"), said("a2", "a1", "user", "two"))

    assert_equal %w[one two], texts(open_session.messages)
  end

  def test_images_survive_a_reload
    store = conversation(open_session,
                         LLM::UserMessage.new(content: [LLM::Text.new("see"),
                                                        LLM::Image.new(data: "aGVsbG8=", mime_type: "image/png")]),
                         answer(call("t1", "read"), stop: "toolUse"),
                         LLM::ToolResultMessage.new(tool_call_id: "t1", tool_name: "read",
                                                    content: [LLM::Image.new(data: "d29ybGQ=", mime_type: "image/gif")],
                                                    details: { bytes: 5 }))

    written = records(@path).filter_map { |record| record["message"] }
    assert_equal({ "type" => "image", "data" => "aGVsbG8=", "mimeType" => "image/png" }, written[0]["content"][1])
    assert_equal({ "bytes" => 5 }, written[2]["details"])
    said, _, seen = reopen(store).messages
    assert_equal ["aGVsbG8=", "image/png"], [said.content[1].data, said.content[1].mime_type]
    assert_equal ["d29ybGQ=", "image/gif"], [seen.content[0].data, seen.content[0].mime_type]
  end

  # What a tool reports may hold what JSON cannot.
  def test_bytes_that_are_not_text_do_not_stop_the_record
    store = conversation(open_session, user("go"), answer(call("t1"), stop: "toolUse"))

    store.record(result("t1", "bad \xFF byte".b, details: { ratio: Float::NAN }))

    written = records(@path).last["message"]
    assert_equal ["bad \uFFFD byte", { "ratio" => nil }], [written.dig("content", 0, "text"), written["details"]]
  end

  # Pi: "saves custom entries and includes them in tree traversal".
  def test_unknown_entry_types_and_fields_are_kept_byte_for_byte
    write_session(@path, header(@dir, extra: { a: 1 }), said("a1", nil, "user", "one", mood: "calm"),
                  entry("hologram", "a2", "a1", beams: [1.5, nil]),
                  entry("custom", "a3", "a2", customType: "ext", data: { n: 1 }))
    content = File.binread(@path)

    store = open_session
    store.record(answer(LLM::Text.new("two")))

    assert File.binread(@path).start_with?(content)
    assert_equal "a3", records(@path).last["parentId"]
    assert_equal %w[one two], texts(store.messages)
    assert_equal %w[message hologram custom message], store.entries.map { |record| record["type"] }
  end

  # Pi: build-context "branches".
  def test_a_branched_conversation_continues_on_the_branch_of_the_last_entry
    write_session(@path, header(@dir), said("a1", nil, "user", "root"),
                  said("b1", "a1", "assistant", "left"), said("c1", "a1", "assistant", "right"),
                  said("c2", "c1", "user", "more"))

    store = open_session
    assert_equal %w[root right more], texts(store.messages)
    store.record(answer(LLM::Text.new("end")))
    assert_equal "c2", records(@path).last["parentId"]
  end

  # Pi: build-context "compaction", "keeps system messages out of the kept range".
  def test_a_compaction_stands_for_the_entries_before_the_kept_one
    write_session(@path, header(@dir), said("a1", nil, "user", "old"), said("a2", "a1", "assistant", "older"),
                  said("a3", "a2", "user", "kept"), said("a4", "a3", "system", "rules"),
                  entry("compaction", "a5", "a4", summary: "what happened", firstKeptEntryId: "a3",
                                                  tokensBefore: 10),
                  said("a6", "a5", "user", "new"))

    summary, *rest = texts(open_session.messages)
    assert_equal "The conversation history before this point was compacted into the following summary:\n\n" \
                 "<summary>\nwhat happened\n</summary>\n\n<tlruby-note>\nThis summary stands in for the earlier " \
                 "conversation. Do not redo work it reports as done. Read a file again before you edit it, as it " \
                 "may have changed. A later message of the user wins over the summary.\n</tlruby-note>", summary
    assert_equal %w[kept new], rest
  end

  # Pi: build-context "context edits".
  def test_context_edits_remove_and_replace_messages
    write_session(@path, header(@dir), said("a1", nil, "user", "drop"), said("a2", "a1", "user", "change"),
                  entry("context_edit", "a3", "a2", targetId: "a1", replacement: nil),
                  entry("context_edit", "a4", "a3", targetId: "a2", replacement: { content: "changed" }))

    assert_equal ["changed"], texts(open_session.messages)
  end

  # Pi: build-context "branch summary", "custom message"; messages.ts convertToLlm.
  def test_pi_s_other_message_kinds_reach_the_model_as_user_messages
    bash = { role: "bashExecution", command: "ls", output: "a\n", exitCode: 1, cancelled: false,
             truncated: false, timestamp: 1 }
    write_session(@path, header(@dir), said("a1", nil, "system", "rules"),
                  entry("custom_message", "a2", "a1", customType: "x", content: "injected", display: true),
                  entry("branch_summary", "a3", "a2", fromId: "a1", summary: "tried"),
                  entry("message", "a4", "a3", message: bash),
                  entry("message", "a5", "a4", message: bash.merge(excludeFromContext: true)))

    messages = open_session.messages

    assert_equal [LLM::UserMessage] * 3, messages.map(&:class)
    assert_equal ["injected",
                  "The following is a summary of a branch that this conversation came back from:\n\n" \
                  "<summary>\ntried</summary>",
                  "Ran `ls`\n```\na\n\n```\n\nCommand exited with code 1"], texts(messages)
    assert_empty @warnings.string
  end

  # Pi: build-context "tracks model from assistant message", "model change".
  def test_the_model_comes_from_the_branch
    change = entry("model_change", "a1", nil, provider: "openai", modelId: "gpt")
    write_session(@path, header(@dir), change)
    first = open_session
    assert_equal %w[openai gpt], first.model
    first.close

    write_session(@path, header(@dir), change, said("a2", "a1", "assistant", "hi"))
    assert_equal %w[anthropic claude-opus-5-5], open_session.model
  end

  # Pi: migration "adds id/parentId to v1 entries".
  def test_v1_and_v2_files_are_migrated_to_v3
    write_session(@path, { type: "session", id: "old", timestamp: TIMESTAMP, cwd: @dir },
                  { type: "message", timestamp: TIMESTAMP, message: { role: "user", content: "hi", timestamp: 1 } },
                  { type: "compaction", timestamp: TIMESTAMP, summary: "s", firstKeptEntryIndex: 1, tokensBefore: 1 },
                  { type: "message", timestamp: TIMESTAMP,
                    message: { role: "hookMessage", content: "hooked", timestamp: 2 }, extra: 1 })
    store = open_session

    head, first, compaction, hooked = records(@path)
    assert_equal 3, head["version"]
    assert_nil first["parentId"]
    assert_equal [first["id"], compaction["id"]], [compaction["parentId"], hooked["parentId"]]
    assert_equal first["id"], compaction["firstKeptEntryId"]
    refute compaction.key?("firstKeptEntryIndex")
    assert_equal ["custom", 1], [hooked.dig("message", "role"), hooked["extra"]]
    assert_equal ["hi", "hooked"], texts(store.messages).drop(1)
    store.close

    second = File.join(@dir, "v2.jsonl")
    write_session(second, header(@dir, version: 2),
                  entry("message", "a1", nil, message: { role: "hookMessage", content: "h", timestamp: 1 }))
    open_session(second)
    assert_equal [3, "custom"], [records(second)[0]["version"], records(second)[1].dig("message", "role")]
    assert_equal "a1", records(second)[1]["id"]
  end

  # Pi: migration "is idempotent".
  def test_a_current_file_is_not_rewritten
    write_session(@path, header(@dir), said("a1", nil, "user", "one"))
    before = [File.binread(@path), File.stat(@path).ino]

    reopen(open_session)

    assert_equal before, [File.binread(@path), File.stat(@path).ino]
  end

  def test_an_interrupted_migration_keeps_the_original
    write_session(@path, { type: "session", id: "old", timestamp: TIMESTAMP, cwd: @dir },
                  { type: "message", timestamp: TIMESTAMP,
                    message: { role: "user", content: "x" * 4000, timestamp: 1 } })
    original = File.binread(@path)

    outcome = apart do
      Signal.trap("XFSZ", "IGNORE")
      Process.setrlimit(:FSIZE, 1000)
      Store.open(@path, cwd: @dir, warnings: StringIO.new)
      "migrated"
    end

    assert_match(/\ATLRuby::Session::Error: cannot save the session/, outcome)
    assert_equal original, File.binread(@path)
    assert_equal ["x" * 4000], texts(open_session.messages)
  end

  # The branch is kept from one call to the next: every way it can change has to
  # show, and what a caller does with the list it was given must not.
  def interrupted_turn(store, *ids)
    conversation(store, user("go"), answer(*ids.map { |id| call(id) }, stop: "toolUse"))
    ids.each { |id| store.tool_started(call(id)) }
    store
  end

  def results(messages) = messages.grep(LLM::ToolResultMessage)

  def test_a_result_saved_as_it_ended_answers_its_call_in_a_reopened_session
    store = interrupted_turn(open_session, "t1", "t2", "t3")
    store.keep_result(result("t3", "third"))
    store.keep_result(result("t1", "first", is_error: true))
    store = reopen(store)

    answered = results(store.resume)

    assert_equal %w[t1 t2 t3], answered.map(&:tool_call_id), "the results are not in the order of the calls"
    assert_equal ["first", TLRuby::Session::Entry::STARTED, "third"], texts(answered)
    assert_equal [true, true, false], answered.map(&:is_error)
    assert_equal "warning: 1 tool call was interrupted and was not run again\n", @warnings.string
    assert_equal answered.map(&:tool_call_id), results(reopen(store).resume).map(&:tool_call_id)
  end

  def test_nothing_is_said_of_an_interruption_when_every_result_was_saved
    store = interrupted_turn(open_session, "t1", "t2")
    store.keep_result(result("t1", "first"))
    store.keep_result(result("t2", "second"))

    assert_equal %w[first second], texts(results(reopen(store).resume))
    assert_empty @warnings.string
  end

  # Some providers give every turn the same call ids.
  def test_a_saved_result_of_an_earlier_reply_answers_no_later_call
    store = interrupted_turn(open_session, "call_0")
    store.keep_result(result("call_0", "of the first turn"))
    store.record(result("call_0", "of the first turn"))
    store.record(answer(call("call_0"), stop: "toolUse"))

    answered = results(reopen(store).resume)

    assert_equal 2, answered.size
    refute_equal "of the first turn", texts(answered).last
  end

  def test_a_saved_result_that_cannot_be_read_counts_as_none
    store = interrupted_turn(open_session, "t1", "t2")
    kind = TLRuby::Session::Entry::TOOL_RESULT
    [{}, { "message" => "text" }, { "message" => { "role" => "user", "toolCallId" => "t1", "content" => [] } },
     { "message" => { "role" => "toolResult", "toolCallId" => "t2", "content" => 7 } }].each do |data|
      store.append(TLRuby::Session::Entry.custom(kind, data))
    end

    answered = results(reopen(store).resume)

    assert_equal [TLRuby::Session::Entry::STARTED] * 2, texts(answered)
  end

  # The turn goes on: the result is recorded as a message when all have ended.
  def test_a_result_that_cannot_be_saved_early_is_told_and_forgotten
    outcome = apart do
      Signal.trap("XFSZ", "IGNORE")
      warnings = StringIO.new
      store = interrupted_turn(Store.open(@path, cwd: @dir, warnings: warnings), "t1", "t2")
      before = store.branch
      room = Process.getrlimit(:FSIZE).last
      Process.setrlimit(:FSIZE, RUBY_PLATFORM.include?("darwin") ? 40 : File.size(@path) + 40, room)
      store.keep_result(result("t1", "x" * 100))
      Process.setrlimit(:FSIZE, room, room)
      "#{store.branch == before ? "forgotten" : "kept"}|#{warnings.string}"
    end

    assert_match(/\Aforgotten\|warning: a tool result was not saved early: cannot save the session to /, outcome)
  end

  def test_the_branch_follows_every_change_of_the_conversation
    store = conversation(open_session, user("one"), answer(LLM::Text.new("1")))
    said = -> { texts(store.messages) }
    given = store.branch
    given.clear

    assert_equal %w[one 1], said.call
    store.record(user("two"))
    assert_equal %w[one 1 two], said.call
    store.move_to(store.branch.fetch(-2)["id"])
    assert_equal %w[one 1], said.call
    store.record(user("three"))
    assert_equal %w[one 1 three], said.call
    store.move_to(nil)
    assert_empty store.branch
  end

  def test_the_branch_forgets_a_record_that_was_not_to_be_kept
    outcome = apart do
      Signal.trap("XFSZ", "IGNORE")
      store = conversation(Store.open(@path, cwd: @dir, warnings: StringIO.new), user("one"), answer(LLM::Text.new("1")))
      before = store.branch
      room = Process.getrlimit(:FSIZE).last
      Process.setrlimit(:FSIZE, RUBY_PLATFORM.include?("darwin") ? 40 : File.size(@path) + 40, room)
      begin
        store.append(TLRuby::Session::Entry.custom("note", { "text" => "x" * 100 }), keep: false)
        next "nothing was raised"
      rescue TLRuby::Session::Error
        Process.setrlimit(:FSIZE, room, room)
      end
      store.branch == before ? "forgotten" : "kept"
    end

    assert_equal "forgotten", outcome
  end

  # In a process of its own: the disk takes forty bytes of +said+ and then no
  # more, and has room again for what comes after it.
  def record_on_a_disk_that_was_full(said)
    apart do
      Signal.trap("XFSZ", "IGNORE")
      store = conversation(Store.open(@path, cwd: @dir, warnings: StringIO.new), user("one"), answer(LLM::Text.new("1")))
      room = Process.getrlimit(:FSIZE).last
      # The limit on a file's size is counted on Linux from the end an append
      # goes to, and on macOS from where the file was opened: from nothing, as
      # each record opens the file anew.
      Process.setrlimit(:FSIZE, RUBY_PLATFORM.include?("darwin") ? 40 : File.size(@path) + 40, room)
      begin
        store.record(said)
        next "nothing was raised"
      rescue TLRuby::Session::Error
        Process.setrlimit(:FSIZE, room, room)
      end
      store.record(user("three"))
      "saved"
    end
  end

  def test_a_reply_that_only_partly_fitted_is_finished_before_the_next_record_and_written_once
    assert_equal "saved", record_on_a_disk_that_was_full(answer(LLM::Text.new("two " * 40)))

    ids = File.readlines(@path).map { |line| JSON.parse(line).fetch("id") }
    assert_equal ids.uniq, ids
    assert_equal ["one", "1", "two " * 40, "three"], texts(open_session.messages)
  end

  # The message was not sent, so its sender has it still; the file does not.
  def test_a_message_that_only_partly_fitted_is_left_as_a_line_of_its_own_and_not_written_again
    assert_equal "saved", record_on_a_disk_that_was_full(user("two " * 40))

    assert_equal %w[one 1 three], texts(open_session.messages)
    refute_includes File.read(@path), "two " * 40
  end

  def test_an_unreadable_line_survives_a_migration
    File.write(@path, "#{JSON.generate({ type: "session", id: "old", cwd: @dir })}\nnot json\n")

    open_session

    assert_equal "not json\n", File.readlines(@path)[1]
  end

  def test_a_read_only_folder_is_refused_before_anything_is_written
    folder = File.join(@dir, "locked")
    Dir.mkdir(folder, 0o500)

    error = assert_raises(TLRuby::Session::Error) { open_session(File.join(folder, "s.jsonl")) }

    assert_match(/\Acannot save the session to #{folder}.*Permission denied/, error.message)
    assert_empty Dir.children(folder)
  end

  def test_a_run_that_cannot_save_says_so_on_the_screen
    home = File.join(@dir, "home")
    FileUtils.mkdir_p(File.join(home, ".tlruby"))
    File.chmod(0o500, File.join(home, ".tlruby"))

    FakeLLM.run(text: "ok") do |url, server|
      out, err, status = tlruby(url, home, "-p", "hi")

      assert_equal [1, ""], [status.exitstatus, out]
      assert_match(/\Acannot save the session to .*Permission denied.*\n\z/, err)
      assert_empty server.requests
    end
  end

  def test_ten_thousand_entries_open_within_a_second
    parent = nil
    entries = Array.new(10_000) do |index|
      made = said(index.to_s(16).rjust(8, "0"), parent, index.even? ? "user" : "assistant", "line #{index} " * 10)
      parent = made[:id]
      made
    end
    write_session(@path, header(@dir), *entries)

    # Timed in a process of its own, as the command opens it: under bin/test
    # --rbs every call in this one is also type checked.
    opening = <<~RUBY
      require "stringio"
      require "tlruby/session/store"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      store = TLRuby::Session::Store.open(ARGV[0], cwd: ARGV[1], warnings: StringIO.new)
      count = store.messages.size
      puts count, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      store.close
    RUBY
    out, status = Open3.capture2(RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", opening, @path, @dir)

    assert_predicate status, :success?
    count, elapsed = out.lines.map { |line| Float(line) }
    assert_equal 10_000, count
    assert_time(elapsed, :<=, 1.0)
  end

  def test_new_ids_never_repeat_one_the_file_has
    store = conversation(open_session, *Array.new(200) { user("again") })

    ids = store.entries.map { |record| record["id"] }
    assert_equal ids.uniq, ids
  end

  def test_tool_calls_are_listed_and_marked_as_they_start
    store = conversation(open_session, user("go"), answer(call("t1"), call("t2"), stop: "toolUse"))
    store.tool_started(call("t1"))

    _, listed, mark = records(@path).last(3)
    assert_equal ["custom", "tlruby.tool_calls", { "toolCallIds" => %w[t1 t2] }],
                 listed.values_at("type", "customType", "data")
    assert_equal ["custom", "tlruby.tool_start", { "toolCallId" => "t1", "toolName" => "bash" }],
                 mark.values_at("type", "customType", "data")
  end

  def test_resuming_answers_each_unfinished_call_with_what_is_known
    store = conversation(open_session, user("go"), answer(call("t1"), call("t2"), call("t3"), stop: "toolUse"))
    store.tool_started(call("t1"))
    store.tool_started(call("t3"))
    store.record(result("t3"))

    messages = reopen(store).resume

    answers = messages.grep(LLM::ToolResultMessage)
    assert_equal %w[t3 t1 t2], answers.map(&:tool_call_id)
    assert_equal [false, true, true], answers.map(&:is_error)
    assert_includes texts(answers)[1], "It had started"
    assert_includes texts(answers)[2], "before this tool call started. It was not run."
    assert_equal %w[t3 t1 t2], records(@path).filter_map { |record| record.dig("message", "toolCallId") }
    assert_includes @warnings.string, "2 tool calls were interrupted and were not run again"
    assert_equal answers.size, reopen(@stores.last).resume.grep(LLM::ToolResultMessage).size
  end

  def test_a_call_another_program_left_unfinished_is_not_claimed_to_have_waited
    write_session(@path, header(@dir), said("a1", nil, "user", "go"),
                  said("a2", "a1", "assistant", "", content: [{ type: "toolCall", id: "p1", name: "bash",
                                                                 arguments: {} }], stopReason: "toolUse"))

    answer = open_session.resume.last

    assert_equal ["p1", true], [answer.tool_call_id, answer.is_error]
    assert_includes texts([answer]).first, "It is not known whether it had started"
  end

  # A failed turn is not sent to the model, so neither is an answer to it.
  def test_calls_of_a_failed_turn_get_no_result
    store = conversation(open_session, user("go"), answer(call("t1"), stop: "error"))

    assert_empty reopen(store).resume.grep(LLM::ToolResultMessage)
  end

  def test_an_orphaned_call_in_the_middle_is_answered_in_context_only
    write_session(@path, header(@dir), said("a1", nil, "user", "go"),
                  said("a2", "a1", "assistant", "", content: [{ type: "toolCall", id: "p1", name: "bash",
                                                                 arguments: {} }], stopReason: "toolUse"),
                  said("a3", "a2", "user", "never mind"))
    content = File.binread(@path)

    messages = open_session.resume

    assert_equal [LLM::UserMessage, LLM::AssistantMessage, LLM::ToolResultMessage, LLM::UserMessage],
                 messages.map(&:class)
    assert_equal content, File.binread(@path)
  end

  def test_nothing_is_written_for_a_session_kept_in_memory
    store = conversation(Store.memory(cwd: @dir), user("hi"), answer(LLM::Text.new("yo")))

    assert_equal %w[hi yo], texts(store.messages)
    assert_nil store.path
    assert_empty Dir.children(@dir)
  end

  def test_of_two_processes_started_together_only_one_writes
    home = File.join(@dir, "home")
    FakeLLM.run(FakeLLM.raw(FakeLLM.sse(FakeLLM.message_start), finish: :hang)) do |url, server|
      pids = Array.new(2) do |index|
        Process.spawn(environment(url, home), FakeLLM::EXE, "-p", "hi #{index}", "--session", @path,
                      chdir: @dir, out: File::NULL, err: File.join(@dir, "err#{index}"))
      end
      ended = nil
      wait_until(20) { ended = pids.find { |pid| Process.wait(pid, Process::WNOHANG) } }
      wait_until(20) { server.requests.size == 1 }

      winner = pids.find { |pid| pid != ended }
      loser_err = File.read(File.join(@dir, "err#{pids.index(ended)}"))
      assert_equal "the session is in use by another tlruby process (PID #{winner}): #{@path}\n", loser_err
      prompts = records(@path).filter_map { |record| record.dig("message", "content", 0, "text") }
      assert_equal ["hi #{pids.index(winner)}"], prompts
    ensure
      pids&.each { |pid| finish(pid) }
    end
  end

  def test_the_second_process_is_told_the_process_id_of_the_first_and_changes_nothing
    store = conversation(open_session, user("mine"))
    before = snapshot

    outcome = apart do
      Store.open(@path, cwd: @dir, warnings: StringIO.new)
      "opened"
    end

    assert_equal "TLRuby::Session::Error: the session is in use by another tlruby process " \
                 "(PID #{Process.pid}): #{@path}", outcome
    assert_equal before, snapshot
    store.close
    assert_equal "opened", apart { Store.open(@path, cwd: @dir, warnings: StringIO.new) && "opened" }
  end

  def snapshot
    Dir.glob(File.join("**", "*"), File::FNM_DOTMATCH, base: @dir).sort.map do |name|
      path = File.join(@dir, name)
      [name, File.mtime(path), (File.binread(path) if File.file?(path))]
    end
  end

  def test_the_session_opens_again_after_the_process_holding_it_is_killed
    home = File.join(@dir, "home")
    hang = FakeLLM.raw(FakeLLM.sse(FakeLLM.message_start), finish: :hang)
    FakeLLM.run(hang, FakeLLM.reply(FakeLLM.text_events("back"))) do |url, server|
      pid = Process.spawn(environment(url, home), FakeLLM::EXE, "-p", "one", "--session", @path,
                          chdir: @dir, out: File::NULL, err: File::NULL)
      wait_until(20) { server.requests.size == 1 }
      finish(pid)

      out, err, status = tlruby(url, home, "-p", "two", "--session", @path, chdir: @dir)

      assert_equal ["back\n", "", 0], [out, err, status.exitstatus]
    ensure
      finish(pid) if pid
    end
  end

  def test_a_file_system_without_locks_is_warned_about_once_and_used
    home = File.join(@dir, "home")
    FakeLLM.run(text: "ok") do |url, _server|
      out, err, status = tlruby(url, home, "-p", "one", "two", "--session", @path, at: "no-locks", chdir: @dir)

      assert_equal ["ok\n", 0], [out, status.exitstatus]
      assert_match(/\Awarning: this file system does not support locking .*#{@path}.*\n\z/, err)
      assert_equal 1, err.lines.size
      assert_includes records(@path).map { |record| record["type"] }, "message"
    end
  end

  def test_another_user_of_the_computer_cannot_read_the_session
    [0o022, 0o000].each do |mask|
      home = File.join(@dir, "home#{mask}")
      Dir.mkdir(home)

      seen = apart do
        File.umask(mask)
        folder = Store.folder(home, @dir)
        store = Store.create(folder, cwd: @dir, warnings: StringIO.new)
        store.start(provider: "anthropic", model: "m")
        store.record(LLM::UserMessage.new(content: "secret"))
        modes = Dir.glob(File.join("**", "*"), File::FNM_DOTMATCH, base: home).grep_v(".").map do |name|
          stat = File.stat(File.join(home, name))
          [stat.directory? ? "folder" : "file", stat.mode & 0o777]
        end
        JSON.generate(modes.uniq.sort)
      end

      assert_equal [["file", 0o600], ["folder", 0o700]], JSON.parse(seen), "umask #{format("%03o", mask)}"
    end
  end
end
