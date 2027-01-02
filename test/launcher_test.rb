# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "rbconfig"
require "support/approved_operations"
require "support/fake_llm"
require "support/pty_screen"

# bin/tlruby starts a checkout the way a user does: from any folder, with
# nothing of the environment these tests run in. exe/tlruby is what the gem
# installs.
class LauncherTest < Minitest::Test
  include ApprovedOperations

  LAUNCHER = File.join(ProjectCopy::ROOT, "bin/tlruby")
  EXE = File.join(ProjectCopy::ROOT, "exe/tlruby")
  # A user's shell: no Bundler, no RubyGems setting and no RUBYLIB, and of
  # RUBYOPT the guard of the tests against other machines alone.
  USER = ProjectCopy::ENVIRONMENT.reject { |name, _| name.match?(/\A(BUNDLE|GEM_|RBS_TEST_|RUBYLIB)/) }
                                 .merge("RUBYOPT" => NetworkGuard::OPTION).freeze
  # The variables Bundler and RubyGems add.
  ADDED = /\A(BUNDLE|GEM_|RUBY)/
  WHAT_A_CHECKOUT_NEEDS = %w[Gemfile Gemfile.lock bin exe lib tlruby.gemspec].freeze

  def setup
    @dir = ScreenFolder.make
    @home = File.join(@dir, "home")
    @project = File.join(@dir, "project")
    FileUtils.mkdir_p([@home, @project])
    File.write(File.join(@project, "Gemfile"), "source \"https://rubygems.org\"\ngem \"a-gem-tlruby-has-not\"\n")
    @link = File.join(@dir, "tl")
    File.symlink(LAUNCHER, @link)
  end

  def teardown = FileUtils.remove_entry(@dir)

  def environment(url, own = {}) = USER.merge(FakeLLM.environment(url, @home, { "TERM" => "xterm-256color" }), own)

  def run_as_the_user(env, *argv)
    out, err, status = Open3.capture3(env, *argv, chdir: @project, unsetenv_others: true)
    [out, err, status.exitstatus]
  end

  # A terminal whose program has just +env+: the variables of this process are
  # taken away, as a pseudo terminal adds to them.
  def terminal(env, *argv, &block)
    PTYScreen.run(argv, env: ENV.keys.to_h { [_1, nil] }.merge(env), chdir: @project, &block)
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    screen.wait_for("DONE")
    assert_equal "0", screen.output[/EXIT (\d+)/, 1]
  end

  # The variables of +dump+, what `env` wrote.
  def variables(dump) = dump.scan(/^([A-Za-z_]\w*)=(.*)$/).to_h

  def assert_the_users_own(seen, given)
    assert_equal given.compact.select { |name, _| name.match?(ADDED) }, seen.select { |name, _| name.match?(ADDED) }
    assert_equal given["PATH"], seen["PATH"]
  end

  def test_it_runs_from_a_folder_with_another_gemfile_and_through_a_link
    [LAUNCHER, @link].each do |command|
      FakeLLM.run(text: "from-the-checkout") do |url, server|
        out, err, status = run_as_the_user(environment(url), command, "-p", "two  words")

        assert_equal ["from-the-checkout\n", "", 0], [out, err, status]
        sent = server.requests.fetch(0).json
        assert_includes JSON.generate(sent.fetch("messages")), "two  words"
        assert_includes JSON.generate(sent.fetch("system")), @project, "the working folder is not the user's"
      end
    end
  end

  def test_the_full_screen_starts_on_a_terminal
    FakeLLM.run(text: "answered-on-screen") do |url, _server|
      terminal(environment(url), @link) do |screen|
        screen.wait_for("───")
        screen.type("hello")
        screen.key(:enter)
        screen.wait_for("answered-on-screen")
        quit(screen)
      end
    end
  end

  # Those alone: of a large environment only the start is shown.
  OWN = "env | grep -E '^(PATH|RUBY|GEM|BUNDLE)'".freeze

  def test_a_command_tlruby_runs_has_the_users_environment_only
    call = FakeLLM.reply(FakeLLM.tool_events(["c1", "bash", { command: OWN }]))
    FakeLLM.run(call, FakeLLM.reply(FakeLLM.text_events("seen"))) do |url, server|
      # What the user set of their own stays.
      env = environment(url, "BUNDLE_GEMFILE" => File.join(@project, "Gemfile"), "RUBYLIB" => @home)
      approve_operation(@home, @project, "bash", { command: OWN })
      _, err, status = run_as_the_user(env, LAUNCHER, "-p", "show")

      assert_equal 0, status, err
      result = server.requests.fetch(1).json.fetch("messages").last.fetch("content").fetch(0).fetch("content")
      assert_the_users_own(variables(result.is_a?(String) ? result : result.map { _1["text"] }.join), env)
    end
  end

  # The external editor gets the environment of tlruby itself, as every program
  # does that is started without one of its own.
  def test_tlruby_itself_has_the_users_environment_once_it_has_started
    dump = File.join(@dir, "seen")
    editor = File.join(@dir, "editor")
    File.write(editor, "#!/bin/sh\nenv > '#{dump}.part' && mv '#{dump}.part' '#{dump}'\n")
    File.chmod(0o755, editor)
    FakeLLM.run(text: "ok") do |url, _server|
      env = environment(url, "VISUAL" => editor)
      terminal(env, LAUNCHER) do |screen|
        screen.wait_for("───")
        screen.key(:ctrl_g)
        screen.wait_until("the editor never ran") { File.exist?(dump) }
        quit(screen)
      end
      assert_the_users_own(variables(File.read(dump)), env)
    end
  end

  def test_it_runs_under_the_bundle_of_another_project
    File.write(File.join(@project, "Gemfile"), "source \"https://rubygems.org\"\n")
    FakeLLM.run(text: "from-the-checkout") do |url, _server|
      env = environment(url, "BUNDLE_GEMFILE" => File.join(@project, "Gemfile"))
      out, err, status = run_as_the_user(env, "bundle", "exec", LAUNCHER, "-p", "hi")

      assert_equal ["from-the-checkout\n", "", 0], [out, err, status]
    end
  end

  # An empty folder of gems: nothing the machine has installed is found.
  def without_gems
    empty = File.join(@dir, "no-gems")
    FileUtils.mkdir_p(empty)
    USER.merge("HOME" => @home, "GEM_HOME" => empty, "GEM_PATH" => empty)
  end

  # A copy of what a checkout needs to start, without its installed gems.
  def bare_checkout
    copy = File.join(@dir, "checkout")
    FileUtils.mkdir_p(copy)
    WHAT_A_CHECKOUT_NEEDS.each { |entry| FileUtils.cp_r(File.join(ProjectCopy::ROOT, entry), File.join(copy, entry)) }
    copy
  end

  # What bin/tlruby of +copy+ says where no gem is installed for this Ruby.
  def refusal_of(copy) = run_as_the_user(without_gems, File.join(copy, "bin/tlruby"), "-p", "hi")

  def test_a_checkout_without_its_bundle_says_in_one_line_what_to_run
    copy = bare_checkout

    said = "tlruby: the gems of #{copy} are not installed: run `bundle install` in that folder\n"
    assert_equal ["", said, 1], refusal_of(copy)
  end

  # As when the folder one is in selects another Ruby, through mise or rbenv.
  def test_another_ruby_than_the_one_the_gems_are_installed_for_is_named_with_that_one
    copy = bare_checkout
    FileUtils.mkdir_p([File.join(copy, ".bundle"), File.join(copy, "vendor/bundle/ruby/3.9.0")])
    File.write(File.join(copy, ".bundle/config"), "---\nBUNDLE_PATH: vendor/bundle\n")

    said = "tlruby: Ruby #{RUBY_VERSION} is running (#{RbConfig.ruby}), but the gems of #{copy} are installed " \
           "for Ruby 3.9.0: use that one, or run `bundle install` in that folder with this one\n"
    assert_equal ["", said, 1], refusal_of(copy)
  end

  def test_a_ruby_that_is_too_old_is_named_with_what_is_needed
    copy = bare_checkout
    gemspec = File.join(copy, "tlruby.gemspec")
    File.write(gemspec, File.read(gemspec).sub(">= 3.3", ">= 99.0"))

    said = "tlruby: needs Ruby >= 99.0, but Ruby #{RUBY_VERSION} is running (#{RbConfig.ruby})\n"
    assert_equal ["", said, 1], refusal_of(copy)
  end

  # The gem's program has no gemspec at hand: an installer that does not ask
  # the gemspec, such as a wrapper that runs the file, gets the same words.
  def test_the_gem_entry_refuses_a_ruby_older_than_the_gemspec_asks_for
    needed = Gem::Specification.load(File.join(ProjectCopy::ROOT, "tlruby.gemspec")).required_ruby_version
    assert_equal ">= #{File.read(EXE)[/^oldest = "([^"]+)"$/, 1]}", needed.to_s
    copy = bare_checkout
    exe = File.join(copy, "exe/tlruby")
    File.write(exe, File.read(exe).sub(/^oldest = .*$/, "oldest = \"99.0\""))

    said = "tlruby: needs Ruby >= 99.0, but Ruby #{RUBY_VERSION} is running (#{RbConfig.ruby})\n"
    assert_equal ["", said, 1], run_as_the_user(without_gems, exe, "--version")
  end

  def test_the_gem_entry_names_what_to_run_when_a_gem_is_missing
    env = without_gems.merge(FakeLLM.environment("http://127.0.0.1:9", @home))
    out, err, status = run_as_the_user(env, EXE, "-p", "hi")

    assert_equal ["", 1], [out, status], err
    assert_match(/\Atlruby: .*\basync\b.*bin\/tlruby.*bundle install.*\n\z/, err)
    terminal(env.merge("TERM" => "xterm-256color"), EXE) do |screen|
      screen.wait_for("DONE")
      assert_equal "1", screen.output[/EXIT (\d+)/, 1]
      assert_includes screen.output, "bin/tlruby"
      refute_match(/\.rb:\d+:in /, screen.output)
    end
  end

  def test_help_and_version_of_the_gem_entry_need_no_gem
    assert_equal ["tlruby #{TLRuby::VERSION}\n", "", 0], run_as_the_user(without_gems, EXE, "--version")
    out, err, status = run_as_the_user(without_gems, EXE, "--help")

    assert_equal ["", 0], [err, status]
    assert_includes out, "--print"
  end
end
