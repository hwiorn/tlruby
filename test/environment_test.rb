# frozen_string_literal: true

require "test_helper"
require "json"
require "open3"
require "rbconfig"

# No test sees what is of whoever runs it, whatever their environment holds. A
# test process is started with variables that point at a made-up person's home,
# skills, keys and settings; it then says what it holds and what a tlruby it
# starts sends.
class EnvironmentTest < Minitest::Test
  ROOT = File.dirname(__dir__)
  # Every variable that names a file, a key or a server of the user's.
  POINTING = %w[CLAUDE_CONFIG_DIR PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR TLRUBY_CODING_AGENT_DIR
                XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM
                RIPGREP_CONFIG_PATH BASH_ENV SSH_AUTH_SOCK].freeze
  SECRETS = %w[ANTHROPIC_API_KEY OPENAI_API_KEY SOMEONES_API_KEY ANTHROPIC_AUTH_TOKEN GITHUB_TOKEN].freeze
  OTHER = %w[TLRUBY_PROFILE TLRUBY_NO_KEYBOARD_QUERY ANTHROPIC_BASE_URL OPENAI_BASE_URL OPENAI_API WAYLAND_DISPLAY
             DISPLAY VISUAL EDITOR TMUX SSH_CONNECTION NO_COLOR COLORFGBG].freeze

  # What the started process runs: a test process like any other.
  PROBE = <<~'RUBY'
    require "test_helper"
    require "json"
    require "support/fake_llm"

    agent = File.join(Dir.home, ".tlruby/agent")
    FileUtils.mkdir_p(agent)
    File.write(File.join(agent, "settings.json"), JSON.generate(claudeSkills: true)) unless
      File.exist?(File.join(agent, "settings.json"))
    FakeLLM.run(text: "ok") do |url, server|
      _out, err, status = FakeLLM.tlruby(url, "-p", "hi", home: Dir.home, chdir: Dir.home)
      request = server.requests.first
      names = ENV.keys | Bundler.original_env.keys | ProjectCopy::ENVIRONMENT.keys
      puts "PROBE #{JSON.generate(status: status.exitstatus, err: err, body: request&.body, names: names,
                                  key: request&.headers&.fetch("x-api-key", nil),
                                  homes: [Dir.home, Bundler.original_env["HOME"], ProjectCopy::ENVIRONMENT["HOME"]])}"
    end
  RUBY

  def setup
    @theirs = File.realpath(Dir.mktmpdir("tlruby-someone"))
    lay("home/.tlruby/agent/settings.json", JSON.generate(claudeSkills: true, defaultModel: "leaked-model"))
    lay("home/.tlruby/agent/auth.json", JSON.generate(anthropic: { type: "api_key", key: "sk-leaked-auth" }))
    %w[claude/skills home/.agents/skills agent/skills].each_with_index do |folder, at|
      lay("#{folder}/leaked#{at}/SKILL.md", "---\ndescription: Leaked.\n---\nLeaked steps.\n")
    end
    lay("home/AGENTS.md", "Leaked instructions.\n")
  end

  def teardown = FileUtils.remove_entry(@theirs)

  def lay(path, content)
    target = File.join(@theirs, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end

  # The environment of someone who runs the tests with all of it set.
  def someones
    folders = POINTING.to_h { [it, File.join(@theirs, it.start_with?("CLAUDE") ? "claude" : "agent")] }
    ENV.to_h.merge(folders).merge(SECRETS.to_h { [it, "sk-leaked-#{it}"] }).merge(OTHER.to_h { [it, "leaked"] })
       .merge("HOME" => File.join(@theirs, "home"))
  end

  def probe
    command = [RbConfig.ruby, "-I#{File.join(ROOT, "lib")}", "-I#{File.join(ROOT, "test")}", "-e", PROBE]
    output, status = Open3.capture2e(someones, *command, chdir: @theirs, unsetenv_others: true)
    said = output[/^PROBE (.*)$/, 1]
    assert said, "the started test process said nothing (#{status}):\n#{output}"
    JSON.parse(said)
  end

  def test_every_test_file_loads_what_cleans_the_environment
    cleans = %r{^require(?:_relative)? "(?:\.\./)?(?:support/)?(?:test_helper|pi_harness|limit_fixtures)"$}
    left = Dir["test/**/*_test.rb", base: ROOT].reject { File.read(File.join(ROOT, it)).match?(cleans) }

    assert_empty left, "test files that keep the environment of whoever runs them"
  end

  def test_a_test_process_and_the_tlruby_it_starts_get_nothing_of_whoever_runs_the_tests
    said = probe

    assert_equal [0, ""], said.values_at("status", "err")
    assert_equal "test-key", said["key"], "tlruby was not sent the key of the test"
    refute_match(/[Ll]eaked/, said["body"], "a skill, a setting or a file of theirs reached the model")
    assert_empty said["names"] & (POINTING + SECRETS + OTHER - %w[ANTHROPIC_API_KEY ANTHROPIC_BASE_URL]),
                 "variables of theirs are still set"
    said["homes"].each { refute it.start_with?(@theirs), "HOME is still theirs: #{it}" }
  end
end
