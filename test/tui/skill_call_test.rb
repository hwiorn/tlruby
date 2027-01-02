# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "json"
require "tlruby"
require "tlruby/session/export/page"
require_relative "../support/clocked_app"
require_relative "../support/session_files"
require_relative "../support/tui_session"

# A skill that was called is sent as the block of its SKILL.md; the screen and
# the exported page fold that block into one line.
module SkillCallScene
  BODY = "# Steps\n\nRead the <diff> first.\nThen say what is wrong."

  def setup
    @folder = ScreenFolder.make
  end

  def teardown = FileUtils.rm_rf(@folder)

  # What tlruby itself sends for +line+ with a skill named review.
  def sent(line = "/skill:review only the last commit")
    agent = File.join(@folder, "agent")
    path = File.join(agent, "skills", "review", "SKILL.md")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "---\ndescription: Reviews a change.\n---\n\n#{BODY}\n")
    TLRuby::Skills.load(home: @folder, cwd: @folder, trusted: false, agent_dir: agent).expand(line)
  end
end

class SkillCallTest < Minitest::Test
  include SkillCallScene
  include SessionFiles

  def setup
    super
    @clocked = ClockedApp.new(cols: 80, rows: 40)
  end

  def say(text)
    message = TLRuby::LLM::UserMessage.new(content: text)
    @clocked.app.receive(TLRuby::Agent::Event.new(type: "message_start", message: message))
    @clocked.settle
  end

  def expand
    @clocked.app.handle({ type: :key, key: "o", modifiers: [:ctrl], kind: :press })
    @clocked.draw
  end

  def screen = @clocked.lines.map(&:rstrip)

  def shown = screen.join("\n")

  def test_a_called_skill_is_one_line_and_the_words_typed_after_it
    message = sent
    say(message)

    assert(screen.any? { |line| line.start_with?(" ▸ [skill] review only the last commit (ctrl+o to expand)") }, shown)
    refute(screen.any? { |line| line.start_with?("▌only the last commit") }, shown)
    refute_includes shown, "Read the <diff> first."
    refute_includes shown, "<skill"
    refute_includes shown, "References are relative to"
    assert_equal message, sent, "what is sent stays the block"
  end

  def test_a_skill_called_without_words_is_the_line_alone
    say(sent("/skill:review"))

    # The line carries the button that copies the message.
    assert(screen.any? { |line| line.start_with?(" ▸ [skill] review (ctrl+o to expand)  ") }, shown)
    refute(screen.any? { |line| line.start_with?("▌") }, shown)
  end

  def test_ctrl_o_shows_the_skill_s_text_and_folds_it_again
    say(sent)
    expand

    assert(screen.any? { |line| line.start_with?(" ▾ [skill] review only the last commit") }, shown)
    assert_includes shown, "References are relative to"
    assert_includes shown, "Read the <diff> first."
    assert_includes shown, "Then say what is wrong."
    refute_includes shown, "to expand"
    expand

    assert(screen.any? { |line| line.start_with?(" ▸ [skill] review only the last commit (ctrl+o to expand)") }, shown)
    refute_includes shown, "Read the <diff> first."
  end

  def test_consecutive_called_skills_collapse_into_one_summary_line
    say(sent("/skill:review first"))
    say(sent("/skill:review second"))

    assert_includes shown, "▸ 2 skills loaded (review ×2)"
    expand
    assert_includes shown, "▾ [skill] review first"
    assert_includes shown, "▾ [skill] review second"
    expand
    assert_includes shown, "▸ 2 skills loaded (review ×2)"
  end

  def test_text_that_only_contains_such_a_tag_stays_as_it_is
    block = sent("/skill:review")
    ["see #{block}", "<skill tags> are written so:\n#{block}", block.delete_suffix("\n</skill>"), "#{block} and more", "#{block}\nmore",
     "<skill name=\"x\" location=\"/x/SKILL.md\">\nnot what tlruby writes\n</skill>",
     block.sub("References are relative to #{@folder}", "References are relative to /elsewhere")].each do |text|
      @clocked = ClockedApp.new(cols: 200, rows: 60)
      say(text)

      refute_includes shown, "[skill]", text
      assert_includes shown, "<skill name=", text
    end
  end

  def test_a_waiting_message_shows_the_skill_by_its_name
    waiting = TLRuby::TUI::Waiting.new
    waiting.follow([TLRuby::LLM::Text.new(sent)])
    waiting.follow([TLRuby::LLM::Text.new(sent("/skill:review"))])
    waiting.follow("a plain message")

    assert_equal [["◇ Queued (next)", "[skill] review only the last commit"], ["◇ Queued (next)", "[skill] review"],
                  ["◇ Queued (next)", "a plain message"]], waiting.rows
  end

  def test_the_exported_page_folds_the_skill
    record = { "type" => "message", "id" => "e0", "parentId" => nil,
               "message" => { "role" => "user", "content" => [{ "type" => "text", "text" => sent }] } }
    page = TLRuby::Session::Export::Page.render({ "cwd" => @folder }, "skill", [record], pause: -> {})

    assert_match(%r{<details><summary>\[skill\] review</summary><pre>References are relative to [^<]*\n\n# Steps}, page)
    assert_includes page, "Read the &lt;diff&gt; first."
    assert_match(%r{</details>.*only the last commit}m, page)
    refute_includes page, "&lt;skill name="
  end
end

# A call that is shown outside the conversation, as a preview or as earlier
# input, is the line that was typed.
class SkillCallTypedTest < Minitest::Test
  include SkillCallScene
  include SessionFiles

  NOBODY = ->(_) { false }
  REVIEW = ->(name) { name == "review" }

  def saved(text)
    { "type" => "message", "message" => { "role" => "user", "content" => [{ "type" => "text", "text" => text }] } }
  end

  def listed(**options)
    write_session(File.join(@folder, "one.jsonl"), header(@folder), said("01", nil, "user", sent))
    TLRuby::Session::List.new(@folder, **options).all.map(&:title)
  end

  def test_the_typed_line_uses_the_name_that_calls_the_skill
    call = TLRuby::SkillCall.read(sent)

    assert_equal "/review only the last commit", call.typed(NOBODY)
    assert_equal "/skill:review only the last commit", call.typed(REVIEW)
    assert_equal "/review", TLRuby::SkillCall.read(sent("/skill:review")).typed(NOBODY)
  end

  def test_a_skill_whose_name_has_a_space_is_typed_with_its_long_name
    call = TLRuby::SkillCall.new(name: "my review", content: "", rest: "now")

    assert_equal "/skill:my review now", call.typed(NOBODY)
  end

  def test_the_input_history_of_a_reopened_session_holds_what_was_typed
    { NOBODY => "/review only the last commit", REVIEW => "/skill:review only the last commit" }.each do |taken, typed|
      history = TLRuby::TUI::History.new(taken)

      history.load([saved(sent)])

      assert_equal [typed], history.entries
    end
  end

  def test_the_list_of_sessions_shows_what_was_typed
    assert_equal ["/review only the last commit"], listed
    assert_equal ["/skill:review only the last commit"], listed(taken: REVIEW)
  end
end

# The real program on a terminal: what is sent and saved, and a saved session
# opened again.
class SkillCallEndToEndTest < Minitest::Test
  include SkillCallScene
  include SessionFiles
  include TUISession

  def test_the_program_folds_the_call_and_sends_and_saves_the_block
    home = File.join(@folder, "home")
    project = File.join(@folder, "project")
    path = File.join(home, ".tlruby", "agent", "skills", "review", "SKILL.md")
    FileUtils.mkdir_p([project, File.dirname(path)])
    File.write(path, "---\ndescription: Reviews a change.\n---\n\n#{BODY}\n")
    with_screen(says("looked"), home: home, project: project, rows: 40) do |screen, server|
      ready(screen)
      ask(screen, "/skill:review only the last commit")
      screen.wait_for("looked")

      assert_includes screen.text, "▸ [skill] review only the last commit (ctrl+o to expand)"
      refute_includes screen.text, "▌only the last commit"
      refute_includes screen.text, "Then say what is wrong."
      asked = server.requests.last.json.fetch("messages").last.fetch("content")
      assert_block(asked.is_a?(String) ? asked : asked.first.fetch("text"), path)
      screen.type("\x0F")
      screen.wait_for("Then say what is wrong.", "Ctrl+O did not open the skill")
      quit(screen)
    end
    saved = records(session_files(home).fetch(0)).find { |record| record.dig("message", "role") == "user" }
    assert_block(saved.dig("message", "content", 0, "text"), path)
    reopen(home, project)
  end

  private

  def assert_block(text, path)
    assert text.start_with?("<skill name=\"review\" location=\"#{path}\">\n"), text
    assert text.end_with?("Then say what is wrong.\n</skill>\n\nonly the last commit"), text
  end

  def reopen(home, project)
    with_screen(args: ["--continue"], home: home, project: project, rows: 40) do |screen, *|
      screen.wait_for("looked", "the session was not opened again")

      assert_includes screen.text, "▸ [skill] review only the last commit (ctrl+o to expand)"
      refute_includes screen.text, "▌only the last commit"
      refute_includes screen.text, "Then say what is wrong."
      typed = "/review only the last commit"
      screen.type("\e[A")
      screen.wait_until("the earlier input was not the typed line") { screen.input_lines.join.include?(typed) }
      screen.key(:ctrl_c)
      ask(screen, "/resume")
      screen.wait_for("Resume session")
      screen.wait_for("→ only the last commit", "the list did not name what was typed")
      refute_includes screen.text, "<skill"
      screen.key(:esc)
      screen.wait_gone("Resume session")
      quit(screen)
    end
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end
end
