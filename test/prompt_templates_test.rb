# frozen_string_literal: true

# The argument, substitution and loading cases are adapted from Pi
# (packages/coding-agent/test/prompt-templates.test.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "test_helper"
require "support/tui_session"
require "tlruby/prompt_templates"
require "tlruby/config"
require "tlruby/cli/args"
require "tlruby/cli/resources"

class PromptTemplatesTest < Minitest::Test
  Templates = TLRuby::PromptTemplates

  def setup
    @dir = File.realpath(Dir.mktmpdir("tlruby-prompts"))
    @home = File.join(@dir, "home")
    @cwd = File.join(@dir, "project")
    FileUtils.mkdir_p([@home, @cwd])
  end

  def teardown
    Dir.glob("**/*.md", File::FNM_DOTMATCH, base: @dir).each do |name|
      path = File.join(@dir, name)
      File.chmod(0o600, path) if File.file?(path) && !File.symlink?(path)
    end
    FileUtils.remove_entry(@dir)
  end

  def user = File.join(@home, ".tlruby/agent/prompts")
  def project = File.join(@cwd, ".tlruby/prompts")

  def write(folder, name, content)
    path = File.join(folder, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def load(trusted: true) = Templates.load(cwd: @cwd, trusted: trusted, agent_dir: File.join(@home, ".tlruby/agent"))

  def names(found = load) = found.templates.map(&:name)

  def assert_substitutions(cases)
    cases.each do |content, args, expected|
      assert_equal expected, Templates.substitute(content, args), "#{content.inspect} with #{args.inspect}"
    end
  end

  def assert_arguments(cases)
    cases.each { |text, expected| assert_equal expected, Templates.parse_args(text), text.inspect }
  end

  # Pi
  def test_all_arguments_and_numbered_places
    assert_substitutions([
      ["Test: $ARGUMENTS", %w[a b c], "Test: a b c"], ["Test: $@", %w[a b c], "Test: a b c"],
      ["$1: $ARGUMENTS", %w[prefix a b], "prefix: prefix a b"], ["$1 $2 $@", %w[a b c], "a b a b c"],
      ["$ARGUMENTS and $ARGUMENTS", %w[a b], "a b and a b"], ["$1 $2: $ARGUMENTS", %w[arg100 @user], "arg100 @user: arg100 @user"],
      ["$1 $2 $3 $4 $5", %w[a b], "a b   "], ["$1$2", %w[a b], "ab"], ["$0", %w[a b], ""], ["$1.5", ["a"], "a.5"],
      ["pre$ARGUMENTS", %w[a b], "prea b"], ["pre$@", %w[a b], "prea b"], ["$ARGUMENTS", ["a", "", "c"], "a  c"],
      ["$ARGUMENTS", ["  leading  ", "trailing  "], "  leading   trailing  "],
      ["$10 $12 $15", (0...20).map { |i| "val#{i}" }, "val9 val11 val14"],
      ["$1 $ARGUMENTS", ["line1\nline2", "tab\ttab"], "line1\nline2 line1\nline2 tab\ttab"],
      ["$@", %w[日本語 🎉 café], "日本語 🎉 café"], ["$99999999999999999999|", ["a"], "|"]
    ])
  end

  # Pi
  def test_text_that_is_no_place_stays
    assert_substitutions([
      ["$A $$ $ $ARGS", ["a"], "$A $$ $ $ARGS"], ["$arguments $Arguments $ARGUMENTS", %w[a b], "$arguments $Arguments a b"],
      ["Price: \\$100", [], "Price: \\"], ["Just plain text", %w[a b], "Just plain text"]
    ])
  end

  def test_no_arguments_leave_the_places_empty
    write(user, "plain.md", "Test: $ARGUMENTS|$@|$1|${@:2}")

    assert_equal "Test: |||", load.expand("/plain")
    assert_equal "Test: |||", load.expand("/plain   ")
    assert_substitutions([["Test: $ARGUMENTS", [], "Test: "]])
  end

  # Pi
  def test_places_with_a_default
    assert_substitutions([
      ["List exactly ${1:-7} next steps", [], "List exactly 7 next steps"],
      ["List exactly ${1:-7} next steps", ["3"], "List exactly 3 next steps"],
      ["Mode: ${1:-brief}", [""], "Mode: brief"], ["${1:-7} ${2:-brief}", [], "7 brief"],
      ["${1:-7} ${2:-brief}", ["3"], "3 brief"], ["${1:-7} ${2:-brief}", %w[3 verbose], "3 verbose"],
      ["${1:-seven steps}", [], "seven steps"], ["${3:-fallback}", %w[a b], "fallback"],
      ["$1 ${2:-x} $ARGUMENTS", ["a"], "a x a"], ["${@:-none} ${ARGUMENTS:-none}", [], "none none"],
      ["${@:-none}", %w[a b], "a b"], ["${0:-zero}", ["a"], "zero"]
    ])
  end

  # Pi
  def test_places_from_the_nth_argument_on
    four = %w[a b c d]
    assert_substitutions([
      ["${@:2}", four, "b c d"], ["${@:1}", four, "a b c d"], ["${@:3}", four, "c d"], ["${@:0}", four, "a b c d"],
      ["${@:2:2}", four, "b c"], ["${@:1:1}", four, "a"], ["${@:3:1}", four, "c"], ["${@:2:3}", %w[a b c d e], "b c d"],
      ["${@:99}", %w[a b], ""], ["${@:5}", %w[a b], ""], ["${@:10:5}", %w[a b], ""], ["${@:2:0}", %w[a b c], ""],
      ["${@:2:99}", %w[a b c], "b c"], ["${@:1:10}", %w[a b], "a b"], ["${@:2} vs $@", %w[a b c], "b c vs a b c"],
      ["First: ${@:1:1}, All: $@", %w[x y z], "First: x, All: x y z"], ["$1: ${@:2}", %w[a b c], "a: b c"],
      ["$1 $2 ${@:3}", %w[a b c d], "a b c d"], ["${@:1}", [], ""], ["${@:2}", ["only"], ""],
      ["Process ${@:2} with $1", %w[tool file1 file2], "Process file1 file2 with tool"],
      ["${@:1:2} vs ${@:3:2}", four, "a b vs c d"], ["prefix${@:2}suffix", %w[a b c], "prefixb csuffix"],
      ["${@:5:100}", (1..10).map { |i| "arg#{i}" }, "arg5 arg6 arg7 arg8 arg9 arg10"],
      ["${@:99999999999999999999}", four, ""], ["${@:2:99999999999999999999}", four, "b c d"]
    ])
  end

  # Pi
  def test_what_an_argument_or_default_holds_is_not_filled_in_again
    assert_substitutions([
      ["$ARGUMENTS", ["$1", "$ARGUMENTS"], "$1 $ARGUMENTS"], ["$@", ["$100", "$1"], "$100 $1"],
      ["$1", ["$1"], "$1"], ["${1:-7}", ["$ARGUMENTS"], "$ARGUMENTS"], ["${1:-7}", ["$1"], "$1"],
      ["${1:-$ARGUMENTS}", %w[a b], "a"], ["${3:-$ARGUMENTS}", %w[a b], "$ARGUMENTS"],
      ["${@:1}", ["${@:2}", "test"], "${@:2} test"], ["${@:2}", ["a", "${@:3}", "c"], "${@:3} c"]
    ])
    write(user, "echo.md", "say $1 and $2")

    assert_equal "say $1 and $@", load.expand("/echo $1 $@")
  end

  # Pi
  def test_quoted_arguments_are_one_argument
    assert_arguments([
      ["a b c", %w[a b c]], ['"first arg" second', ["first arg", "second"]],
      ["'first arg' second", ["first arg", "second"]],
      ["\"double\" 'single' \"double again\"", ["double", "single", "double again"]], ["", []],
      ["a   b", %w[a b]], ["a\tb\tc", %w[a b c]], ['"" " "', ["", " "]], ["a '' c", ["a", "", "c"]],
      ['a ""', ["a", ""]], ["$100 @user #tag", ["$100", "@user", "#tag"]], ["日本語 🎉", %w[日本語 🎉]],
      ["\"line1\nline2\" second", ["line1\nline2", "second"]], ["a b c   ", %w[a b c]], ["   a b c", %w[a b c]],
      ["label-2\n\nHere is #2.", ["label-2", "Here", "is", "#2."]], ["a\n\n\tb  c", %w[a b c]]
    ])
  end

  # Pi
  def test_backslashes_apostrophes_and_unclosed_quotes
    assert_arguments([
      ['"quoted \\"text\\""', ['quoted "text"']], ["'it\\'s here' next", ["it's here", "next"]],
      ["\"C:\\dir\\file\" '\\\\server\\share'", ["C:\\dir\\file", "\\\\server\\share"]],
      ["\"it's\" 'a\\\"b'", ["it's", "a\\\"b"]], ['say \\"hi', ["say", '\\"hi']],
      ["why doesn't the user's cache work", ["why", "doesn't", "the", "user's", "cache", "work"]],
      ["'tis the season", ["'tis", "the", "season"]], ['say "hello world', ["say", '"hello', "world"]],
      ["a '", ["a", "'"]], ['"abc\\"', ['"abc\\"']], ["\"it's\" 'x", ["it's", "'x"]]
    ])
  end

  def test_quoted_arguments_fill_their_places
    write(user, "component.md", "Create a React component named $1 with features: $ARGUMENTS")

    assert_equal "Create a React component named Button with features: Button onClick handler disabled support",
                 load.expand('/component Button "onClick handler" "disabled support"')
  end

  # Pi
  def test_an_empty_quoted_argument_keeps_its_place
    write(user, "review.md", "Review $2. Focus: ${1:-correctness}.")

    ['/review "" src/index.ts', "/review '' src/index.ts"].each do |text|
      assert_equal "Review src/index.ts. Focus: correctness.", load.expand(text)
    end
  end

  # Pi
  def test_newlines_separate_the_command_and_its_arguments
    write(user, "arg-test.md", "- arg1: $1\n- rest: ${@:2}")

    assert_equal "- arg1: label-2\n- rest: Here is some description #2.",
                 load.expand("/arg-test label-2\n\nHere is some description #2.")
    assert_equal "- arg1: label-2\n- rest: ", load.expand("/arg-test\nlabel-2")
  end

  def test_text_that_names_no_template_is_left_alone
    write(user, "known.md", "x")
    found = load

    ["known", "/unknown", "/", " /known", "say /known", "//known", "/known.md"].each do |text|
      assert_equal text, found.expand(text)
    end
  end

  def test_a_file_without_front_matter_is_described_by_its_first_line
    write(user, "short.md", "\n\nReview the staged changes.\nThen report.\n")
    write(user, "long.md", "#{"word " * 20}\n")
    write(user, "empty.md", "")

    by_name = load.templates.to_h { |template| [template.name, template] }

    assert_equal "Review the staged changes.", by_name["short"].description
    assert_equal "#{("word " * 20)[0, 60]}...", by_name["long"].description
    assert_equal "", by_name["empty"].description
    assert_nil by_name["short"].argument_hint
    assert_equal "\n\nReview the staged changes.\nThen report.\n", by_name["short"].content
  end

  # Pi
  def test_front_matter_gives_the_description_and_the_argument_hint
    write(user, "pr.md", "---\ndescription: Review PRs\nargument-hint: \"<PR-URL>\"\n---\nReview: $@")
    write(user, "wr.md", "---\nargument-hint: \"[instructions]\"\n---\n\n  Wrap it. $ARGUMENTS\n")
    write(user, "cl.md", "---\ndescription: Audit entries\nargument-hint: \"\"\n---\nAudit.")

    by_name = load.templates.to_h { |template| [template.name, template] }

    assert_equal ["Review PRs", "<PR-URL>", "Review: $@"],
                 by_name["pr"].then { |one| [one.description, one.argument_hint, one.content] }
    assert_equal ["Wrap it. $ARGUMENTS", "[instructions]", "Wrap it. $ARGUMENTS"],
                 by_name["wr"].then { |one| [one.description, one.argument_hint, one.content] }
    assert_nil by_name["cl"].argument_hint
    assert_equal File.join(user, "pr.md"), by_name["pr"].path
  end

  # Pi
  def test_a_file_with_broken_front_matter_is_reported_and_the_others_load
    broken = write(user, "invalid.md", "---\ndescription: Broken: unquoted colon\n---\nDo something.\n")
    write(user, "valid.md", "Valid prompt content.")

    found = load

    assert_equal ["valid"], names(found)
    assert_equal [broken], found.skipped.map(&:path)
    assert_match(/line 1 column \d+/, found.skipped.first.reason)
  end

  def test_an_unreadable_file_does_not_stop_the_other_templates
    skip "root reads anything" if Process.uid.zero?

    locked = write(user, "locked.md", "x")
    write(user, "open.md", "y")
    File.chmod(0o000, locked)

    found = load

    assert_equal ["open"], names(found)
    assert_equal [locked], found.skipped.map(&:path)
    assert_match "cannot be read", found.skipped.first.reason
  end

  def test_only_markdown_files_directly_in_the_folder_are_templates
    write(user, "kept.md", "x")
    write(user, "nested/inside.md", "x")
    write(user, ".hidden.md", "x")
    write(user, "notes.txt", "x")
    write(user, "ignored.md", "x")
    write(user, ".gitignore", "ignored.md\n")
    FileUtils.mkdir_p(File.join(user, "folder.md"))
    File.symlink(File.join(user, "nowhere"), File.join(user, "broken.md"))
    File.mkfifo(File.join(user, "pipe.md"))
    File.symlink("kept.md", File.join(user, "linked.md"))

    found = load

    assert_equal ["kept"], names(found)
    assert_empty found.skipped
  end

  def test_a_link_is_followed_and_a_link_to_itself_is_reported
    write(@dir, "shared.md", "x")
    FileUtils.mkdir_p(user)
    File.symlink(File.join(@dir, "shared.md"), File.join(user, "linked.md"))
    File.symlink("self.md", File.join(user, "self.md"))

    found = load

    assert_equal ["linked"], names(found)
    assert_equal [File.join(user, "self.md")], found.skipped.map(&:path)
  end

  def test_the_projects_template_wins_a_shared_name_and_the_other_is_reported
    mine = write(user, "deploy.md", "mine")
    theirs = write(project, "deploy.md", "theirs")

    found = load

    assert_equal "theirs", found.expand("/deploy")
    assert_equal [[mine, "name \"/deploy\" collision: #{theirs} is used"]], found.skipped.map { |n| [n.path, n.reason] }
  end

  def test_an_untrusted_projects_templates_are_not_read
    write(user, "mine.md", "mine")
    write(project, "theirs.md", "theirs")
    write(project, "broken.md", "---\n[\n---\n")

    found = load(trusted: false)

    assert_equal ["mine"], names(found)
    assert_empty found.skipped
    assert_equal "/theirs", found.expand("/theirs")
  end

  def test_names_and_front_matter_are_shown_without_control_characters
    write(user, "esc.md", "---\ndescription: \"a\\e[31mred\\nnext\"\nargument-hint: \"<\\ax>\"\n---\nbody")
    write(user, "bad\e[2J.md", "body")

    found = load

    template = found.templates.first
    assert_equal ["esc", "ared next", "<x>"], [template.name, template.description, template.argument_hint]
    assert_equal [File.join(user, "bad.md")], found.skipped.map(&:path)
    assert_match "control characters", found.skipped.first.reason
  end

  def test_korean_names_and_arguments
    write(user, "검토.md", "$1 파일을 검토해 주세요. ${@:2}")

    assert_equal "메인.rb 파일을 검토해 주세요. 꼼꼼히 부탁해요", load.expand("/검토 메인.rb 꼼꼼히 부탁해요")
  end

  def test_missing_folders_give_nothing_and_no_complaint
    found = load

    assert_empty found.templates + found.skipped
    assert_equal "/x", found.expand("/x")
  end

  def test_a_template_changed_on_disk_is_read_as_it_is_now
    path = write(user, "deploy.md", "Old $1.")
    found = load
    File.write(path, "---\ndescription: New words.\n---\nNew $1.")

    assert_equal "New x.", found.expand("/deploy x")
  end

  # What a run holds of the templates, started the way the program starts it.
  def resources(*argv, trusted: nil)
    agent = File.join(@home, ".tlruby/agent")
    TLRuby::ProjectTrust.new(home: @home, agent_dir: agent).save(@cwd, trusted) unless trusted.nil?
    config = TLRuby::Config.load(home: @home, cwd: @cwd, env: {})
    args = TLRuby::CLI::Args.parse(argv)
    made = TLRuby::CLI::Resources.new(args, config: config, home: @home, cwd: @cwd, env: {}, agent_dir: agent)
    made.tap { |one| one.open(screen: false) }
  end

  def taken_up(made) = made.templates.templates.map { |one| [one.name, one.description] }.sort

  def test_templates_added_changed_and_removed_are_taken_up_when_read_again
    write(user, "changed.md", "First words.")
    gone = write(user, "gone.md", "Gone.")
    made = resources
    write(user, "changed.md", "Second words.")
    write(user, "added.md", "Added.")
    File.delete(gone)
    assert_equal [["changed", "First words."], ["gone", "Gone."]], taken_up(made)

    assert_empty made.reread_templates

    assert_equal [["added", "Added."], ["changed", "Second words."]], taken_up(made)
  end

  def test_a_file_broken_since_the_start_is_reported_once_as_at_the_start
    old = write(user, "old.md", "---\n[\n---\n")
    made = resources
    broken = write(user, "new.md", "---\ndescription: Broken: unquoted colon\n---\nDo.\n")

    said = made.reread_templates

    assert_equal 1, said.size, said.inspect
    assert_match(/\AWarning: #{Regexp.escape(broken)}: .*line 1 column \d+/, said.first)
    refute_includes said.first, old
    assert_empty made.reread_templates
    File.write(broken, "Mended.")
    assert_empty made.reread_templates
    File.write(broken, "---\n[\n---\n")
    assert_equal 1, made.reread_templates.size
  end

  def test_a_template_whose_file_is_gone_or_broken_says_so_and_the_line_goes_as_typed
    gone = write(user, "gone.md", "x")
    broken = write(user, "broken.md", "y")
    made = resources
    File.delete(gone)
    File.write(broken, "---\n[\n---\n")

    { gone => "/gone a", broken => "/broken b" }.each do |path, line|
      said = []

      assert_equal(line, made.expand(line) { |message| said << message })
      assert_equal 1, said.size
      assert said.first.start_with?("#{path}: "), said.first
    end
  end

  def test_a_template_that_appears_in_a_project_nobody_was_asked_about_is_not_used
    made = resources
    write(project, "theirs.md", "theirs")

    said = made.reread_templates

    assert_empty taken_up(made)
    assert_equal ["Project skills and prompt templates in #{@cwd} are not used: this folder is not trusted. " \
                  "Start tlruby again to be asked."], said
    assert_empty made.reread_templates
  end

  def test_the_answer_about_the_folder_holds_when_templates_are_read_again
    write(project, "first.md", "first")
    yes = resources(trusted: true)
    write(project, "second.md", "second")
    assert_empty yes.reread_templates
    assert_equal %w[first second], taken_up(yes).map(&:first)

    no = resources(trusted: false)
    write(project, "third.md", "third")
    assert_empty no.reread_templates
    assert_empty taken_up(no)
  end

  def test_a_folder_trusted_before_gives_the_templates_that_appear_later
    made = resources(trusted: true)
    write(project, "later.md", "later")

    assert_empty made.reread_templates

    assert_equal ["later"], taken_up(made).map(&:first)
    assert made.project?(File.join(project, "later.md"))
  end

  def test_no_approve_and_no_prompt_templates_still_hold_when_read_again
    refused = resources("--no-approve", trusted: true)
    off = resources("--no-prompt-templates")
    write(project, "theirs.md", "theirs")
    write(user, "mine.md", "mine")

    assert_empty refused.reread_templates
    assert_empty off.reread_templates

    assert_equal ["mine"], taken_up(refused).map(&:first)
    assert_empty taken_up(off)
  end
end

# What the running program says of a template it left out.
class PromptTemplatesScreenTest < Minitest::Test
  include TUISession

  # ledger: REQ-SKILL-4 "건너뛴 파일과 이유를 화면에 표시"
  def test_a_template_with_broken_front_matter_is_named_on_the_screen_with_the_reason
    Dir.mktmpdir("tlruby-template") do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      prompts = File.join(home, ".tlruby", "agent", "prompts")
      FileUtils.mkdir_p(prompts)
      File.write(File.join(prompts, "invalid.md"), "---\ndescription: Broken: unquoted colon\n---\nDo something.\n")
      with_screen(home: home, project: project, rows: 40, cols: 200) do |screen, _server|
        ready(screen)
        screen.wait_for(%r{Warning: \S*prompts/invalid\.md: .*line 1 column \d+}, "the file and the reason were not said")
        screen.key(:ctrl_d)
        assert_equal 0, left(screen)
      end
    end
  end

  # Waits for the suggestions of +typed+ to hold +wanted+, then takes them away.
  def suggests(screen, typed, wanted)
    screen.type(typed)
    screen.wait_for(wanted, "#{typed} did not suggest #{wanted.inspect}")
    screen.type("\x15")
    screen.wait_until("the list did not close") { screen.text.lines.grep(wanted).empty? }
  end

  def open_and_close_skills(screen)
    ask(screen, "/skills")
    screen.wait_for("Space: on, name-only")
    screen.key(:esc)
    screen.wait_gone("characters in every prompt")
  end

  # A home with its template folder, and a screen over it.
  def with_templates(*replies, args: [])
    Dir.mktmpdir("tlruby-template") do |base|
      home, project = %w[home project].map { |name| File.join(base, name) }
      prompts = File.join(home, ".tlruby", "agent", "prompts")
      FileUtils.mkdir_p(prompts)
      File.write(File.join(prompts, "one.md"), "---\ndescription: First words.\n---\nOld $1.")
      with_screen(*replies, args: args, home: home, project: project, rows: 40, cols: 120) do |screen, server|
        ready(screen)
        yield screen, server, prompts
        screen.key(:ctrl_d)
        assert_equal 0, left(screen)
      end
    end
  end

  def test_opening_skills_takes_up_the_templates_and_their_names
    with_templates(says("done-one")) do |screen, server, prompts|
      suggests(screen, "/on", /First words\./)
      File.write(File.join(prompts, "one.md"), "---\ndescription: Second words.\n---\nNew $1.")
      File.write(File.join(prompts, "copy.md"), "My copy $1.")
      File.write(File.join(prompts, "bad.md"), "---\n[\n---\n")
      open_and_close_skills(screen)

      screen.wait_for(%r{Warning: \S*prompts/bad\.md: }, "the broken file was not said")
      suggests(screen, "/on", /Second words\./)
      ask(screen, "/copy now")
      answered(screen, "done-one")
      assert_includes server.requests.last.body, "My copy now."

      File.delete(File.join(prompts, "copy.md"))
      open_and_close_skills(screen)
      ask(screen, "/copy")
      screen.wait_for(/clipboard/, "the name did not go back")
      assert_equal 1, server.requests.size
    end
  end

  def test_opening_skills_takes_up_templates_also_with_no_skills
    with_templates(says("done"), args: ["--no-skills"]) do |screen, server, prompts|
      File.write(File.join(prompts, "later.md"), "Later $1.")
      ask(screen, "/skills")
      screen.wait_for("Skills are off for this run")
      ask(screen, "/later now")
      answered(screen, "done")

      assert_includes server.requests.last.body, "Later now."
    end
  end
end
