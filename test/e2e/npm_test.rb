# frozen_string_literal: true

require "test_helper"
require "json"
require "support/fake_llm"
require "support/npm_package"
require "support/pty_screen"

# The package as a user gets it: packed by npm, installed by npm into a
# temporary prefix and home, and started by the command npm puts on the path.
class NpmTest < Minitest::Test
  # What npm is not to look up anywhere: the tests run without the network.
  QUIET = { "npm_config_offline" => "true", "npm_config_update_notifier" => "false",
            "npm_config_audit" => "false", "npm_config_fund" => "false" }.freeze
  VERSION = File.read(File.join(ProjectCopy::ROOT, "lib/tlruby.rb"))[/VERSION = "([^"]+)"/, 1]

  def self.installation
    @installation ||= Installation.new(NpmPackage.temporary("e2e"))
  end

  # The packed package, installed once for the tests of this file.
  class Installation
    attr_reader :folder, :tarball, :prefix, :home

    def initialize(folder)
      @folder = folder
      @home = NpmPackage.home(File.join(folder, "home"))
      @prefix = File.join(folder, "prefix")
      packed = npm("pack", "--json", "--pack-destination", folder, NpmPackage.built)
      @tarball = File.join(folder, JSON.parse(packed).fetch(0).fetch("filename"))
      npm("install", "--global", "--prefix", prefix, tarball)
    end

    def environment(own = {}) = NpmPackage.environment(home, QUIET.merge(own))

    def command = File.join(prefix, "bin/tlruby")

    def npm(*argv) = run(program("npm"), *argv)

    def program(name) = File.join(File.dirname(NpmPackage.node), name)

    def run(*command, env: environment)
      out, err, status = Open3.capture3(env, *command, chdir: folder, unsetenv_others: true)
      raise "#{command.join(" ")} failed: #{out}#{err}" unless status.success?

      out
    end
  end

  def setup
    assert_path_exists File.join(ProjectCopy::ROOT, "npm/bin/tlruby.js"), "the npm package is missing"
    skip "node is not installed" unless NpmPackage.node
    skip "npm is not installed beside node" unless File.executable?(File.join(File.dirname(NpmPackage.node), "npm"))
    skip "the bundle keeps no .gem files to install from" unless NpmPackage.cached?

    @installation = self.class.installation
  end

  def terminal(env, *argv, shell: PTYScreen::SHELL, &block)
    PTYScreen.run(argv, env: ENV.keys.to_h { |name| [name, nil] }.merge(env), chdir: @installation.folder,
                        shell: shell, &block)
  end

  def test_the_packed_files_are_the_launcher_the_gem_and_the_notices_alone
    listed = JSON.parse(@installation.npm("pack", "--dry-run", "--json", NpmPackage.built)).fetch(0)

    assert_equal ["LICENSE", "NOTICE", "README.md", "bin/tlruby.js", "gem/tlruby-#{VERSION}.gem", "package.json"],
                 listed.fetch("files").map { |file| file.fetch("path") }.sort
    assert_equal VERSION, listed.fetch("version")
    package = JSON.parse(File.read(File.join(NpmPackage.built, "package.json")))
    assert_equal ["MIT", %w[linux darwin]], package.values_at("license", "os")
    assert_match(/\A>=\d+/, package.dig("engines", "node"))
  end

  def test_the_installed_command_installs_on_its_first_run_and_runs
    version = @installation.run(@installation.command, "--version")

    assert_equal "tlruby #{VERSION}\n", version
    assert_equal 1, Dir.children(NpmPackage.data(@installation.home)).size
  end

  def test_the_installed_command_prints_an_answer
    FakeLLM.run(text: "from npm") do |url, _|
      env = FakeLLM.environment(url, @installation.home, @installation.environment)

      assert_equal "from npm\n", @installation.run(@installation.command, "-p", "hi", env: env)
    end
  end

  def test_the_installed_command_starts_the_screen_stops_with_the_job_and_ends
    FakeLLM.run(text: "hello") do |url, _|
      env = FakeLLM.environment(url, @installation.home, @installation.environment)
      terminal(env, @installation.command, shell: PTYScreen::JOB_SHELL) do |screen|
        screen.wait_for("───", within: 60.0)
        screen.key(:ctrl_z)
        screen.wait_for("STOPPED")
        screen.key(:enter)
        screen.wait_for("───")
        screen.key(:ctrl_c)
        screen.key(:ctrl_d)
        screen.wait_for("DONE")

        assert_equal "0", screen.output[/EXIT (\d+)/, 1]
        assert screen.restored?, screen.output
      end
    end
  end

  def test_npx_runs_the_packed_package
    out = @installation.run(@installation.program("npx"), "--yes", "--package", @installation.tarball,
                            "tlruby", "--version")

    assert_equal "tlruby #{VERSION}\n", out
  end
end
