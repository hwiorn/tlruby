# frozen_string_literal: true

# A summary that meets a provider's limit, and what a session with summaries
# and to-do entries shows of itself.

require "test_helper"
require "support/fake_llm"
require "support/tui_session"
require "tlruby/session/details"
require "tlruby/session/list"
require "tlruby/folder_import"

class SummaryLimitTest < Minitest::Test
  include TUISession

  OVERFLOW = '{"type":"error","error":{"message":"prompt is too long: 213462 tokens > 200000 maximum"}}'
  SUMMARY_HEAD = "compacted into the following summary"
  WINDOW = { "providers" => { "anthropic" => { "modelOverrides" => {
    "claude-opus-5-5" => { "contextWindow" => 40_000 }
  } } } }.freeze
  # A kept part of a few tokens, and retries that wait almost nothing.
  SETTINGS = { "compaction" => { "keepRecentTokens" => 5 }, "retry" => { "baseDelayMs" => 10 } }.freeze
  LONG = ("word " * 4_000).freeze

  def in_home(settings = SETTINGS, window: false)
    Dir.mktmpdir("tlruby-limit") do |base|
      home = File.join(base, "home")
      project = File.join(base, "project")
      FileUtils.mkdir_p([File.join(home, ".tlruby/agent"), project])
      File.write(File.join(home, ".tlruby/agent/settings.json"), JSON.generate(settings))
      File.write(File.join(home, ".tlruby/agent/models.json"), JSON.generate(WINDOW)) if window
      yield home, project
    end
  end

  def refused(type, message, status: 429, **fields)
    FakeLLM.raw(JSON.generate({ type: "error", error: { type: type, message: message, **fields } }), status: status)
  end

  # The subscription's usage limit, which lifts +seconds+ from now.
  def limited(seconds)
    refused("usage_limit_reached", "The usage limit has been reached", resets_at: Time.now.to_i + seconds)
  end

  def busy = refused("overloaded_error", "Overloaded", status: 529)

  def counted(text, tokens)
    FakeLLM.reply([FakeLLM.message_start({ input_tokens: tokens, output_tokens: 1 }), *FakeLLM.text_block(0, text),
                   *FakeLLM.message_end])
  end

  def too_long = FakeLLM.raw(OVERFLOW, status: 400)

  def summary(text = "the summary") = FakeLLM.reply(FakeLLM.text_events(text))

  def prompts(*names) = names.map { |name| "#{name} #{LONG}" }

  def records(home)
    Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].flat_map do |path|
      File.readlines(path).map { |line| JSON.parse(line) }
    end
  end

  def of(home, type) = records(home).select { |record| record["type"] == type }

  def pauses(home) = records(home).select { |record| record["customType"] == "tlruby.pause" }

  def told(request) = JSON.generate(request.json.fetch("messages"))

  def print_run(replies, *args, home:, project:)
    FakeLLM.run(*replies) do |url, server|
      out, err, status = FakeLLM.tlruby(url, *args, home: home, chdir: project)
      yield out, err, status.exitstatus, server
    end
  end

  # The third request is the summary made on its own, the fourth the one after.
  def filled(*rest) = [counted("one", 8_000), counted("two", 37_000), *rest]

  def test_print_mode_ends_at_a_limit_of_an_automatic_summary_as_a_run_does
    in_home(window: true) do |home, project|
      print_run(filled(limited(3600)), "-p", *prompts("first", "second"), home: home, project: project) do |out, err, status, server|
        assert_equal [3, 1, "two\n"], [server.requests.size, status, out], err
        assert_includes err, "Summary stopped by a usage limit"
        assert_match(/Usage limit reached\. Resumes at/, err)
        refute_includes err, "Auto-compaction failed"
        assert_equal ["usage_limit"], pauses(home).map { |one| one.dig("data", "why") }
        assert_empty of(home, "compaction")
      end
    end
  end

  def test_print_mode_ends_at_a_limit_of_a_summary_after_an_overflow
    in_home do |home, project|
      replies = [counted("one", 100), counted("two", 200), too_long, limited(3600)]
      print_run(replies, "-p", *prompts("first", "second", "third"), home: home, project: project) do |_out, err, status, server|
        assert_equal [4, 1], [server.requests.size, status], err
        assert_match(/Usage limit reached\. Resumes at/, err)
        refute_includes err, "too long for the model"
        assert_equal ["usage_limit"], pauses(home).map { |one| one.dig("data", "why") }
      end
    end
  end

  def test_json_mode_ends_at_a_limit_of_a_summary_with_a_failure
    in_home(window: true) do |home, project|
      print_run(filled(limited(3600)), "--mode", "json", *prompts("first", "second"), home: home,
                                                                                     project: project) do |out, err, status, _server|
        ended = out.lines.map { |line| JSON.parse(line) }.find { |event| event["type"] == "compaction_end" }

        assert_equal 1, status, err
        assert_equal false, ended["aborted"]
        assert_match(/\ASummary stopped by a usage limit: /, ended["errorMessage"])
        assert_match(/Usage limit reached/, err)
      end
    end
  end

  def test_a_temporary_error_of_a_summary_is_retried_as_in_a_run
    in_home(window: true) do |home, project|
      replies = filled(busy, busy, busy, busy, summary)
      print_run(replies, "-p", *prompts("first", "second"), home: home, project: project) do |_out, err, status, server|
        assert_equal [7, 0], [server.requests.size, status], err
        assert_includes err, "retry 4 of 10"
        assert_equal 1, of(home, "compaction").size
      end
    end
  end

  def test_an_automatic_summary_waits_out_a_usage_limit_with_the_countdown
    in_home(window: true) do |home, project|
      replies = [counted("alpha-answer", 8_000), counted("beta-answer", 37_000), limited(5), summary]
      with_screen(*replies, home: home, project: project, rows: 40) do |screen, server, _|
        ready(screen)
        screen.type("\e[200~alpha #{LONG}\e[201~")
        screen.key(:enter)
        screen.wait_for("alpha-answer")
        screen.type("\e[200~beta #{LONG}\e[201~")
        screen.key(:enter)
        screen.wait_for("Usage limit reached. Resumes at", "the wait of the summary was never shown")
        screen.wait_for("esc to stop waiting")
        ask(screen, "/compact")
        screen.wait_for("The conversation will be summarized after this run")
        screen.wait_for("Summarized the conversation automatically: about", within: 20)

        assert_equal 4, server.requests.size
        assert_equal(1, of(home, "compaction").size)
        refute_includes screen.text, "Auto-compaction failed"
        assert_equal [nil, true], pauses(home).last["data"].values_at("why", "cleared")
      end
    end
  end

  def test_compact_waits_out_a_usage_limit_and_one_esc_stops_it
    in_home do |home, project|
      with_screen(says("one"), says("two"), limited(3600), says("three"), home: home, project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "first #{"word " * 20}")
        answered(screen, "one")
        ask(screen, "second question")
        answered(screen, "two")
        ask(screen, "/compact")
        screen.wait_for("esc to stop waiting", "the wait of the summary was never shown")
        screen.key(:esc)
        screen.wait_for("Summary cancelled: the conversation is as it was")
        screen.wait_gone("esc to stop waiting")
        ask(screen, "third question")
        answered(screen, "three")

        assert_equal 4, server.requests.size
        assert_empty of(home, "compaction")
        refute_includes told(server.requests.last), SUMMARY_HEAD
      end
    end
  end

  def test_compact_goes_on_by_itself_when_the_limit_lifts
    in_home do |home, project|
      with_screen(says("one"), says("two"), limited(4), summary, home: home, project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "first #{"word " * 20}")
        answered(screen, "one")
        ask(screen, "second question")
        answered(screen, "two")
        ask(screen, "/compact keep the names")
        screen.wait_for("Usage limit reached. Resumes at")
        screen.wait_for("Summarized the conversation: about", within: 20)

        assert_equal 4, server.requests.size
        assert_includes told(server.requests.last), "Additional focus: keep the names"
        assert_equal(1, of(home, "compaction").size)
      end
    end
  end

  def test_a_summary_after_an_overflow_waits_out_a_usage_limit_and_the_run_goes_on
    in_home do |home, project|
      with_screen(says("one"), too_long, limited(4), summary, says("done-after"), home: home,
                                                                                   project: project) do |screen, server, _|
        ready(screen)
        ask(screen, "first #{"word " * 20}")
        answered(screen, "one")
        ask(screen, "second question")
        screen.wait_for("Usage limit reached. Resumes at")
        screen.wait_for("done-after", within: 20)

        assert_equal 5, server.requests.size
        assert_includes told(server.requests.last), SUMMARY_HEAD
        assert_equal(1, of(home, "context_edit").size)
      end
    end
  end

  def test_a_session_paused_during_a_summary_is_asked_about_and_goes_on
    in_home(window: true) do |home, project|
      print_run(filled(limited(3600)), "-p", *prompts("first", "second"), home: home, project: project) do |_out, err, status, _|
        assert_equal 1, status, err
      end
      with_screen(summary("kept in short"), says("unused"), args: ["--continue"], home: home,
                                                            project: project) do |screen, server, _|
        screen.wait_for("Go on from where it stopped?")
        screen.type("y")
        screen.wait_for("esc to stop waiting")

        assert_empty server.requests, "nothing goes out before the reset time"
      end
    end
  end

  def test_going_on_after_the_limit_of_a_summary_makes_the_summary_and_asks_nothing_again
    in_home(window: true) do |home, project|
      print_run(filled(limited(2)), "-p", *prompts("first", "second"), home: home, project: project) do |_out, err, status, _|
        assert_equal 1, status, err
      end
      with_screen(summary("kept in short"), says("unused"), args: ["--continue"], home: home,
                                                            project: project) do |screen, server, _|
        screen.wait_for("Go on from where it stopped?")
        screen.type("y")
        screen.wait_for("Summarized the conversation automatically: about", within: 20)
        screen.wait_until("the run never ended") { pauses(home).last["data"]["cleared"] }

        assert_equal 1, server.requests.size, "the finished answer was asked for again"
        assert_equal 1, of(home, "compaction").size
      end
    end
  end

  def writes(*items)
    FakeLLM.reply(FakeLLM.tool_events(["toolu_1", "todo", { items: items.map { |text| { text: text, status: "pending" } } }]))
  end

  def test_a_run_gone_on_with_after_a_limit_is_still_reminded_of_open_items
    in_home({}) do |home, project|
      print_run([writes("write the parser"), limited(2)], "-p", "work", home: home, project: project) do |_out, err, status, _|
        assert_equal 1, status, err
      end
      replies = [says("stopping"), says("still"), says("enough"), says("never")]
      with_screen(*replies, args: ["--continue"], home: home, project: project, rows: 40) do |screen, server, _|
        screen.wait_for("Go on from where it stopped?")
        screen.type("y")
        screen.wait_for("the to-do list is stuck", within: 20)

        assert_equal 3, server.requests.size
        assert_includes told(server.requests[1]), "The to-do list is not finished"
      end
    end
  end

  def two_turns(screen)
    ready(screen)
    ask(screen, "first #{"word " * 20}")
    answered(screen, "one")
    ask(screen, "second question")
    answered(screen, "two")
  end

  def test_three_limits_in_a_row_end_the_wait_of_a_summary
    in_home do |home, project|
      replies = [says("one"), says("two"), limited(2), limited(2), limited(2), summary]
      with_screen(*replies, home: home, project: project, rows: 40) do |screen, server, _|
        two_turns(screen)
        ask(screen, "/compact")
        screen.wait_for("Stopped after 3 usage limits in a row", within: 30)

        assert_equal 5, server.requests.size
        assert_empty of(home, "compaction")
        assert_equal "usage_limit", pauses(home).last.dig("data", "why")
      end
    end
  end

  def test_a_summary_cancelled_while_it_is_written_is_paid_for
    hanging = FakeLLM.reply([FakeLLM.message_start({ input_tokens: 777, output_tokens: 1 }),
                             *FakeLLM.text_block(0, "half").take(2)], finish: :hang)
    in_home do |home, project|
      with_screen(says("one"), says("two"), hanging, home: home, project: project) do |screen, server, _|
        two_turns(screen)
        ask(screen, "/compact")
        screen.wait_until("the summary was never asked for") { server.requests.size == 3 }
        sleep patient(0.5)
        screen.key(:esc)
        screen.wait_for("Summary cancelled: the conversation is as it was")
        paid = records(home).find { |one| one["customType"] == "tlruby.summary_usage" }

        assert_equal 777, paid&.dig("data", "usage", "input")
      end
    end
  end

  def test_going_on_from_a_limit_of_compact_says_that_nothing_was_left_to_ask
    in_home do |home, project|
      with_screen(says("one"), says("two"), limited(6), home: home, project: project) do |screen, _server, _|
        two_turns(screen)
        ask(screen, "/compact")
        screen.wait_for("esc to stop waiting")
        screen.key(:ctrl_c)
        screen.key(:ctrl_d)
        left(screen)
      end
      with_screen(says("unused"), args: ["--continue"], home: home, project: project) do |screen, server, _|
        screen.wait_for("Go on from where it stopped?")
        screen.type("y")
        screen.wait_for("nothing was left to ask the model", within: 20)

        assert_empty server.requests
        assert_equal [nil, true], pauses(home).last["data"].values_at("why", "cleared")
      end
    end
  end

  def test_esc_during_a_resumed_wait_gives_nothing_back_to_the_input_box
    in_home do |home, project|
      print_run([limited(3600)], "-p", "hello there", home: home, project: project) do |_out, err, status, _|
        assert_equal 1, status, err
      end
      with_screen(says("unused"), args: ["--continue"], home: home, project: project) do |screen, server, _|
        screen.wait_for("Go on from where it stopped?")
        screen.type("y")
        screen.wait_for("esc to stop waiting")
        screen.key(:esc)
        screen.wait_for("Operation aborted")
        screen.wait_gone("esc to stop waiting")

        assert_equal "", screen.input_lines.join.strip
        assert_empty server.requests
      end
    end
  end

  def test_a_stuck_to_do_list_and_a_full_window_leave_nothing_to_ask_about
    in_home({}) do |home, project|
      replies = [writes("one thing"), says("stopping"), says("still"), says("enough")]
      print_run(replies, "-p", "work", home: home, project: project) do |_out, err, status, _|
        assert_equal 1, status, err
        assert_includes err, "the to-do list is stuck"
      end
      assert_empty pauses(home)
    end
    in_home(window: true) do |home, project|
      print_run([counted("one", 39_000)], "-p", "huge #{"word " * 30_000}"[0, 100_000], home: home,
                                                                                        project: project) do |_out, err, _status, _|
        assert_includes err, "there is nothing left to summarize"
      end
      assert_empty pauses(home)
    end
  end

  def test_a_summary_that_was_refused_is_paid_for_in_the_session
    in_home(window: true) do |home, project|
      cut = FakeLLM.reply([FakeLLM.message_start({ input_tokens: 500, output_tokens: 1 }),
                           *FakeLLM.text_block(0, "half"), *FakeLLM.message_end("max_tokens")])
      print_run(filled(cut), "-p", *prompts("first", "second"), home: home, project: project) do |_out, err, status, _|
        assert_equal 0, status, err
        paid = records(home).find { |one| one["customType"] == "tlruby.summary_usage" }

        assert_equal ["claude-opus-5-5", 500], [paid.dig("data", "model"), paid.dig("data", "usage", "input")]
        total = TLRuby::Usage.by_model(records(home)) { false }.fetch(nil)
        assert_equal 45_500, total.input
        details = TLRuby::Session::Details.new(Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].first)
        details.step until details.done?
        assert_equal [0, total.cost], [details.report.summaries, details.report.cost.cost]
      end
    end
  end

  def test_a_failed_summary_is_in_the_error_log_once_without_the_conversation
    in_home(window: true) do |home, project|
      secret = "the secret words of the conversation"
      refusal = refused("invalid_request_error", "cannot summarize #{secret}", status: 400)
      print_run(filled(refusal), "-p", "#{secret} #{LONG}", *prompts("second"), home: home, project: project) do |_out, err, status, _|
        assert_equal 0, status, err
        lines = Dir[File.join(home, ".tlruby/agent/logs/errors.jsonl")].flat_map { |path| File.readlines(path) }
        logged = lines.select { |line| line.include?('"where":"compaction"') }

        assert_equal 1, logged.size, lines.join
        refute_includes logged.join, secret
      end
    end
  end

  def test_details_and_the_list_of_sessions_keep_to_do_notices_out_of_the_user_s_messages
    in_home({}) do |home, project|
      replies = [writes("one thing"), says("stopping"), says("still"), says("enough")]
      print_run(replies, "-p", "work", home: home, project: project) do |_out, _err, _status, _|
        path = Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].first
        details = TLRuby::Session::Details.new(path)
        details.step until details.done?

        assert_equal(records(home).count { |one| one["type"] == "message" }, details.report.messages)
        assert records(home).any? { |one| one["type"] == "custom_message" }, "no reminder was recorded"
      end
    end
  end

  def test_pi_s_compaction_settings_are_imported
    Dir.mktmpdir do |base|
      source = File.join(base, "pi")
      target = File.join(base, "tlruby")
      FileUtils.mkdir_p([source, target])
      settings = { "compaction" => { "enabled" => false, "reserveTokens" => 1000, "keepRecentTokens" => 2000 } }
      File.write(File.join(source, "settings.json"), JSON.generate(settings))
      TLRuby::FolderImport.new(source: source, target: target, kind: :pi, cwd: base).import(%i[settings])

      assert_equal settings, JSON.parse(File.read(File.join(target, "settings.json")))
    end
  end
end
