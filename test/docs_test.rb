# frozen_string_literal: true

require "test_helper"
require "support/fake_host"
require "tlruby/cli/args"
require "tlruby/cli/mcp_command"
require "tlruby/config"
require "tlruby/tui/builtin_commands"
require "tlruby/tui/keybindings"
require "tlruby/tui/todo_command"

# The README and the user guide against the code: what tlruby takes is written
# down, and what is written down is there.
class DocsTest < Minitest::Test
  ROOT = File.dirname(__dir__)
  PAGES = ["README.md", *Dir["docs/guide/*.md", base: ROOT].sort].freeze

  # The part of the screen /todo works with.
  class TodoHost
    def todo_board = raise(NotImplementedError)

    def open_todos(_editor) = nil

    def notice(_text, _kind = :note) = nil
  end

  def self.page(name) = (@pages ||= {})[name] ||= File.read(File.join(ROOT, name), encoding: Encoding::UTF_8)

  def self.source(name) = File.read(File.join(ROOT, name), encoding: Encoding::UTF_8)

  def page(name)
    assert_includes PAGES, name, "#{name} is not written"
    self.class.page(name)
  end

  def all = PAGES.map { self.class.page(_1) }.join("\n")

  # The rows of the tables of +name+ whose first cell is one code span.
  def rows(name)
    page(name).scan(/^\| `([^`]+)` \|(.*)\|$/).map { |first, rest| [first, rest.split("|").map(&:strip)] }
  end

  def help_options
    TLRuby::CLI::Args::HELP.scan(/^  (-\S.*?)(?:\s{2,}|$)/).flatten.flat_map { _1.scan(/(?<![\w<])--?[a-z][a-z-]*/) }
  end

  # In some page, and in the table of all options.
  def test_every_option_of_help_is_in_the_documents
    table = page("docs/guide/usage.md").split(/^## All options$/).fetch(1)
    missing = help_options.reject { |option| table.match?(/(?<![\w-])#{Regexp.escape(option)}(?![\w-])/) }

    refute_empty help_options
    assert_empty missing, "options of --help that the table of all options does not name"
  end

  def test_every_option_in_the_documents_is_one_tlruby_knows
    named = all.scan(/(?<![\w-])--[a-z][a-z-]+/).uniq
    # IGNORED are accepted and do nothing, LATER are refused by name.
    args = TLRuby::CLI::Args
    management = TLRuby::CLI::McpCommand::USAGE.scan(/--[a-z][a-z-]+/).uniq
    assert_empty management - named, "missing options of tlruby mcp"
    known = help_options + args::IGNORED + args::LATER + args::LATER_WITH_VALUE + management

    assert_empty named - known, "options the pages name that tlruby does not take"
  end

  # The registered commands, and one for each skill that comes with tlruby.
  def commands
    registry = TLRuby::TUI::Commands.new { nil }
    TLRuby::TUI::BuiltinCommands.register(registry, FakeHost.new)
    TLRuby::TUI::TodoCommand.register(registry, TodoHost.new)
    shipped = Dir["lib/tlruby/skills/*/SKILL.md", base: ROOT].map { |file| File.basename(File.dirname(file)) }
    registry.names + shipped
  end

  def test_every_slash_command_is_in_the_documents_and_every_one_there_exists
    named = all.scan(%r{`/([a-z]+)(?=[` ])}).flatten.uniq

    assert_empty commands - named, "commands no page names"
    assert_empty named - commands, "commands the pages name that there are not"
  end

  # The settings tlruby reads, a nested one with a dot, taken from the code.
  def settings_read
    code = self.class.source("lib/tlruby/config.rb")
    reading = code[/def settings_of.*?(?=def project_settings)/m]
    top = reading[/%w\[([\w ]+)\]\.each do \|key\|\n\s+value = source\.string/, 1].split
    top += reading.scan(/(?:found\["|source\.object\(found, ")(\w+)"/).flatten
    top += TLRuby::Config::SKILL_KEYS
    top.uniq.flat_map { |key| nested(key)&.map { "#{key}.#{_1}" } || [key] }
  end

  def nested(key)
    retried = TLRuby::Config::DEFAULT_RETRY
    case key
    when "terminal" then TLRuby::Config::TERMINAL_SWITCHES
    when "limits" then TLRuby::Config::LIMITS
    when "todo" then TLRuby::Todo::Settings::KEYS
    when "retry"
      ["enabled", *(retried.keys - ["provider"]), *retried.fetch("provider").keys.map { "provider.#{_1}" }]
    when "compaction"
      code = self.class.source("lib/tlruby/compaction.rb")[/def self\.problem\(found\).*?(?=def self\.read)/m]
      code.scan(/found\["(\w+)"\]/).flatten + code[/%w\[([\w ]+)\]/, 1].split
    when "statusArea"
      self.class.source("lib/tlruby/mods/status_area/options.rb").scan(/value(?:\.fetch\(|\[)"(\w+)"/).flatten
    when "contextFiles"
      self.class.source("lib/tlruby/instructions.rb")[/value\.keys - %w\[([\w ]+)\]/, 1].split
    end
  end

  def setting_rows = rows("docs/guide/settings.md").reject { |key, _| key.match?(/\A[A-Z]/) }.to_h

  def test_every_setting_tlruby_reads_is_documented_and_every_documented_one_is_read
    read = settings_read
    written = setting_rows.keys

    assert_operator read.size, :>, 30, "the keys could not be read from the code"
    assert_empty read - written, "settings with no row in docs/guide/settings.md"
    assert_empty written - read, "rows of docs/guide/settings.md that tlruby does not read"
  end

  def test_the_documented_defaults_and_project_limits_are_those_of_the_code
    table = setting_rows
    default = ->(key) { table.fetch(key).fetch(1).delete("`") }
    retried = TLRuby::Config::DEFAULT_RETRY

    %w[maxRetries baseDelayMs maxAgentDelayMs].each do |key|
      assert_equal retried.fetch(key).to_s, default.call("retry.#{key}"), "retry.#{key}"
    end
    retried.fetch("provider").each do |key, value|
      assert_equal value.to_s, default.call("retry.provider.#{key}"), "retry.provider.#{key}"
    end
    assert_equal TLRuby::Config::DEFAULT_MOTION, default.call("motion")
    assert_equal TLRuby::Config::DEFAULT_TOOLS.join(", "), default.call("defaultTools")
    assert_equal TLRuby::Agent::Limits::DEFAULT_REPEATS.to_s, default.call("limits.repeats")
    (TLRuby::Config::NOT_FOR_A_PROJECT & table.keys).each do |key|
      assert_equal "no", table.fetch(key).fetch(2), "a project cannot set #{key}"
    end
  end

  def test_every_key_action_is_documented_with_its_default_keys
    written = rows("docs/guide/keys.md").to_h { |action, cells| [action, cells.fetch(0).scan(/`([^`]+)`/).flatten] }

    assert_equal TLRuby::TUI::Keybindings::DEFAULTS.to_h { |action, keys| [action, keys.to_a] }, written
  end

  def program
    @program ||= (Dir["lib/**/*.rb", base: ROOT] + ["bin/tlruby", "npm/bin/tlruby.js"])
                 .map { |name| self.class.source(name) }.join
  end

  def test_every_environment_variable_in_the_documents_is_read_and_those_of_tlruby_are_documented
    named = all.scan(/(?<![$\w])[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+(?![\w.])/).uniq

    assert_empty(named.reject { program.include?(_1) }, "variables the pages name that nothing reads")
    assert_empty program.scan(/"(TLRUBY_[A-Z_]+)"/).flatten.uniq - named - ["TLRUBY_VERSION"],
                 "variables of tlruby that no page names"
  end

  # The anchor of a heading, as Git hosts make them.
  def anchors(name)
    self.class.page(name).scan(/^#+ (.+)$/).flatten.map { _1.downcase.gsub(/[^\w\- ]/, "").tr(" ", "-") }
  end

  def test_every_link_in_the_documents_leads_to_a_file_and_a_heading
    PAGES.each do |name|
      page(name).scan(/\]\(([^)]+)\)/).flatten.grep_v(%r{\Ahttps?://}).each do |link|
        path, anchor = link.split("#", 2)
        target = path.empty? ? name : File.expand_path(path, "/#{File.dirname(name)}").delete_prefix("/")

        assert File.file?(File.join(ROOT, target)), "#{name}: #{link} leads to no file"
        assert_includes anchors(target), anchor, "#{name}: #{link} leads to no heading" if anchor
      end
    end
  end

  def test_every_file_the_documents_name_is_in_the_project_or_known_to_the_program
    named = all.scan(%r{`([^`\s*]+\.(?:jsonl|json|md|rb)|(?:bin|exe|lib)/[\w./-]+)`}).flatten.uniq
    # A name with a placeholder such as <id> in it is of no one file.
    named.reject! { File.basename(_1).include?("<") }

    refute_empty named
    named.each do |path|
      next if File.exist?(File.join(ROOT, path))

      refute_match(%r{\A(?:bin|exe|lib|docs)/}, path, "#{path} is not in the project")
      assert_includes program, File.basename(path), "no part of tlruby knows a file named #{path}"
    end
  end

  def test_no_page_says_that_tools_run_without_asking_or_without_a_sandbox
    all_of_them = /tools(?: still)? run\s+\**without asking|There is \**no sandbox|only by a\s+plugin/i

    PAGES.each { |name| refute_match all_of_them, page(name).gsub(/\s+/, " "), name }
  end

  def test_the_screen_page_says_how_the_general_approval_window_is_answered
    screen = page("docs/guide/screen.md").gsub(/\s+/, " ")

    ['"Once"', '"This session"', '"Always"', '"No"'].each { assert_includes screen, _1 }
    assert_match(/starts at "?No\b|"No",? which is selected first/, screen)
    assert_match(/only "Once" (?:or|and) "No"/, screen)
  end

  def test_the_readme_and_the_editor_page_say_when_tlruby_asks
    ["README.md", "docs/guide/editor-integration.md"].each do |name|
      text = page(name).gsub(/\s+/, " ")
      ['"Once"', '"This session"', '"Always"', '"No"', "privacy.md"].each { assert_includes text, _1, name }
    end
    assert_includes page("docs/guide/editor-integration.md").gsub(/\s+/, " "), "the model cannot ask you a question"
  end

  def test_the_guide_says_how_a_permission_question_is_answered
    usage = page("docs/guide/usage.md").gsub(/\s+/, " ")

    assert_includes usage, "answers only after half a second without typing"
    assert_includes usage, "Esc answers \"No\""
    assert_includes usage, "`!` commands are yours: tlruby does not ask about them"
    assert_includes page("docs/guide/settings.md"), "| `<profile>/permissions.json` |"
  end

  def test_the_guide_explains_when_project_code_runs_and_how_to_disconnect_it
    guide = page("docs/guide/usage.md").split.join(" ")
    privacy = page("docs/guide/privacy.md").split.join(" ")
    refute_match(/You cannot load hooks|--no-mcp.?.? are accepted and do nothing/, guide)
    refute_match(/Planned and not there yet:.*(?:plugins|MCP)/, page("README.md"))
    %w[add list remove login logout].each { |verb| assert_includes guide, "tlruby mcp #{verb}" }
    %w[mcp.json mcp-auth.json executable-trust.json].each do |file|
      assert_includes page("docs/guide/settings.md"), "<profile>/#{file}"
    end
    assert_includes guide, "/mcp reconnect"
    assert_includes privacy, "project plugins"
    assert_includes privacy, "MCP servers"
  end

  def test_the_privacy_page_says_what_the_sandbox_does_not_prevent
    privacy = page("docs/guide/privacy.md").gsub(/\s+/, " ")

    ["never does that by itself", "hard link", "mode, owner or times", "not a guarantee"].each do |words|
      assert_includes privacy, words
    end
  end

  def test_no_page_marks_something_as_not_there_yet
    assert_operator PAGES.size, :>, 1, "there is no user guide"
    PAGES.each { refute_match(/NOT YET|TODO:|TBD/, self.class.page(_1), _1) }
  end
end
