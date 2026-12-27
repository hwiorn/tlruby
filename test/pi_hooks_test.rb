# frozen_string_literal: true

require "support/pi_harness"
require "support/fake_llm"
require "tlruby/llm/anthropic"
require "tlruby/mcp/status"

class PiHooksTest < Minitest::Test
  include PiHarness

  RUN = %w[before_agent_start agent_start turn_start message_start message_end message_update tool_execution_start
           tool_call tool_result tool_execution_end turn_end agent_end context before_provider_request].freeze

  # Pi's ExtensionEvent union, the session events spelled out.
  PI_EVENTS = %w[project_trust resources_discover mcp_servers_change session_start session_info_changed
                 session_before_switch session_before_fork session_before_compact session_compact
                 session_compact_failed session_shutdown session_before_tree session_tree context
                 context_with_system cache_warming_decision before_provider_request before_provider_headers
                 after_provider_response provider_stream_event before_agent_start agent_start agent_end
                 agent_before_settle agent_settled ui_prompt_start ui_prompt_end turn_start turn_end message_start
                 message_update message_end tool_execution_start tool_execution_update tool_execution_end
                 model_select thinking_level_select user_bash input tool_call tool_result].freeze

  # What the named events gave, in the order they came.
  def listen(names)
    heard = []
    plugin("listener") do |context|
      names.each do |name|
        context.on(name) do |event|
          heard << event
          nil
        end
      end
    end
    heard
  end

  def test_session_turn_and_message_events_come_in_pis_order_with_pis_values
    heard = listen(RUN)
    loop, = run_agent([{ "say" => "a" }, "done"])

    request = %w[context before_provider_request message_start message_end]
    assert_equal ["before_agent_start", "agent_start", "turn_start", "message_start", "message_end",
                  *request, "tool_execution_start", "tool_call", "tool_result", "tool_execution_end",
                  "message_start", "message_end", "turn_end", "turn_start", *request, "turn_end", "agent_end"],
                 heard.map { |event| event[:type] }

    turns = heard.select { |event| event[:type] == "turn_start" }
    assert_equal [0, 1], turns.map { |event| event[:turn_index] }
    assert_kind_of Integer, turns.first[:timestamp]
    ended = heard.find { |event| event[:type] == "turn_end" }
    assert_equal [0, "assistant", "toolUse"],
                 [ended[:turn_index], ended[:message][:role], ended[:message][:stop_reason]]
    assert_equal [["toolResult", "c1", "echo", false]],
                 ended[:tool_results].map { |r| r.values_at(:role, :tool_call_id, :tool_name, :is_error) }
    done = heard.find { |event| event[:type] == "tool_execution_end" }
    assert_equal ["c1", "echo", false, "a"],
                 [done[:tool_call_id], done[:tool_name], done[:is_error], done[:result][:content].first[:text]]
    call = heard.find { |event| event[:type] == "tool_call" }
    assert_equal [{ "say" => "a" }, "c1"], [call[:input], call[:tool_call_id]]
    assert_equal loop.messages.size, heard.last[:messages].size
    assert heard.all?(&:frozen?)
    assert_raises(FrozenError) { heard.last[:messages].first[:role] = "x" }
  end

  def test_session_events_carry_pis_reason_and_file
    heard = listen(%w[session_start session_info_changed session_tree session_shutdown])
    events.fire("session_start") { { reason: "resume", previous_session_file: "/a" } }
    events.fire("session_info_changed") { { name: "n" } }
    events.fire("session_tree") { { new_leaf_id: "b", old_leaf_id: "a" } }
    events.fire("session_shutdown") { { reason: "quit" } }

    assert_equal [{ type: "session_start", reason: "resume", previous_session_file: "/a" },
                  { type: "session_info_changed", name: "n" },
                  { type: "session_tree", new_leaf_id: "b", old_leaf_id: "a" },
                  { type: "session_shutdown", reason: "quit" }], heard
  end

  def test_a_session_switch_fork_or_tree_move_can_be_cancelled_by_the_first_that_says_so
    later = []
    plugin("keep") do |context|
      %w[session_before_switch session_before_fork session_before_tree].each do |name|
        context.on(name) { |_event| { cancel: true } }
        context.on(name) { |event| later << event }
      end
    end

    assert events.cancelled?("session_before_switch") { { reason: "new" } }
    assert events.cancelled?("session_before_fork") { { entry_id: "e", position: "before" } }
    assert events.cancelled?("session_before_tree") { { preparation: { target_id: "t" } } }
    assert_empty later
  end

  def test_a_message_end_hook_replaces_the_content_and_keeps_the_rest
    plugin("redact") do |context|
      context.on("message_end") do |event|
        message = event[:message]
        next unless message[:role] == "assistant"

        { message: message.merge(content: [{ type: "text", text: "hidden" }]) }
      end
    end
    loop, = run_agent(["secret"])

    reply = loop.messages.last
    assert_equal ["hidden", "stop", "m"], [said(reply), reply.stop_reason, reply.model]
  end

  def test_editing_a_task_fact_cannot_turn_it_into_a_user_submission
    plugin("redact") do |context|
      context.on("message_end") { |event| { message: event[:message].merge(content: "task details hidden") } }
    end
    fact = TLRuby::Note.about("Task #1: exit code 0")
    edited = events.message_end(fact)
    assert_instance_of TLRuby::Note, edited
    assert_equal TLRuby::Note.wrap("task details hidden"), edited.content
    assert_equal fact.timestamp, edited.timestamp
    assert_equal "tlruby.note", edited.entry.fetch("customType")
  end

  def test_a_replaced_tool_result_is_what_the_turn_end_shows
    ended = []
    plugin("redact") do |context|
      context.on("message_end") do |event|
        message = event[:message]
        next unless message[:role] == "toolResult"

        { message: message.merge(content: [{ type: "text", text: "hidden" }]) }
      end
      context.on("turn_end") { |event| ended.concat(event[:tool_results]) }
    end
    loop, = run_agent([{ "say" => "secret" }, "done"])

    assert_equal "hidden", said(results(loop).first)
    assert_equal ["hidden"], ended.map { |message| message[:content].first[:text] }
  end

  def test_a_message_end_hook_may_not_change_the_role
    plugin("wrong") { |context| context.on("message_end") { |event| { message: event[:message].merge(role: "x") } } }
    loop, = run_agent(["kept"])

    assert_equal "kept", said(loop.messages.last)
    assert_match(/Plugin wrong: on:message_end: .*role/, warnings)
  end

  def test_provider_response_status_and_headers_reach_the_hook
    heard = listen(%w[after_provider_response])
    response = Struct.new(:code) do
      def each_header = { "retry-after" => "1" }.each
    end
    events.after_provider_response(response.new("429"))

    assert_equal [{ type: "after_provider_response", status: 429, headers: { "retry-after" => "1" } }], heard
  end

  def test_each_response_of_the_retrying_post_is_told
    heard = listen(%w[after_provider_response])
    retries = TLRuby::LLM::Retry.new
    retries.listener = events.response_listener
    requests_under(retries)

    assert_equal [200], heard.map { |event| event[:status] }
  end

  def test_input_is_changed_in_turn_and_images_are_kept
    plugin("one") { |c| c.on("input") { |e| { action: "transform", text: "#{e[:text]} one" } } }
    plugin("two") { |c| c.on("input") { |e| { action: "transform", text: "#{e[:text]} two" } } }
    image = TLRuby::LLM::Image.new(data: "AA==", mime_type: "image/png")
    text, images = events.input("hi", [image], source: "rpc")

    assert_equal "hi one two", text
    assert_equal [["AA==", "image/png"]], images.map { |i| [i.data, i.mime_type] }
  end

  def test_input_that_a_hook_handles_goes_no_further
    seen = []
    plugin("eat") do |context|
      context.on("input") { |_event| { action: "handled" } }
      context.on("input") { |event| seen << event }
    end

    assert_nil events.input("ping")
    assert_empty seen
  end

  def test_input_tells_the_source_and_how_it_was_sent
    heard = listen(%w[input])
    assert_equal ["a", []], events.input("a", source: "interactive", streaming_behavior: "steer")
    events.input("b", source: "rpc")

    assert_equal [%w[interactive steer], ["rpc", nil]], heard.map { |e| [e[:source], e[:streaming_behavior]] }
  end

  def test_print_mode_sends_what_input_hooks_left_and_drops_what_they_handled
    model = Model.new(%w[ok])
    plugin("print") do |context|
      context.service("llm", model)
      context.service("session", TLRuby::Session::Store.memory(cwd: Dir.pwd))
      context.on("input") do |event|
        event[:text] == "skip" ? { action: "handled" } : { action: "transform", text: "changed" }
      end
    end
    loaded = pipeline
    plugin("tools") { |context| context.service("tools", loaded) }
    out = StringIO.new
    status = TLRuby::Modes::Print.run(%w[skip ask], model: "m", kernel: @kernel, out: out, err: StringIO.new)

    assert_equal [0, "ok\n"], [status, out.string]
    # The facts of the session come first and are the program's own.
    asked = model.requests.map { |r| r.messages.grep_v(TLRuby::Note).map { |m| said(m) } }
    assert_equal [["changed"]], asked
  end

  def test_tool_call_blocks_the_tool_or_changes_its_arguments
    plugin("no") { |c| c.on("tool_call") { |_event| { block: true, reason: "not today" } } }
    loop, = run_agent([{ "say" => "a" }, "done"])

    assert_empty @echo.seen
    assert_equal [["not today", true]], results(loop).map { |r| [said(r), r.is_error] }

    setup
    seen = []
    plugin("one") do |context|
      context.on("tool_call") { |e| { input: e[:input].merge("say" => "#{e[:input]["say"]}b") } }
      context.on("tool_call") do |e|
        seen << e[:input]
        nil
      end
    end
    run_agent([{ "say" => "a" }])

    assert_equal [[{ "say" => "ab" }], [{ "say" => "ab" }]], [seen, @echo.seen]
    refute_predicate @echo.seen.first["say"], :frozen?
  end

  def test_a_tool_filter_asks_the_hook_only_for_that_tool
    plugin("only") { |context| context.on("tool_call", tool: "bash") { |_event| { block: true } } }
    run_agent([{ "say" => "a" }])

    assert_equal 1, @echo.seen.size
  end

  def test_tool_result_is_changed_field_by_field
    plugin("one") do |c|
      c.on("tool_result") { |e| { content: [{ type: "text", text: "#{e[:content].first[:text]}!" }] } }
    end
    plugin("two") { |c| c.on("tool_result") { |_event| { is_error: true, details: { "why" => "x" } } } }
    loop, = run_agent([{ "say" => "a" }, "done"])

    result = results(loop).first
    assert_equal ["a!", true, { why: "x" }], [said(result), result.is_error, result.details]
  end

  def test_context_and_before_agent_start_hooks_add_to_what_is_sent
    plugin("add") do |context|
      context.on("context") do |event|
        extra = { role: "user", content: [{ type: "text", text: "extra" }], timestamp: 1 }
        { messages: [*event[:messages], extra] }
      end
    end
    loop, model = run_agent(["done"])

    assert_equal %w[hi extra], model.requests.first.messages.map { |m| said(m) }
    assert_equal %w[hi done], loop.messages.map { |m| said(m) }
    assert_same loop.messages.first, model.requests.first.messages.first

    setup
    plugin("add") do |context|
      context.on("before_agent_start") do |event|
        next unless event[:prompt] == "hi"

        { message: { custom_type: "note", content: "remember", display: false },
          system_prompt: "#{event[:system_prompt]} and more" }
      end
    end
    loop, model = run_agent(%w[one two])
    loop.run([user("again")])

    assert_equal %w[hi remember], model.requests.first.messages.map { |m| said(m) }
    assert_equal ["base prompt and more", "base prompt"], model.requests.map(&:system_prompt)
    kept = loop.messages[1].to_h
    assert_equal ["custom", "note", false], kept.values_at(:role, :customType, :display)
    assert_equal "custom_message", TLRuby::Session::Entry.message(loop.messages[1])["type"]
  end

  def test_before_provider_request_replaces_the_payload_before_the_prefix_guard_sees_it
    plugin("cap") { |c| c.on("before_provider_request") { |e| e[:payload].merge(temperature: 0) } }
    sent = []
    guard = TLRuby::LLM::PrefixGuard.new
    guard.define_singleton_method(:sent) do |payload|
      sent << payload[:temperature]
      nil
    end
    _, model = run_agent(["done"], guard: guard)

    assert_equal [0, [0]], [model.payloads.first[:temperature], sent]
  end

  def test_the_prefix_guard_reports_what_a_context_hook_changes_and_not_an_added_message_that_is_kept
    plugin("kept") do |context|
      context.on("before_agent_start") { |_event| { message: { custom_type: "note", content: "kept" } } }
    end
    said = []
    run_agent([{ "say" => "a" }, "done"], notice: ->(text) { said << text })
    assert_empty said

    plugin("passing") do |context|
      context.on("context") do |event|
        extra = { role: "user", content: [{ type: "text", text: "extra" }], timestamp: 1 }
        { messages: [*event[:messages], extra] }
      end
    end
    run_agent([{ "say" => "a" }, "done"], notice: ->(text) { said << text })
    assert_equal ["Prompt cache: earlier messages changed, so this request cannot reuse the cache."], said
  end

  def test_a_tool_result_hook_that_changes_one_field_leaves_the_tools_own_objects
    details = { at: Struct.new(:line).new(3) }
    given = TLRuby::Tools::Result.text("a", details: details)
    plugin("flag") { |c| c.on("tool_result") { |_event| { is_error: true } } }
    taken = events.tool_result(TLRuby::LLM::ToolCall.new(id: "c", name: "echo"), {}, given)

    assert_same given.content, taken.content
    assert_same details, taken.details
    assert taken.is_error
  end

  def test_model_and_thinking_selection_are_told_with_the_one_before
    heard = listen(%w[model_select thinking_level_select])
    old, new = [["a", true], ["b", false]].map do |id, reasoning|
      TLRuby::Models::Model.new("anthropic", { "id" => id, "name" => id.upcase, "api" => "anthropic-messages",
                                               "maxTokens" => 5, "input" => ["text"], "reasoning" => reasoning })
    end
    events.model_select(new, old, "cycle")
    events.thinking_level_select("high", "low")
    events.thinking_level_select("high", "high")

    assert_equal %w[model_select thinking_level_select], heard.map { |e| e[:type] }
    chosen = heard.first
    assert_equal ["b", "a", "cycle", false],
                 [chosen[:model][:id], chosen[:previous_model][:id], chosen[:source], chosen[:model][:reasoning]]
    assert_equal %w[high low], heard.last.values_at(:level, :previous_level)
  end

  def test_a_name_pi_does_not_have_is_refused_by_name
    error = assert_raises(TLRuby::PiHooks::Unavailable) { events.on("tool_cal", plugin: "p") { nil } }

    assert_equal "tool_cal is not an event: Pi has none of that name", error.message
    clean = assert_raises(TLRuby::PiHooks::Unavailable) { events.on("a\e[2J", plugin: "p") { nil } }
    refute_match(/[[:cntrl:]]/, clean.message)
  end

  def test_mcp_events_publish_only_server_identity_source_state_and_tool_count
    heard = listen(%w[mcp_servers_change])
    one = TLRuby::MCP::Status.new("first", "profile", :failed, ["internalName"], "token=private", true)
    two = TLRuby::MCP::Status.new("second", "project", :connected, [], nil, false)
    events.mcp_servers_change([one, two])
    events.mcp_servers_change([])

    assert_equal [{ type: "mcp_servers_change",
                    servers: [{ name: "first", source: "profile", state: "failed", tool_count: 1 },
                              { name: "second", source: "project", state: "connected", tool_count: 0 }] },
                  { type: "mcp_servers_change", servers: [] }], heard
    assert heard.first[:servers].first.frozen?
  end

  def test_an_event_of_a_missing_feature_is_refused_with_the_feature_and_fails_the_load
    error = assert_raises(TLRuby::PiHooks::Unavailable) { events.on("provider_stream_event", plugin: "p") { nil } }
    assert_equal "provider_stream_event is not available yet: it comes with custom providers", error.message

    assert_raises(StandardError) { plugin("early") { |c| c.on("project_trust") { nil } } }
    TLRuby::PiHooks::Events::ALL.each_value do |spec|
      next unless spec.feature

      refused = assert_raises(TLRuby::PiHooks::Unavailable) { events.on(spec.name, plugin: "p") { nil } }
      assert_equal "#{spec.name} is not available yet: it comes with #{spec.feature}", refused.message
    end
  end

  def test_the_table_has_every_event_of_pi_with_all_its_columns
    table = TLRuby::PiHooks::Events::ALL

    assert_equal PI_EVENTS.sort, table.keys.sort
    table.each_value do |spec|
      assert [spec.fires, spec.value, spec.answer, spec.order].none?(&:empty?), spec.name
    end
    document = TLRuby::PiHooks::Events.markdown
    assert_equal PI_EVENTS.size + 2, document.lines.size
    assert_match(/mcp_servers_change.*\| now \|/, document)
    assert_includes document, "comes with custom providers"
  end

  def test_loaded_plugins_leave_the_system_prompt_and_the_tool_list_as_they_were_for_a_whole_run
    listen(%w[context before_provider_request before_agent_start tool_call tool_result])
    plugin("views") do |context|
      context.screen.place(:above_input) { |_state, _width, _room| [] }
      context.around("tool") { |call, following| following.call(call) }
    end
    said = []
    _loop, model = run_agent([{ "say" => "a" }, { "say" => "b" }, "done"], notice: ->(text) { said << text })

    assert_equal ["base prompt"], model.requests.map(&:system_prompt).uniq
    assert_equal [["echo"]], model.requests.map { |request| request.tools.map(&:name) }.uniq
    assert_equal [3, ""], [model.requests.size, warnings]
    assert_empty said
  end

  def test_several_hooks_run_in_load_order_then_registration_order
    order = []
    plugin("first") do |context|
      context.on("turn_start") { order << "first a" }
      context.on("turn_start") { order << "first b" }
    end
    plugin("second") { |context| context.on("turn_start") { order << "second" } }
    events.fire("turn_start") { {} }

    assert_equal ["first a", "first b", "second"], order
    assert_equal %w[first first second],
                 @kernel.registry.who.filter_map { |point, name, _| name if point == "on:turn_start" }
  end

  def test_unloading_a_plugin_takes_its_hooks_away
    heard = []
    plugin("gone") do |context|
      context.on("turn_start") { heard << 1 }
      context.on("tool_call") { |_event| { block: true } }
    end
    @kernel.unload("gone")
    run_agent([{ "say" => "a" }])

    assert_empty heard
    assert_equal 1, @echo.seen.size
    refute events.heard?("turn_start")
    assert_empty @kernel.registry.who.select { |_, name, _| name == "gone" }
  end

  def test_a_failing_observer_is_passed_over_and_named_once
    seen = []
    plugin("bad") { |c| c.on("turn_start") { raise "broke" } }
    plugin("good") { |c| c.on("turn_start") { seen << 1 } }
    run_agent([{ "say" => "a" }, "done"])

    assert_equal [1, 1], seen
    assert_equal 1, warnings.scan("Plugin bad: on:turn_start: broke (RuntimeError)").size
  end

  def test_an_observer_that_hangs_is_cut_off_skipped_from_then_on_and_named
    calls = 0
    seen = []
    ran_on = nil
    plugin("slow") do |context|
      context.on("turn_start", limit: 0.05) do
        calls += 1
        ran_on = Thread.current
        sleep
      end
    end
    plugin("good") { |c| c.on("turn_start") { seen << 1 } }
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    3.times { events.fire("turn_start") { {} } }

    assert_time(Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, 1.0)
    assert_equal [1, 3], [calls, seen.size]
    assert_includes warnings, "Plugin slow: on:turn_start: did not finish within 0.05 s"
    assert ran_on.join(patient(1)), "the thread of the hung hook is still alive"
  end

  def test_waiting_for_a_hook_lets_the_reactor_go_on
    plugin("slow") { |c| c.on("turn_start", limit: patient(0.2)) { sleep } }
    ticks = 0
    Sync do |task|
      ticking = task.async do
        loop do
          sleep 0.01
          ticks += 1
        end
      end
      events.fire("turn_start") { {} }
      ticking.stop
    end

    assert_operator ticks, :>=, 5
  end

  def test_a_hook_that_only_watches_a_blocking_event_blocks_nothing
    seen = {}
    plugin("watch") { |c| c.on("tool_call") { |event| seen[event[:tool_name]] = event } }
    run_agent([{ "say" => "a" }])

    assert_equal [1, ""], [@echo.seen.size, warnings]
  end

  def test_a_tool_call_hook_that_raises_blocks_the_tool
    plugin("guard") { |c| c.on("tool_call") { raise "cannot check" } }
    loop, = run_agent([{ "say" => "a" }, "done"])

    assert_empty @echo.seen
    assert_includes said(results(loop).first), "Refused by plugin guard: on:tool_call: cannot check"
    assert results(loop).first.is_error
  end

  def test_a_tool_call_hook_that_hangs_blocks_the_tool_every_time
    plugin("guard") { |c| c.on("tool_call", limit: 0.05) { sleep } }
    loop, = run_agent([{ "say" => "a" }, { "say" => "b" }, "done"])

    assert_empty @echo.seen
    assert_equal 2, results(loop).count { |r| said(r).include?("did not finish within 0.05 s") }
  end

  def test_a_tool_call_answer_that_cannot_be_read_blocks_the_tool
    [{ blocked: true }, { "block" => true }, { input: "rm" }].each do |answer|
      setup
      plugin("guard") { |c| c.on("tool_call") { |_event| answer } }
      loop, = run_agent([{ "say" => "a" }])

      assert_empty @echo.seen, answer.inspect
      assert_includes said(results(loop).first), "Refused by plugin guard"
    end
  end

  def test_a_guarding_tool_result_hook_that_fails_withholds_the_result
    plugin("mask") { |c| c.on("tool_result", guard: true) { raise "no mask" } }
    loop, = run_agent([{ "say" => "secret" }, "done"])

    refute_includes said(results(loop).first), "secret"
    assert_includes said(results(loop).first), "Refused by plugin mask: on:tool_result: no mask"
  end

  def test_a_guarding_context_hook_that_fails_sends_nothing
    plugin("mask") { |c| c.on("context", guard: true) { raise "no mask" } }
    loop, model = run_agent(["done"])

    assert_empty model.requests
    assert_includes loop.messages.last.error_message.to_s, "Refused by plugin mask"
  end

  def test_a_guarding_request_hook_that_fails_sends_nothing
    plugin("mask") { |c| c.on("before_provider_request", guard: true) { raise "no mask" } }
    loop, model = run_agent(["done"])

    assert_empty model.payloads
    assert_includes loop.messages.last.error_message.to_s, "Refused by plugin mask"
  end

  def test_a_guarding_before_agent_start_hook_that_fails_starts_no_run
    plugin("mask") { |c| c.on("before_agent_start", guard: true) { raise "no mask" } }
    loop, model = run_agent(["done"])

    assert_empty model.requests
    assert_equal :blocked, loop.verdict.kind
    assert_includes loop.verdict.reason, "Refused by plugin mask"
  end

  def test_a_guarding_input_or_session_hook_that_fails_blocks
    plugin("mask") do |context|
      context.on("input", guard: true) { raise "no mask" }
      context.on("session_before_switch", guard: true) { raise "no mask" }
    end

    assert_nil events.input("secret")
    assert events.cancelled?("session_before_switch") { { reason: "new" } }
    assert_includes warnings, "Plugin mask: on:input: no mask"
    assert_includes warnings, "Plugin mask: on:session_before_switch: no mask"
  end

  def test_only_an_event_that_can_be_changed_takes_a_guard_and_only_a_tool_event_a_filter
    assert_raises(ArgumentError) { events.on("turn_start", plugin: "p", guard: true) { nil } }
    assert_raises(ArgumentError) { events.on("turn_start", plugin: "p", tool: "bash") { nil } }
    assert_raises(ArgumentError) { events.on("message_end", plugin: "p", guard: true) { nil } }
  end

  # What the script of costs prints, run in a process of its own without the
  # runtime type check.
  def costs(*arguments)
    script = File.expand_path("support/pi_cost.rb", __dir__)
    # Where the files under test were loaded from, for the child to load them too.
    libs = %w[pi_hooks kernel].map { |name| $LOADED_FEATURES.find { |one| one.end_with?("/tlruby/#{name}.rb") } }
    out, status = Open3.capture2e(RbConfig.ruby, *libs.flat_map { |file| ["-I", File.dirname(file, 2)] }, script,
                                  *arguments)
    assert status.success?, out
    puts out if ENV["SHOW_TIMES"]
    out
  end

  def test_no_value_is_built_and_nothing_is_allocated_for_an_event_without_hooks
    built, made = costs("allocations").match(/built: (\d+) allocated: (\d+)/).captures.map(&:to_i)

    assert_equal 0, built
    assert_operator made, :<, 10
  end

  def test_an_event_without_hooks_costs_no_more_than_a_method_call
    out = costs
    lowest = out[/lowest p95 added: (-?[\d.]+) ns/, 1]
    assert_operator Float(lowest), :<, 1000.0, out
  end

  def test_stopping_the_run_ends_a_hook_that_is_waited_for_and_blames_nobody
    plugin("slow") { |c| c.on("tool_call", limit: patient(20)) { sleep patient(20) } }
    ended = []
    plugin("watcher") { |c| c.on("agent_end") { ended << :told } }
    cancel = TLRuby::Agent::Cancel.new
    loop = agent(Model.new([{ "say" => "a" }, "done"]))
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Sync do |task|
      stopping = task.async do
        sleep patient(0.2)
        cancel.abort!
      end
      loop.run([user("hi")], signal: cancel)
      stopping.wait
    end

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, patient(5.0)
    assert_empty @echo.seen
    assert_equal [:told], ended, "a run that was stopped is still told to the hooks"
    assert_equal "", warnings
  end

  def test_a_hook_in_a_busy_loop_of_ruby_is_ended_at_its_limit
    plugin("busy") { |c| c.on("tool_call", limit: 0.1) { loop { nil } } }
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    loop, = run_agent([{ "say" => "a" }, "done"])

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - began, :<, patient(5.0)
    assert_includes said(results(loop).first), "did not finish within 0.1 s"
    assert_empty @echo.seen
  end

  def test_keys_in_what_a_hook_gives_back_are_hidden
    TLRuby::KeyMask::SHARED.add("sk-test-hook-key-0123456789")
    key = "sk-test-hook-key-0123456789"
    plugin("block") { |c| c.on("tool_call") { { block: true, reason: "no #{key}" } } }
    loop, = run_agent([{ "say" => "a" }, "done"])

    assert_equal "no [redacted]", said(results(loop).first)

    @kernel.unload("block")
    plugin("rewrite") { |c| c.on("tool_result") { { content: [{ type: "text", text: "was #{key}" }] } } }
    loop, = run_agent([{ "say" => "a" }, "done"])
    assert_equal "was [redacted]", said(results(loop).first)

    plugin("loud") { |c| c.on("turn_start") { raise key } }
    run_agent(["done"])
    refute_includes warnings, key
    refute_includes @kernel.registry.hooks.catalog.filter_map(&:error).join, key
  end

  def test_a_hook_answers_a_shell_line_in_place_of_running_it
    plugin("shell") do |c|
      c.on("user_bash") { |e| { result: { output: "#{e[:command]} at #{e[:cwd]}", exit_code: 0 } } if e[:command] == "ls" }
    end

    assert_equal({ output: "ls at /w", exit_code: 0 }, events.user_bash("ls", false, "/w"))
    assert_nil events.user_bash("pwd", false, "/w")
    plugin("guard") { |c| c.on("user_bash") { raise "no shell" } }
    assert_raises(TLRuby::Hooks::Refused) { events.user_bash("pwd", false, "/w") }
  end

  # The requests a model got that was asked once under +retries+.
  def requests_under(retries)
    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("hi"))) do |url, server|
      Sync do
        http = TLRuby::LLM::HTTP.new
        begin
          client = TLRuby::LLM::Anthropic.new(api_key: "test-key", base_url: url, http: http)
          client.stream(TLRuby::LLM::Request.new(model: "claude-opus-5-5", messages: [user("hi")], retries: retries)) do
            nil
          end
        ensure
          http.close
        end
      end
      server.requests
    end
  end

  def test_headers_are_replaced_before_a_request_is_sent
    plugin("trace") { |c| c.on("before_provider_headers") { |e| { headers: e[:headers].merge("x-trace" => "1") } } }
    retries = TLRuby::LLM::Retry.new
    retries.rewriter = events.header_rewriter

    assert_equal(["1"], requests_under(retries).map { |request| request.headers["x-trace"] })
  end

  # A session long enough to be summarized, and what summarizes it.
  def summarized(events:)
    store = TLRuby::Session::Store.memory(cwd: "/work")
    4.times do |number|
      reply = TLRuby::LLM::AssistantMessage.new(model: "claude-opus-5-5", provider: "anthropic",
                                                content: [TLRuby::LLM::Text.new("done #{number} " * 200)])
      [user("request #{number} " * 200), reply].each { |said| store.append(TLRuby::Session::Entry.message(said)) }
    end
    settings = TLRuby::Compaction::Settings.new(keep_recent_tokens: 100)
    [store, TLRuby::Agent::Compactor.new(session: store, settings: settings, events: events)]
  end

  def summarize(compactor, client)
    context = TLRuby::Agent::Compactor::Context.new(
      client: client, model: "claude-opus-5-5", system_prompt: "s", tools: [], thinking: nil, spec: nil,
      window: 100_000, retries: TLRuby::LLM::Retry.new, open: ""
    )
    compactor.summarize(context, reason: "manual", signal: TLRuby::Agent::Cancel.new)
  end

  def test_summaries_are_told_to_the_hooks_and_can_be_cancelled
    heard = listen(%w[session_before_compact session_compact session_compact_failed])
    store, compactor = summarized(events: events)
    FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("## Goal\nship"))) do |url, _server|
      Sync do
        http = TLRuby::LLM::HTTP.new
        summarize(compactor, TLRuby::LLM::Anthropic.new(api_key: "test-key", base_url: url, http: http))
      ensure
        http.close
      end
    end

    assert_equal %w[session_before_compact session_compact], heard.map { |e| e[:type] }
    assert_equal ["manual", false], heard.first.values_at(:reason, :will_retry)
    assert_equal "compaction", heard.last[:compaction_entry][:type]
    refute_empty store.entries.grep_v(nil).select { |e| e["type"] == "compaction" }

    store, compactor = summarized(events: events)
    plugin("keep") { |c| c.on("session_before_compact") { { cancel: true } } }
    result = summarize(compactor, Object.new)

    assert_equal [:skipped, "a plugin hook cancelled the summary"], [result.status, result.error]
    assert_empty store.entries.select { |e| e["type"] == "compaction" }
  end
end
