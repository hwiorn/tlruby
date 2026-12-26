# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "support/tui_session"
require "tlruby/project_trust"
require_relative "support/clocked_app"
require "tlruby/cli/first_run"

# REQ-SKILL-8: a built-in command, a prompt template, the user's skill and a
# shipped skill can have one name. The first of these has "/name"; "/prompt:name"
# and "/skill:name" always call the template and the skill.
# What the screen reads of the templates and skills that were found.
Offered = Struct.new(:templates, :skills)

class CommandNamesTest < Minitest::Test
  include TUISession

  ENVIRONMENT = { "CLAUDE_CONFIG_DIR" => nil }.freeze

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-names"))
    @home = File.join(@dir, "home")
    @repo = File.join(@dir, "repo")
    FileUtils.mkdir_p([agent, File.join(@repo, ".git")])
  end

  def teardown = FileUtils.remove_entry(@dir)

  def agent = File.join(@home, ".tlruby", "agent")

  def mine = File.join(agent, "prompts")

  def theirs = File.join(@repo, ".tlruby", "prompts")

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def template(name, content = "Template #{name}.", folder: mine) = write(File.join(folder, "#{name}.md"), content)

  def skill(name, folder: File.join(agent, "skills"))
    write(File.join(folder, name, "SKILL.md"), "---\ndescription: Does #{name}.\n---\nSteps of #{name}.\n")
  end

  def trust = TLRuby::ProjectTrust.new(home: @home, agent_dir: agent).save(@repo, true)

  # What the real program sends for each line given with -p, and what it says.
  def run_tlruby(*args, lines:)
    FakeLLM.run(*Array.new(lines.size) { FakeLLM.reply(FakeLLM.text_events("ok")) }) do |url, server|
      _out, err, status = FakeLLM.tlruby(url, "-p", *args, *lines, env: ENVIRONMENT, home: @home, chdir: @repo)
      assert_equal 0, status.exitstatus, err
      sent = server.requests.map { |request| request.json.fetch("messages").last.fetch("content").first.fetch("text") }
      return [sent, FakeLLM.but_unlisted(err)]
    end
  end

  def sent_for(*lines, args: [])
    sent, err = run_tlruby(*args, lines: lines)
    assert_equal "", err
    sent
  end

  def on_screen(*replies, args: [], &block)
    with_screen(*replies, args: args, env: ENVIRONMENT, home: @home, project: @repo, rows: 60, cols: 120, &block)
  end

  # What the commands of a screen list for what is typed.
  def listed(commands, typed) = commands.suggest(typed).map(&:name)

  # What the user said last, without the note tlruby puts behind it.
  def said(request)
    texts = request.json.fetch("messages").map do |message|
      content = message.fetch("content")
      content.is_a?(String) ? content : content.filter_map { |block| block["text"] }.join
    end
    texts.reject { |text| text.start_with?("<tlruby-note>") }.last
  end

  def assert_skill(name, words, text)
    assert text.start_with?("<skill name=\"#{name}\" location="), text
    assert_includes text, "Steps of #{name}."
    assert text.end_with?("</skill>#{"\n\n#{words}" unless words.empty?}"), text
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  # Types +typed+ and returns the screen once the suggestions for it hold a line
  # like +wanted+, then takes the line away.
  def suggested(screen, typed, wanted)
    screen.type(typed)
    screen.wait_for(wanted, "#{typed} did not suggest #{wanted.inspect}")
    shown = screen.text
    screen.type("\x15")
    screen.wait_until("the list did not close") { screen.text.lines.grep(wanted).empty? }
    shown
  end

  def test_the_built_in_names_are_those_of_the_commands_of_the_screen
    commands = ClockedApp.new.app.instance_variable_get(:@commands)

    assert_equal commands.names.sort, TLRuby::CommandNames::BUILTIN.sort
  end

  # ledger: REQ-SKILL-8 input_classes "기본 명령과 같은 이름의 템플릿"
  def test_a_template_named_like_a_built_in_command_is_called_by_its_long_name
    template("status", "Template status $1.")

    assert_equal ["/status x", "Template status x."], sent_for("/status x", "/prompt:status x")

    on_screen(says("one-done")) do |screen, server|
      screen.wait_for("/status is another command: run the prompt template status as /prompt:status")
      list = suggested(screen, "/statu", /prompt:status +\(tlruby\) Template status/)
      assert_match(/^\s*(?:→ )?status +Show version/, list)
      ask(screen, "/status")
      screen.wait_for("Session id:", "the built-in command did not run")
      assert_empty server.requests
      close_window(screen)
      ask(screen, "/prompt:status now")
      answered(screen, "one-done")

      assert_equal "Template status now.", said(server.requests.last)
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 input_classes "기본 명령과 같은 이름의 스킬"
  def test_a_skill_named_like_a_built_in_command_is_called_by_its_long_name
    skill("status")

    plain, called = sent_for("/status", "/skill:status now")

    assert_equal "/status", plain
    assert_skill("status", "now", called)

    on_screen(says("one-done")) do |screen, server|
      screen.wait_for("/status is another command: run the skill status as /skill:status")
      suggested(screen, "/statu", /skill:status +\(tlruby\) Does status/)
      ask(screen, "/skill:status now")
      answered(screen, "one-done")

      assert_skill("status", "now", said(server.requests.last))
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 input_classes "템플릿과 스킬이 같은 이름"
  def test_a_template_has_the_short_name_over_a_skill_of_the_same_name
    template("deploy")
    template("review")
    skill("deploy", folder: File.join(@repo, ".tlruby", "skills"))
    trust

    short, long, prompt, review, shipped = sent_for("/deploy a", "/skill:deploy a", "/prompt:deploy a", "/review",
                                                    "/skill:review")

    assert_equal ["Template deploy.", "Template deploy.", "Template review."], [short, prompt, review]
    assert_skill("deploy", "a", long)
    assert shipped.start_with?("<skill name=\"review\" location=\"#{TLRuby::Skills::BUILTIN}"), shipped

    on_screen do |screen, *|
      ready(screen)
      list = suggested(screen, "/deplo", /skill:deploy +\(project\) Does deploy/)
      assert_match(/^\s*(?:→ )?deploy +Template deploy/, list)
      assert_equal 1, list.scan(/deploy +Template deploy/).size, list
      suggested(screen, "/revie", /skill:review +\(built-in\)/)
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 input_classes "/prompt: 뒤에 없는 이름"
  def test_an_unknown_long_prompt_name_is_sent_as_text_like_an_unknown_skill_name
    template("review")
    lines = ["/prompt:nothing go", "/skill:nothing go", "/prompt:", "/prompt:reviews"]

    assert_equal lines, sent_for(*lines)
    assert_equal ["/prompt:review", "/review"], sent_for("/prompt:review", "/review", args: ["-np", "-ns"])

    on_screen(says("one-done"), says("two-done")) do |screen, server|
      ready(screen)
      ask(screen, "/prompt:nothing go")
      answered(screen, "one-done")
      ask(screen, "/skill:nothing go")
      answered(screen, "two-done")

      assert_equal lines.first(2), server.requests.map { |request| said(request) }
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 input_classes "/prompt:이름 뒤에 인자"
  def test_the_words_after_a_long_prompt_name_fill_the_template_as_after_the_short_one
    template("fill", "[$1][$2][${@:2}][$ARGUMENTS]")

    ["", " a 'b c'  d", "\nfirst second", "\t\"x y\""].each do |words|
      short, long = sent_for("/fill#{words}", "/prompt:fill#{words}")

      assert_equal short, long, words.inspect
    end
    assert_equal ["[a][b c][b c d][a b c d]"], sent_for("/prompt:fill a 'b c'  d")
  end

  # ledger: REQ-SKILL-8 input_classes "템플릿과 스킬이 같은 이름"
  def test_a_name_with_a_space_has_no_short_name_and_is_called_by_its_long_name
    template("my review", "Mine $1.")
    skill("my skill")

    sent, err = run_tlruby(lines: ["/my review now", "/prompt:my review now", "/skill:my skill now"])

    # A skill with such a name is warned about when it is read, as before.
    assert_includes err, "name contains invalid characters"
    assert_equal ["/my review now", "Mine now."], sent.first(2)
    assert_skill("my skill", "now", sent.last)

    on_screen(says("one-done")) do |screen, server|
      screen.wait_for("a name with a space has no /my review: run the prompt template my review as /prompt:my review")
      screen.wait_for("a name with a space has no /my skill: run the skill my skill as /skill:my skill")
      ask(screen, "/prompt:my review here")
      answered(screen, "one-done")

      assert_equal "Mine here.", said(server.requests.last)
      quit(screen)
    end
  end

  def test_a_long_name_typed_in_full_is_sent_as_typed_beside_a_longer_one_that_is_listed
    skill("pdf")
    skill("pdf-export")
    template("pdf-export")
    template("note")
    template("note-long")
    skill("note-long")
    template("status-note")

    on_screen(says("one-done"), says("two-done")) do |screen, server|
      ready(screen)
      ask(screen, "/skill:pdf")
      answered(screen, "one-done")
      ask(screen, "/prompt:note")
      answered(screen, "two-done")

      sent = server.requests.map { |request| said(request) }
      assert_skill("pdf", "", sent.first)
      assert_equal "Template note.", sent.last
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 state_order "실행 중에 부름"
  def test_a_long_name_typed_during_a_run_is_filled_in
    template("status", "Template status $1.")
    skill("status")
    first = says("one-", "done", pause: 1.5)

    on_screen(first, says("two-done"), says("three-done")) do |screen, server|
      ready(screen)
      ask(screen, "go")
      screen.wait_for("one-")
      screen.type("/prompt:status follow\e\r")
      screen.wait_for("Follow-up: /prompt:status follow")
      ask(screen, "/skill:status steer")
      screen.wait_for("Steering:")
      answered(screen, "three-done")

      sent = server.requests.drop(1).map { |request| said(request) }
      assert_skill("status", "steer", sent.first)
      assert_equal "Template status follow.", sent.last
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 state_order "/skills에서 끄고 켠 뒤"
  def test_a_skill_switched_off_and_on_keeps_its_long_name_and_is_not_named_again
    skill("status")
    note = "run the skill status as /skill:status"

    on_screen(says("one-done")) do |screen, server|
      screen.wait_for(note)
      ask(screen, "/skills")
      screen.wait_for("Space: on, name-only")
      screen.type("   ")
      screen.wait_for(/\boff\b.*status/)
      screen.key(:esc)
      screen.wait_gone("characters in every prompt")
      ask(screen, "/skill:status now")
      screen.wait_for("skill status is off")
      assert_empty server.requests
      ask(screen, "/skills")
      screen.wait_for("Space: on, name-only")
      screen.type(" ")
      screen.wait_for(/\bon\b.*status/)
      screen.key(:esc)
      screen.wait_gone("characters in every prompt")
      suggested(screen, "/statu", /skill:status +\(tlruby\)/)
      ask(screen, "/skill:status now")
      answered(screen, "one-done")

      assert_skill("status", "now", said(server.requests.last))
      assert_equal 1, screen.text.scan(note).size, screen.text
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 state_order "-p로 긴 이름을 부름"
  def test_print_mode_calls_long_names
    template("status", "Template status $@.")
    skill("status")

    sent = sent_for("/prompt:status a b", "/skill:status c")

    assert_equal "Template status a b.", sent.first
    assert_skill("status", "c", sent.last)
  end

  # ledger: REQ-SKILL-8 dependency_failure "읽을 수 없는 템플릿"
  def test_an_unreadable_template_takes_no_name
    skip "root reads anything" if Process.uid.zero?

    locked = template("deploy")
    File.chmod(0o000, locked)
    skill("deploy")

    sent, err = run_tlruby(lines: ["/deploy a", "/prompt:deploy a"])

    assert_skill("deploy", "a", sent.first)
    assert_equal "/prompt:deploy a", sent.last
    assert_includes err, "#{locked}: cannot be read (Errno::EACCES)"
  end

  # ledger: REQ-SKILL-8 trust_boundary "신뢰하지 않은 프로젝트의 템플릿은 긴 이름으로도 부를 수 없음"
  def test_a_template_of_an_untrusted_project_has_no_long_name_either
    template("deploy", folder: theirs)
    template("status", folder: theirs)
    lines = ["/prompt:deploy", "/deploy", "/prompt:status"]

    sent, = run_tlruby("--no-approve", lines: lines)

    assert_equal lines, sent
    assert_equal lines, run_tlruby(lines: lines).first
  end

  # ledger: REQ-SKILL-8 trust_boundary "신뢰한 프로젝트도 핵심 기본 명령을 대신하지 못함"
  def test_a_trusted_project_does_not_replace_a_core_command
    template("status", folder: theirs)
    template("quit", folder: theirs)
    skill("new", folder: File.join(@repo, ".tlruby", "skills"))
    trust

    assert_equal ["/status", "/quit now", "/new", "Template status."],
                 sent_for("/status", "/quit now", "/new", "/prompt:status")

    on_screen(says("one-done")) do |screen, server|
      ready(screen)
      ask(screen, "/status")
      screen.wait_for("Session id:", "the built-in command did not run")
      assert_empty server.requests
      close_window(screen)
      # A command that takes no argument makes the line text, and it stays text.
      ask(screen, "/quit now")
      answered(screen, "one-done")

      assert_equal "/quit now", said(server.requests.last)
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 observability "겹친 이름이 있으면 어떻게 부르는지 한 번 알려 준다"
  def test_each_clash_is_named_once_with_how_to_call_what_lost_the_short_name
    template("model")
    template("deploy")
    template("review")
    skill("status")
    skill("deploy")
    notes = ["Warning: /model is another command: run the prompt template model as /prompt:model",
             "Warning: /status is another command: run the skill status as /skill:status",
             "Warning: /deploy is another command: run the skill deploy as /skill:deploy"]

    on_screen do |screen, *|
      notes.each { |note| screen.wait_for(note) }
      ask(screen, "/skills")
      screen.wait_for("Space: on, name-only")
      screen.key(:esc)
      screen.wait_gone("characters in every prompt")

      notes.each { |note| assert_equal 1, screen.text.scan(note).size, screen.text }
      assert_equal 3, screen.text.scan("Warning:").size, screen.text
      refute_includes screen.text, "run the skill review"
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 core commands "protected"
  def test_the_core_commands_are_all_but_those_listed_as_replaceable
    names = TLRuby::CommandNames

    assert_empty names::REPLACEABLE - names::BUILTIN
    assert_equal %w[compact hooks model new quit resume rewind skills status], (names::BUILTIN - names::REPLACEABLE).sort
  end

  # ledger: REQ-SKILL-8 core commands "protected"
  def test_a_core_command_is_replaced_by_neither_a_template_nor_a_skill
    template("status")
    skill("model")

    assert_equal ["/status", "/model"], sent_for("/status", "/model")

    on_screen do |screen, server|
      screen.wait_for("run the skill model as /skill:model")
      ask(screen, "/status")
      screen.wait_for("Session id:", "the built-in command did not run")

      assert_empty server.requests
      refute_includes screen.text, "is now"
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 core commands "replaced by a template"
  def test_a_template_takes_the_name_of_a_built_in_command_that_is_not_core
    path = template("copy", "Template copy $1.")

    on_screen(says("one-done")) do |screen, server|
      screen.wait_for("/copy is now #{path[0, 40]}")
      screen.wait_for("/tlruby:copy")
      list = suggested(screen, "/cop", /tlruby:copy +Copy/)

      assert_match(/^\s*(?:→ )?copy +Template copy/, list)
      ask(screen, "/tlruby:copy")
      screen.wait_for("No agent messages to copy yet.", "the built-in command did not run")
      assert_empty server.requests
      ask(screen, "/copy this")
      answered(screen, "one-done")

      assert_equal "Template copy this.", said(server.requests.last)
      assert_equal 1, screen.text.scan("/copy is now").size, screen.text
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 input_classes "핵심이 아닌 기본 명령과 같은 이름의 스킬"
  def test_a_skill_takes_the_name_of_a_built_in_command_that_is_not_core
    skill("export")

    on_screen(says("one-done")) do |screen, server|
      screen.wait_for("/tlruby:export")
      ask(screen, "/export now")
      answered(screen, "one-done")

      assert_skill("export", "now", said(server.requests.last))
      ask(screen, "/tlruby:export out.jsonl")
      screen.wait_until("the built-in command did not export") { File.exist?(File.join(@repo, "out.jsonl")) }

      assert_equal 1, server.requests.size
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 input_classes "대신한 기본 명령을 /tlruby:이름으로 부름"
  def test_the_built_in_prefix_keeps_the_arguments_and_their_completions
    template("thinking")

    on_screen do |screen, server|
      screen.wait_for("/tlruby:thinking")
      suggested(screen, "/tlruby:thinking lo", /→ low/)
      ask(screen, "/tlruby:thinking low")
      screen.wait_for("Thinking level: low", "the level did not change")

      assert_empty server.requests
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 core commands "/tlruby:NAME without a clash"
  def test_the_built_in_prefix_calls_every_built_in_command_and_is_not_listed_without_a_clash
    on_screen do |screen, server|
      ready(screen)
      screen.type("/tlruby")
      screen.wait_for("/tlruby")

      refute_match(/→ /, screen.text)
      screen.type("\x15")
      suggested(screen, "/tlruby:thinking lo", /→ low/)
      ask(screen, "/tlruby:status")
      screen.wait_for("Session id:", "the built-in command did not run")

      assert_empty server.requests
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 core commands "trusted project"
  def test_a_trusted_project_replaces_a_command_that_is_not_core
    template("usage", "Template usage.", folder: theirs)
    skill("name", folder: File.join(@repo, ".tlruby", "skills"))
    trust

    plain, called = sent_for("/usage", "/name x")

    assert_equal "Template usage.", plain
    assert_skill("name", "x", called)
  end

  # ledger: REQ-SKILL-8 trust_boundary "신뢰하지 않은 프로젝트는 어떤 기본 명령도 대신하지 못함"
  def test_an_untrusted_project_replaces_nothing
    template("usage", folder: theirs)
    skill("name", folder: File.join(@repo, ".tlruby", "skills"))
    lines = ["/usage", "/name x"]

    assert_equal lines, run_tlruby("--no-approve", lines: lines).first

    on_screen(args: ["--no-approve"]) do |screen, server|
      ready(screen)
      ask(screen, "/usage")
      screen.wait_for("Usage of this session", "the built-in command did not run")

      assert_empty server.requests
      refute_includes screen.text, "is now"
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 core commands "switched off and on"
  def test_a_skill_switched_off_gives_the_name_back_and_takes_it_again_when_on
    skill("copy")

    on_screen(says("one-done")) do |screen, server|
      screen.wait_for("/tlruby:copy")
      ask(screen, "/skills")
      screen.wait_for("Space: on, name-only")
      screen.type("   ")
      screen.wait_for(/\boff\b.*copy/)
      screen.key(:esc)
      screen.wait_gone("characters in every prompt")
      ask(screen, "/copy")
      screen.wait_for("No agent messages to copy yet.", "the name did not go back")
      assert_empty server.requests
      ask(screen, "/skills")
      screen.wait_for("Space: on, name-only")
      screen.type(" ")
      screen.wait_for(/\bon\b.*copy/)
      screen.key(:esc)
      screen.wait_gone("characters in every prompt")
      ask(screen, "/copy now")
      answered(screen, "one-done")

      assert_skill("copy", "now", said(server.requests.last))
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 core commands "keys call the built-in action"
  def test_a_key_calls_the_built_in_action_and_not_what_replaced_its_command
    template("copy")

    on_screen do |screen, server|
      screen.wait_for("/tlruby:copy")
      screen.type("\x18")
      screen.wait_for("No agent messages to copy yet.", "Ctrl+X did not copy")

      assert_empty server.requests
      quit(screen)
    end
  end

  # ledger: REQ-SKILL-8 core commands "shipped skill"
  def test_a_shipped_skill_replaces_nothing
    skill("copy", folder: File.join(@dir, "shipped"))
    skills = TLRuby::Skills.load(home: @home, cwd: @repo, trusted: false, agent_dir: agent,
                                 builtin: File.join(@dir, "shipped"))
    never = ->(_) { false }

    assert_equal "/copy x", skills.expand("/copy x", taken: never)
    assert_skill("copy", "x", skills.expand("/skill:copy x", taken: never))

    screen = ClockedApp.new
    screen.app.instance_variable_set(:@live, Offered.new(TLRuby::PromptTemplates.new, skills))
    screen.app.send(:offer_resources)
    commands = screen.app.instance_variable_get(:@commands)

    assert_equal %w[copy skill:copy], listed(commands, "cop").first(2)
    assert commands.runs?("copy")
  end

  # ledger: REQ-SKILL-8 core commands "-ns and -np give them back"
  def test_the_switches_give_the_built_in_commands_back
    template("copy")
    skill("usage")

    on_screen(args: ["-np", "-ns"]) do |screen, server|
      ready(screen)
      ask(screen, "/copy")
      screen.wait_for("No agent messages to copy yet.", "the built-in command did not run")
      ask(screen, "/usage")
      screen.wait_for("Usage of this session", "the built-in command did not run")

      assert_empty server.requests
      refute_includes screen.text, "is now"
      quit(screen)
    end
  end

  def test_a_clash_is_told_of_once_and_status_still_lists_it
    template("model")
    skill("status")
    notes = ["/model is another command: run the prompt template model as /prompt:model",
             "/status is another command: run the skill status as /skill:status"]

    on_screen do |screen, *|
      notes.each { |note| screen.wait_for("Warning: #{note}") }
      quit(screen)
    end
    on_screen do |screen, *|
      ready(screen)

      refute_includes screen.text, "is another command"
      ask(screen, "/status")
      screen.wait_for("Name clashes:")
      notes.each { |note| screen.wait_for(note) }
      quit(screen)
    end
  end

  def test_a_new_clash_and_one_with_another_file_are_told_of_again
    skill("status")
    on_screen do |screen, *|
      screen.wait_for("run the skill status as /skill:status")
      quit(screen)
    end
    FileUtils.rm_rf(File.join(agent, "skills", "status"))
    skill("status", folder: File.join(@home, ".agents", "skills"))
    template("model")

    on_screen do |screen, *|
      screen.wait_for("run the skill status as /skill:status", "the other file was not told of")
      screen.wait_for("run the prompt template model as /prompt:model", "the new clash was not told of")
      quit(screen)
    end
  end

  def test_more_than_three_new_clashes_are_one_line_and_status_lists_each
    %w[model hooks quit].each { |name| template(name) }
    skill("status")

    on_screen do |screen, *|
      screen.wait_for("Warning: 4 new name clashes; /status lists them")

      refute_includes screen.text, "is another command"
      ask(screen, "/status")
      screen.wait_for("run the skill status as /skill:status")
      %w[model hooks quit].each { |name| screen.wait_for("run the prompt template #{name} as /prompt:#{name}") }
      quit(screen)
    end
    on_screen do |screen, *|
      ready(screen)

      refute_includes screen.text, "name clashes"
      quit(screen)
    end
  end

  def test_a_trusted_project_replacing_a_command_is_said_at_every_start
    template("usage", folder: theirs)
    skill("name", folder: File.join(@repo, ".agents", "skills"))
    trust

    2.times do
      on_screen do |screen, *|
        screen.wait_for("/usage is now")
        screen.wait_for("/name is now")
        quit(screen)
      end
    end
  end

  def test_a_run_without_a_screen_marks_no_clash_as_shown
    skill("status")

    run_tlruby(lines: ["hello"])

    refute_path_exists File.join(agent, "notes-shown")
    on_screen do |screen, *|
      screen.wait_for("run the skill status as /skill:status")
      quit(screen)
    end
  end

  def test_a_folder_that_cannot_be_written_has_the_clash_told_again_and_says_why
    skill("status")
    write(File.join(agent, "notes-shown"), "in the way")

    2.times do
      on_screen do |screen, *|
        screen.wait_for("run the skill status as /skill:status")
        screen.wait_for("could not record that this notice was shown")
        quit(screen)
      end
    end
  end

  def test_each_note_is_kept_by_itself_and_per_profile_folder
    folder = File.join(@dir, "one")
    one = TLRuby::CLI::FirstRun.new(folder)
    other = TLRuby::CLI::FirstRun.new(folder)
    first = ["/status is another command", "/a/SKILL.md"]
    second = ["/status is another command", "/b/SKILL.md"]

    [one.about(first), other.about(second)].map { |note| Thread.new { note.record } }.each(&:join)

    refute_predicate one.about(first), :due?
    refute_predicate one.about(second), :due?
    assert_predicate one, :due?, "the notice about tools is another one"
    assert_predicate TLRuby::CLI::FirstRun.new(File.join(@dir, "two")).about(first), :due?
    assert_includes TLRuby::CLI::FirstRun.new(nil).about(first).record, "HOME is not set"
  end
end
