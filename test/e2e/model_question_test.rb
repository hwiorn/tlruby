# frozen_string_literal: true

require "test_helper"
require "json"
require "timeout"
require "support/pty_screen"
require "support/fake_llm"
require "support/saved_sessions"
require "support/terminal_env"
require "support/tui_session"
require "tlruby"
require "tlruby/tui/popup"

class ModelQuestionTest < Minitest::Test
  include TUISession

  ASKING = File.expand_path("../support/tlruby_asking", __dir__)
  DOWN = "\e[B"
  TYPED = "Type an answer"

  def question(id, text, options, **more) = [id, "ask", { question: text, options: options, **more }]

  # The tool_result block of the call +id+ in the last request that carries it.
  def result_of(server, id)
    blocks = server.requests.reverse_each.lazy.flat_map { |request| request.json.fetch("messages") }
                   .flat_map { |message| Array(message["content"]).grep(Hash) }
    blocks.find { |block| block["type"] == "tool_result" && block["tool_use_id"] == id } ||
      flunk("no result of call #{id} reached the model")
  end

  def result_text(block)
    Array(block["content"]).map { |part| part.is_a?(Hash) ? part["text"].to_s : part.to_s }.join
  end

  # +text+ inside a window's frame, not in the transcript's row of the call.
  def framed(text) = /│.*#{Regexp.escape(text)}/

  def choose_row(screen, name)
    screen.wait_until("the row #{name} was never selected") do
      next true if screen.text.include?("→ #{name}")

      screen.type(DOWN)
      sleep 0.1
      false
    end
    screen.key(:enter)
  end

  def mark_row(screen, name)
    screen.wait_until("the row #{name} was never selected") do
      next true if screen.text.match?(/→ \[.\] #{name}/)

      screen.type(DOWN)
      sleep 0.1
      false
    end
    screen.type(" ")
    screen.wait_for("[x] #{name}")
  end

  # The approval window answers only after it was seen for a while.
  def settle_approval(screen)
    screen.wait_for("Approve this call?")
    screen.wait_for("→ No")
    sleep TLRuby::TUI::Popup::Approval::QUIET + 0.3
  end

  def prints(url, *args, **options)
    Timeout.timeout(60) { FakeLLM.tlruby(url, *args, **options) }
  end

  # allium:model-question-round-trip
  def test_question_returns_one_many_or_typed_answers_to_the_same_call
    replies = [calls(question("q-one", "Which colour?", %w[alpha bravo charlie])), says("one-done"),
               calls(question("q-many", "Which parts?", %w[delta echo foxtrot], multiple: true)), says("many-done"),
               calls(question("q-typed", "Which name?", %w[golf hotel])), says("typed-done")]
    with_screen(*replies) do |screen, server, _project|
      ready(screen)
      ask(screen, "first")
      screen.wait_for(framed("Which colour?"))
      %w[alpha bravo charlie].each { |option| screen.wait_for(framed(option)) }
      choose_row(screen, "bravo")
      answered(screen, "one-done")

      ask(screen, "second")
      screen.wait_for(framed("Which parts?"))
      mark_row(screen, "delta")
      mark_row(screen, "foxtrot")
      screen.key(:enter)
      answered(screen, "many-done")

      ask(screen, "third")
      screen.wait_for(framed("Which name?"))
      choose_row(screen, TYPED)
      screen.type("한글 답 ✓")
      screen.wait_for("한글 답 ✓")
      screen.key(:enter)
      answered(screen, "typed-done")

      offered = server.requests.first.json.fetch("tools").find { |tool| tool["name"] == "ask" }
      refute_nil offered, "the model was not offered the ask tool"
      assert_equal %w[multiple options question], offered.fetch("input_schema").fetch("properties").keys.sort

      one = result_text(result_of(server, "q-one"))
      assert_includes one, "bravo"
      refute_match(/alpha|charlie/, one)
      many = result_text(result_of(server, "q-many"))
      assert_includes many, "delta"
      assert_includes many, "foxtrot"
      refute_includes many, "echo"
      typed = result_text(result_of(server, "q-typed"))
      assert_includes typed, "한글 답 ✓"
      refute_match(/golf|hotel/, typed)
      assert_equal 6, server.requests.size
    end
  end

  # allium:model-question-round-trip
  def test_escape_and_no_screen_have_distinct_immediate_results
    with_screen(calls(question("q-esc", "Go on?", %w[alpha bravo])), says("after-esc")) do |screen, server, _project|
      ready(screen)
      ask(screen, "go")
      screen.wait_for(framed("Go on?"))
      screen.key(:esc)
      answered(screen, "after-esc")
      text = result_text(result_of(server, "q-esc"))
      assert_match(/unanswered/i, text)
      refute_match(/unable to ask/i, text)
      refute_match(/alpha|bravo/, text)
    end

    [["-p", "go"], ["--mode", "json", "go"]].each do |args|
      asking = FakeLLM.reply(FakeLLM.tool_events(question("q-none", "Go on?", %w[alpha bravo])))
      FakeLLM.run(asking, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
        _out, err, status = prints(url, *args, stdin: "stdin-reply\n")

        assert_equal 0, status.exitstatus, err
        assert_includes server.requests.first.json.fetch("tools").map { |tool| tool["name"] }, "ask"
        text = result_text(result_of(server, "q-none"))
        assert_match(/unable to ask/i, text)
        refute_match(/unanswered|stdin-reply|alpha|bravo/i, text)
        assert_equal 2, server.requests.size
      end
    end
  end

  # allium:model-question-round-trip
  def test_the_time_limit_closes_a_model_question_that_nobody_answers
    ScreenFolder.make do |home|
      agent = File.join(home, ".tlruby", "agent")
      FileUtils.mkdir_p(agent, mode: 0o700)
      File.write(File.join(agent, "settings.json"), JSON.generate({ limits: { seconds: 3 } }), perm: 0o600)
      asking = calls(question("q-late", "Go on?", %w[alpha bravo]))

      with_screen(asking, says("never"), home: home) do |screen, server, _project|
        ready(screen)
        ask(screen, "go")
        screen.wait_for(framed("Go on?"))
        screen.wait_for("time limit of 3 s reached", "the question held the run past its time limit", within: 8)
        screen.wait_until("the question stayed on screen") { screen.lines.none?(framed("Go on?")) }
        assert_equal 1, server.requests.size
        screen.key(:ctrl_d)
        assert_equal 0, left(screen)
      end
    end
  end

  # allium:model-question-round-trip
  def test_a_question_cannot_steal_an_approval_or_answer_a_later_call
    todo = ["c-todo", "todo", { items: [{ text: "finish the work", status: "pending" }] }]
    both = calls(question("q-first", "First question?", %w[alpha bravo]),
                 question("q-second", "Second question?", %w[Yes charlie]),
                 ["c-bash", "bash", { command: "touch approved-by-nobody" }])
    with_screen(calls(todo), both, says("all-done"), says("nothing-left"), command: ASKING) do |screen, server, project|
      ready(screen)
      ask(screen, "go")
      screen.wait_for(framed("First question?"))
      sleep 1.0
      assert_equal 2, server.requests.size, "the model was polled while the user was deciding"
      refute_match framed("Second question?"), screen.text
      refute_includes screen.text, "Approve this call?"

      screen.key(:esc)
      screen.wait_for(framed("Second question?"))
      refute_includes screen.text, "Approve this call?"
      choose_row(screen, "Yes")

      settle_approval(screen)
      refute_path_exists File.join(project, "approved-by-nobody")
      screen.key(:enter)
      screen.wait_until("no request after the refusal") { server.requests.size >= 3 }

      first = result_text(result_of(server, "q-first"))
      assert_match(/unanswered/i, first)
      refute_match(/alpha|bravo|Yes/, first)
      second = result_text(result_of(server, "q-second"))
      assert_includes second, "Yes"
      refute_match(/charlie/, second)
      refute_path_exists File.join(project, "approved-by-nobody")
    end
  end

  # allium:model-question-round-trip
  def test_model_labels_are_inert_and_bad_choices_are_rejected
    bad = {
      "empty" => [{ question: "Q?", options: [] }, /options/],
      "duplicate" => [{ question: "Q?", options: %w[a a] }, /options/],
      "blank" => [{ question: "Q?", options: ["a", ""] }, /options/],
      "number" => [{ question: "Q?", options: ["a", 2] }, /options/],
      "unasked" => [{ options: %w[a b] }, /question/],
      "flag" => [{ question: "Q?", options: %w[a b], multiple: "yes" }, /multiple/]
    }
    rejected = FakeLLM.reply(FakeLLM.tool_events(*bad.map { |id, (input, _)| [id, "ask", input] }))
    FakeLLM.run(rejected, FakeLLM.reply(FakeLLM.text_events("done"))) do |url, server|
      _out, err, status = prints(url, "-p", "go")

      assert_equal 0, status.exitstatus, err
      bad.each do |id, (_, named)|
        block = result_of(server, id)
        assert_equal true, block["is_error"], "#{id} was accepted"
        assert_match named, result_text(block), id
        refute_match(/unable to ask/i, result_text(block), id)
      end
    end

    hostile = "red\e]0;pwned\a"
    replies = [calls(question("q-label", "Pick\e]0;pwned\a one", ["Always", hostile])),
               calls(["c-bash", "bash", { command: "touch granted-by-label" }]), says("labels-done")]
    with_screen(*replies, command: ASKING) do |screen, server, project|
      ready(screen)
      ask(screen, "go")
      screen.wait_for(framed("Pick"))
      screen.wait_for(framed("Always"))
      refute_includes screen.output, "\e]0;pwned"
      choose_row(screen, "Always")

      settle_approval(screen)
      screen.key(:enter)
      answered(screen, "labels-done")

      assert_includes result_text(result_of(server, "q-label")), "Always"
      refute_path_exists File.join(project, "granted-by-label")
    end
  end

  # Opens a question that takes several answers, none of them marked yet.
  def with_nothing_marked
    asking = calls(question("q-some", "Which parts?", %w[alpha bravo], multiple: true))
    with_screen(asking, says("some-done")) do |screen, server, _project|
      ready(screen)
      ask(screen, "go")
      screen.wait_for(/→ \[ \] alpha/)
      yield screen, server
    end
  end

  # Presses Enter, then Space. Keys are read in order, so the mark shows only
  # once Enter was handled; an Enter that answered shows the next reply instead.
  def enter_is_ignored(screen, server)
    screen.key(:enter)
    screen.type(" ")
    screen.wait_until("neither the mark nor the next reply appeared") do
      screen.text.include?("[x] alpha") || screen.text.include?("some-done")
    end
    answer = -> { "Enter with nothing marked answered the call: #{result_text(result_of(server, "q-some"))}" }
    assert_equal 1, server.requests.size, answer
    assert_match framed("[x] alpha"), screen.text
  end

  # allium:model-question-round-trip
  def test_enter_with_nothing_marked_waits_for_a_nonempty_answer
    with_nothing_marked do |screen, server|
      enter_is_ignored(screen, server)
      screen.key(:enter)
      answered(screen, "some-done")

      text = result_text(result_of(server, "q-some"))
      assert_includes text, JSON.generate(["alpha"])
      refute_includes text, "bravo"
      assert_equal 2, server.requests.size
    end
  end

  # allium:model-question-round-trip
  def test_escape_after_enter_with_nothing_marked_leaves_the_question_unanswered
    with_nothing_marked do |screen, server|
      enter_is_ignored(screen, server)
      screen.type(" ")
      screen.wait_for("[ ] alpha")
      screen.key(:esc)
      answered(screen, "some-done")

      text = result_text(result_of(server, "q-some"))
      assert_match(/unanswered/i, text)
      refute_match(/alpha|bravo|\[\]/, text)
      assert_equal 2, server.requests.size
    end
  end
end
