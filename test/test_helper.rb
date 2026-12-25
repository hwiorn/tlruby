# frozen_string_literal: true

require "minitest/autorun"
require "fileutils"
require "open3"
require "stringio"
require "tmpdir"
# No test, and no program a test starts, reaches another machine.
require_relative "support/network_guard"

# A throwaway copy of the project, so a test can break it and run the real gates.
class ProjectCopy
  ROOT = File.dirname(__dir__)
  ENTRIES = %w[.bundle Gemfile Gemfile.lock Steepfile bin exe lib script sig tlruby.gemspec].freeze
  # The copy must not inherit this process's bundle or runtime-check settings.
  # It keeps the guard of the tests against other machines.
  ENVIRONMENT = Bundler.unbundled_env.reject { |key, _| key.start_with?("RBS_TEST_") }.tap do |env|
    env["RUBYOPT"] = [env["RUBYOPT"], NetworkGuard::OPTION].compact.join(" ")
  end.freeze

  def self.open
    Dir.mktmpdir("tlruby-copy") do |root|
      # The Gemfile looks for ratatui-rb beside the project's folder.
      File.symlink(File.expand_path("../ratatui-rb", ROOT), File.join(root, "ratatui-rb"))
      project = File.join(root, "tlruby")
      Dir.mkdir(project)
      yield new(project)
    end
  end

  def initialize(dir)
    @dir = dir
    ENTRIES.each do |entry|
      source = File.join(ROOT, entry)
      FileUtils.cp_r(source, File.join(dir, entry)) if File.exist?(source)
    end
    File.symlink(File.join(ROOT, "vendor"), File.join(dir, "vendor"))
    FileUtils.mkdir_p(File.join(dir, "test"))
    FileUtils.cp(File.join(ROOT, "test/test_helper.rb"), File.join(dir, "test"))
    %w[test/support test/fixtures].each { |folder| FileUtils.cp_r(File.join(ROOT, folder), File.join(dir, "test")) }
  end

  def write(path, content)
    target = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end

  # Replaces the shared gem directory with a private one that lacks +name+.
  def uninstall(name)
    vendor = File.join(@dir, "vendor")
    File.delete(vendor)
    FileUtils.cp_r(File.join(ROOT, "vendor"), vendor)
    installed = Dir[File.join(vendor, "bundle/ruby/*/{gems/#{name}-[0-9]*,specifications/#{name}-[0-9]*.gemspec}")]
    raise "#{name} is not installed in the project" if installed.empty?

    FileUtils.rm_rf(installed)
  end

  def run(*command)
    Open3.capture2e(ENVIRONMENT, *command, chdir: @dir, unsetenv_others: true)
  end

  def typecheck = run("bin/typecheck")
end
