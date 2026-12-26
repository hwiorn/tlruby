# frozen_string_literal: true

require "test_helper"
require "rbconfig"

# exe/tlruby reaches its files with require_relative and puts lib on no load
# path, which the tests and `bundle exec` both do.
class LoadTest < Minitest::Test
  LIB = File.join(ProjectCopy::ROOT, "lib")
  # Loads each file in a child of its own, which starts with the gems and
  # without lib on the load path, and prints what a file raised.
  SCRIPT = <<~'RUBY'
    lib = ARGV.fetch(0)
    $LOAD_PATH.reject! { |path| File.expand_path(path) == lib }
    failed = Dir[File.join(lib, "**/*.rb")].sort.reject do |file|
      child = fork do
        require file
      rescue ScriptError, StandardError => error
        puts "#{file.delete_prefix("#{lib}/")}: #{error.message.lines.first}"
        exit 1
      end
      Process.wait2(child).last.success?
    end
    puts "loaded #{Dir[File.join(lib, "**/*.rb")].size - failed.size} of #{Dir[File.join(lib, "**/*.rb")].size}"
  RUBY

  def test_every_file_under_lib_loads_without_lib_on_the_load_path
    env = { "BUNDLE_GEMFILE" => File.join(ProjectCopy::ROOT, "Gemfile") }
    out, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-e", SCRIPT, LIB)
    total = Dir[File.join(LIB, "**/*.rb")].size

    assert_predicate status, :success?, out
    assert_equal "loaded #{total} of #{total}", out.lines.last.to_s.chomp, out
  end

  # Loading is not all: what a file that is required alone names when it is
  # called must be there too.
  def test_the_errors_of_the_command_line_work_when_required_before_the_rest
    script = <<~'RUBY'
      require ARGV.fetch(0) + "/tlruby/cli/errors"
      require "stringio"
      said = StringIO.new
      reporter = TLRuby::CLI.reporter(ENV.to_h, said)
      TLRuby::CLI.place_log(reporter, ENV.to_h, nil)
      puts TLRuby::CLI.ended(reporter, RuntimeError.new("refused here"))
      puts TLRuby::CLI.ended(reporter, ArgumentError.new("a fault here"))
      reporter.tell("said at the start")
      TLRuby::CLI.close(reporter)
      puts said.string
    RUBY
    Dir.mktmpdir("tlruby-load") do |home|
      env = { "BUNDLE_GEMFILE" => File.join(ProjectCopy::ROOT, "Gemfile"), "HOME" => home,
              "TLRUBY_PROFILE" => nil }
      out, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-e", script, LIB)

      assert_predicate status, :success?, out
      assert_includes out, "refused here\n"
      assert_includes out, "a fault here"
      assert_includes out, "said at the start"
    end
  end

  # The screen is up before any request: what only a request needs is loaded
  # with the first one, and is there for it.
  def test_the_screen_loads_without_the_libraries_that_only_a_request_needs
    script = <<~RUBY
      require ARGV.fetch(0) + "/tlruby"
      %w[tui/app cli/live llm/plugin].each { |file| require ARGV.fetch(0) + "/tlruby/" + file }
      puts $LOADED_FEATURES.grep(%r{/(net/http|openssl)\\.rb\\z}).size
      TLRuby::LLM.load_network
      puts Net::HTTP.name, OpenSSL::SSL::SSLError.name, OpenSSL::Digest::SHA256.name
    RUBY
    env = { "BUNDLE_GEMFILE" => File.join(ProjectCopy::ROOT, "Gemfile") }
    out, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-e", script, LIB)

    assert_predicate status, :success?, out
    assert_equal %w[0 Net::HTTP OpenSSL::SSL::SSLError OpenSSL::Digest::SHA256], out.split, out
  end

  # A window and the importer are loaded when first needed: neither a frame nor
  # a key on a screen without a window asks for one.
  def test_a_frame_and_a_key_load_no_window_and_no_importer
    script = <<~'RUBY'
      require ARGV.fetch(0) + "/tlruby"
      %w[tui/app cli/live cli/onboarding].each { |file| require ARGV.fetch(0) + "/tlruby/" + file }
      app = TLRuby::TUI::App.new(cwd: "/tmp", model: "claude-opus-5-5", thinking: "high",
                                 motion: TLRuby::TUI::Motion.new({}))
      terminal = Ratatui::Terminal.test(80, 24)
      app.draw(terminal)
      app.handle({ type: :key, key: "a", modifiers: [], kind: :press })
      app.handle({ type: :key, key: "esc", modifiers: [], kind: :press })
      app.draw(terminal)
      late = %r{/tlruby/(tui/(hooks_window|session_details|skills_window|todo_editor)|folder_import|skill_manager)\.rb\z}
      puts $LOADED_FEATURES.grep(late).size
      puts TLRuby::TUI::HooksWindow.name, TLRuby::TUI::SessionBrowser.name, TLRuby::TUI::SkillsWindow.name,
           TLRuby::TUI::TodoEditor.name
    RUBY
    env = { "BUNDLE_GEMFILE" => File.join(ProjectCopy::ROOT, "Gemfile") }
    out, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-e", script, LIB)

    assert_predicate status, :success?, out
    assert_equal %w[0 TLRuby::TUI::HooksWindow TLRuby::TUI::SessionBrowser TLRuby::TUI::SkillsWindow
                    TLRuby::TUI::TodoEditor], out.split, out
  end

  # Compiled code is most of what tlruby holds: what a start only names, and no
  # run of a usual session calls, is read when it is first used. Each file that
  # names one is read alone too, so that the name is there for it.
  def test_the_start_reads_no_code_of_what_it_only_names
    script = <<~'RUBY'
      require ARGV.fetch(0) + "/tlruby"
      %w[tui/app cli/live cli/live_sessions llm/plugin tools/read].each do |file|
        require ARGV.fetch(0) + "/tlruby/" + file
      end
      late = %r{/tlruby/(llm/openai_\w+|session/(details|list|export|export/page|migrate)|tui/(unwrap|checklist)|
                         settings_edit|image|trash|plain_front_matter)\.rb\z}x
      puts $LOADED_FEATURES.grep(late).size
      puts TLRuby::LLM::OpenAIResponses.name, TLRuby::LLM::OpenAICompletions.name, TLRuby::LLM::OpenAIClient.name,
           TLRuby::LLM::OpenAIModels.name, TLRuby::Session::Details.name, TLRuby::Session::List.name,
           TLRuby::Session::Export.name, TLRuby::Session::Migrate.name, TLRuby::TUI::Unwrap.name,
           TLRuby::TUI::Checklist.name, TLRuby::SettingsEdit.name, TLRuby::Image.name, TLRuby::Trash.name,
           TLRuby::PlainFrontMatter.name
    RUBY
    env = { "BUNDLE_GEMFILE" => File.join(ProjectCopy::ROOT, "Gemfile") }
    out, status = Open3.capture2e(env, RbConfig.ruby, "-rbundler/setup", "-e", script, LIB)

    assert_predicate status, :success?, out
    assert_equal %w[0 TLRuby::LLM::OpenAIResponses TLRuby::LLM::OpenAICompletions TLRuby::LLM::OpenAIClient
                    TLRuby::LLM::OpenAIModels TLRuby::Session::Details TLRuby::Session::List TLRuby::Session::Export
                    TLRuby::Session::Migrate TLRuby::TUI::Unwrap TLRuby::TUI::Checklist TLRuby::SettingsEdit
                    TLRuby::Image TLRuby::Trash TLRuby::PlainFrontMatter], out.split, out
  end

  # A require inside a method runs only when the method does.
  def test_no_file_under_lib_names_another_one_by_the_load_path
    named = Dir[File.join(LIB, "**/*.rb")].flat_map do |file|
      File.foreach(file).with_index(1).filter_map do |line, number|
        "#{file.delete_prefix("#{LIB}/")}:#{number}" if line.match?(/^[^#]*\brequire[ (]+["']tlruby/)
      end
    end

    assert_empty named
  end
end
