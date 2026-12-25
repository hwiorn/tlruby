# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "rubygems/installer"
require "rubygems/package"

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

  # The folder of the installed gem. Everything built and installed stays below
  # one temporary folder, which goes away after the run.
  def self.installed
    @installed ||= begin
      temporary = Dir.mktmpdir("tlruby-release")
      Minitest.after_run { FileUtils.rm_rf(temporary) }
      apart(temporary) { install(temporary) }
    end
  end

  # What the environment says of the home folder and of installed gems while the
  # gem is built, installed and run: all of it below +temporary+.
  def self.elsewhere(temporary)
    home = File.join(temporary, "gems")
    { "HOME" => temporary, "GEM_HOME" => home, "GEM_PATH" => home, "GEM_SPEC_CACHE" => File.join(temporary, "specs") }
  end

  # Runs the block with RubyGems and the environment turned to +temporary+.
  def self.apart(temporary)
    environment = ENV.to_h
    paths = [Gem.dir, Gem.path]
    ENV.update(elsewhere(temporary))
    Gem.use_paths(ENV.fetch("GEM_HOME"), [ENV.fetch("GEM_HOME")])
    yield
  ensure
    ENV.replace(environment)
    Gem.use_paths(*paths)
  end

  def self.install(temporary)
    spec = Gem::Specification.load(File.join(ROOT, "tlruby.gemspec"))
    file = File.join(temporary, "#{spec.full_name}.gem")
    Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
      Dir.chdir(ROOT) { Gem::Package.build(spec, false, false, file) }
      Gem::Installer.at(file, install_dir: Gem.dir, ignore_dependencies: true, wrappers: true).install.gem_dir
    end
  end

  def installed = self.class.installed

  def packaged = Dir.glob("**/*", File::FNM_DOTMATCH, base: installed).select { File.file?(File.join(installed, it)) }

  def packaged_file(name)
    assert(packaged.include?(name), "the gem does not ship #{name}")
    File.read(File.join(installed, name), encoding: Encoding::UTF_8)
  end

  def comments(name) = packaged_file(name).scan(/^\s*#(.*)$/).flatten.map(&:strip).join(" ")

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

  def test_the_readme_says_what_runs_without_asking_how_to_link_pi_and_what_acp_lacks
    readme = packaged_file("README.md")
    sections = readme.split(/^## /).drop(1).to_h { [it.lines.first.strip, it] }
    first, warning = sections.first

    assert_match(/without asking/i, first, "the first section does not say what runs without asking")
    said = warning.delete_prefix(first).delete("*")
    assert_match(/runs tools without asking/i, said, "the first section does not say what runs without asking")
    assert_match(/no sandbox/i, said)
    assert_match(%r{ln -s \S+/bin/tlruby \S*/pi$}, readme, "the README does not say how to make a pi link")
    editor = sections.fetch("Use from an editor (ACP)")
    ["cannot reopen a session", "MCP servers", "images", "model", "without asking"].each do |limit|
      assert_includes editor, limit, "the README does not say this limit of ACP: #{limit}"
    end
  end

  def test_the_installed_command_answers_from_the_files_of_the_gem_alone
    # The environment of the tests' copies: no bundle, and the guard against
    # other machines.
    environment = ProjectCopy::ENVIRONMENT.merge(self.class.elsewhere(File.dirname(installed, 3)))
    output, status = Open3.capture2e(environment, RbConfig.ruby, File.join(installed, "exe/tlruby"), "--version",
                                     chdir: installed, unsetenv_others: true)

    assert_predicate status, :success?, output
    assert_equal "tlruby 0.1.0\n", output
  end
end
