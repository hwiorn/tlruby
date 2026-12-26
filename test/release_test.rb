# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "support/installed_gem"

# REQ-DOC-1: what an installed gem holds and says. The gem is built and then
# installed into a folder of its own, without its dependencies and without the
# network.
class ReleaseTest < Minitest::Test
  ROOT = File.dirname(__dir__)
  # What a comment says of a file that carries code or data of another project.
  MARK = /[Ss]ee NOTICE|[Aa]dapted from|A port of/
  PROJECTS = ["Pi", "ruby_llm", "acp-sdk", "ansi-regex"].freeze
  # A comment says whose code it is by name, or by the path in Pi's repository.
  SOURCE = %r{\b(?:#{PROJECTS.join("|")})\b|\bpackages/(?:ai|agent|schema|tui|coding-agent)\b}
  # Files that carry ported code, by the project NOTICE names for it.
  PORTED = {
    "Pi" => %w[agent/loop cli/args compaction/run folder_import llm/anthropic llm/limit llm/openai_completions
               llm/openai_responses llm/retry session/migrate session/store skills system_prompt tools/bash
               tools/edit tools/find tools/grep tools/ls tools/pipeline tools/read tools/write tui/editor
               tui/keybindings],
    "ruby_llm" => %w[llm/anthropic],
    "acp-sdk" => %w[acp/connection acp/stdio],
    "ansi-regex" => %w[shell_line]
  }.freeze

  # The folder of the installed gem, in a temporary folder that goes away after
  # the run.
  def self.temporary
    @temporary ||= Dir.mktmpdir("tlruby-release").tap { |folder| Minitest.after_run { FileUtils.rm_rf(folder) } }
  end

  def self.installed = @installed ||= InstalledGem.install(temporary)

  def installed = self.class.installed

  def packaged = InstalledGem.files(installed)

  def packaged_file(name)
    assert(packaged.include?(name), "the gem does not ship #{name}")
    File.read(File.join(installed, name), encoding: Encoding::UTF_8)
  end

  def comments(name) = packaged_file(name).scan(/^\s*#(.*)$/).flatten.map(&:strip).join(" ")

  # The comment a file starts with.
  def top(name)
    packaged_file(name)[/\A(?:#.*\n|\n)*/].scan(/^#(.*)$/).flatten.map(&:strip).join(" ")
  end

  def test_the_marks_stand_at_the_top_in_the_usual_form
    %w[tui/menus usage llm/prefix_guard folder_import].each do |name|
      said = top("lib/tlruby/#{name}.rb")

      assert_match(/\bPi\b|\bpackages\//, said, name)
      assert_match(/\bMIT License\b/, said, name)
      assert_includes said, "Copyright (c) 2026 Earendil Inc.", name
      assert_match(/See NOTICE/, said, name)
    end
  end

  # NOTICE names whom the licence files of the projects name, and no file names
  # anyone else.
  def test_every_copyright_a_file_names_is_one_notice_names
    notice = packaged_file("NOTICE")
    packaged.grep(%r{\Alib/.*\.rb\z}).each do |file|
      comments(file).scan(/Copyright \(c\)(?: [\d-]+)? [A-Z]\w+(?: [A-Z]\w+)*(?: Inc)?/).each do |holder|
        assert_includes notice, holder, "#{file} names a copyright that NOTICE does not"
      end
    end
  end

  def test_ships_the_required_notices
    notice = packaged_file("NOTICE")
    PROJECTS.each { |name| assert_includes notice, name, "NOTICE is missing #{name}" }
    ["Earendil Inc.", "Carmine Paolino", "Jake Bottrall", "Sindre Sorhus"].each do |holder|
      assert_includes notice, holder, "NOTICE is missing the copyright of #{holder}"
    end
    assert_includes notice, "lib/tlruby/models", "NOTICE is missing the model data made from Pi's"
    assert_includes packaged_file("LICENSE"), "MIT License"
  end

  def test_every_ported_file_in_the_gem_says_where_it_comes_from
    marked = packaged.grep(%r{\Alib/.*\.rb\z}).select { comments(it).match?(MARK) }
    PORTED.each do |project, files|
      files.map { "lib/tlruby/#{it}.rb" }.each do |file|
        assert_includes marked, file, "#{file} carries code of #{project} and has no mark"
        assert_includes comments(file), project, "#{file} does not name #{project}"
      end
    end
    marked.each do |file|
      assert_match(SOURCE, comments(file), "#{file} does not say which project")
      assert_match(/\bMIT\b/, comments(file), "#{file} does not say the licence")
    end
  end

  def test_ships_the_documents_and_no_file_of_the_work_on_tlruby
    pages = ["README.md", *Dir["docs/guide/*.md", base: ROOT]]

    assert_operator pages.size, :>, 1, "there is no user guide"
    assert_empty pages - packaged, "these pages are not in the gem"
    assert_empty packaged.grep_v(%r{\A(?:LICENSE|NOTICE|README\.md|docs/guide/[\w-]+\.md|exe/|lib/|sig/)}),
                 "the gem ships files that are not the program or its documents"
    assert_empty packaged.grep(/_test\.rb\z|handoff|requirements|ledger|allium/)
  end

  def test_the_readme_warns_before_the_first_run_that_tools_run_without_asking
    readme = packaged_file("README.md")
    sections = readme.split(/^## /).drop(1).to_h { [it.lines.first.strip, it] }
    warning = sections.keys.find { it.match?(/without asking/i) }

    assert warning, "no section of the README says what runs without asking"
    assert_operator sections.keys.index(warning), :<, sections.keys.index("First run"),
                    "the warning comes after the first run"
    said = sections.fetch(warning).delete_prefix(warning).delete("*")
    assert_match(/runs tools without asking/i, said)
    assert_match(/no sandbox/i, said)
  end

  def test_the_guide_says_what_acp_lacks
    page = packaged_file("docs/guide/editor-integration.md")
    limits = page.split(/^## /).find { it.start_with?("Limits today") }

    assert limits, "the guide page on editors lists no limits"
    ["without asking", "No reopening of sessions", "No MCP servers", "No images", "model"].each do |limit|
      assert_includes limits, limit, "the guide does not say this limit of ACP: #{limit}"
    end
  end

  def test_the_installed_command_answers_from_the_files_of_the_gem_alone
    # No bundle, and the guard against other machines.
    environment = InstalledGem.environment(self.class.temporary, NetworkGuard::OPTION)
    output, status = Open3.capture2e(environment, RbConfig.ruby, File.join(installed, "exe/tlruby"), "--version",
                                     chdir: installed, unsetenv_others: true)

    assert_predicate status, :success?, output
    assert_equal "tlruby 0.1.0\n", output
  end
end
