# frozen_string_literal: true

# First, so that nothing reads what is of whoever runs the tests.
require_relative "support/clean_environment"
require "minitest/autorun"
require "fileutils"
require "open3"
require "stringio"
require "tmpdir"
# No test, and no program a test starts, reaches another machine.
require_relative "support/network_guard"
require_relative "support/left_out"

# bin/test runs some files in several processes, and names in TLRUBY_TEST_SHARE
# the file that says which tests are this one's: those of its lane (judging no
# time, or any other), dealt to the processes of the lane in turn, in the order
# of their names. What the process was offered and what it took are written
# beside it, for bin/test to check that every test ran once. The programs a test
# starts must not take a share themselves.
if (share_file = ENV.delete("TLRUBY_TEST_SHARE"))
  require "json"

  module TestShare
    OFFERED = {}
    TAKEN = {}

    class << self
      attr_accessor :share

      # Those of +names+ that fall to this process.
      def mine(names)
        untimed = share.fetch("untimed")
        of_the_lane = names.select { |name| (untimed.include?(name) ? "untimed" : "timed") == share.fetch("lane") }
        of_the_lane.sort.each_slice(share.fetch("of")).filter_map { |turn| turn[share.fetch("number")] }
      end
    end

    def runnable_methods
      offered = super
      names = offered.map { |name| "#{self}##{name}" }
      OFFERED[self] = names
      TAKEN[self] = TestShare.mine(names)
      offered.select { |name| TAKEN[self].include?("#{self}##{name}") }
    end
  end

  TestShare.share = JSON.parse(File.read(share_file))
  Minitest::Test.singleton_class.prepend(TestShare)
  Minitest.after_run do
    ran = { offered: TestShare::OFFERED.values.flatten, taken: TestShare::TAKEN.values.flatten }
    File.write("#{share_file}.ran", JSON.generate(ran))
  end
end

# A throwaway copy of the project, so a test can break it and run the real gates.
class ProjectCopy
  ROOT = File.dirname(__dir__)
  ENTRIES = %w[.bundle .github Gemfile Gemfile.lock LICENSE NOTICE README.md Steepfile bench bin docs/demo.gif docs/guide
               exe lib npm script sig tlruby.gemspec].freeze
  # The copy must not inherit this process's bundle or runtime-check settings.
  # It keeps the guard of the tests against other machines.
  ENVIRONMENT = Bundler.unbundled_env.reject { |key, _| key.start_with?("RBS_TEST_") }.tap do |env|
    env["RUBYOPT"] = [env["RUBYOPT"], NetworkGuard::OPTION].compact.join(" ")
  end.freeze
  # How many typechecks a test process runs at the same time.
  TYPECHECK_TURNS = Thread::SizedQueue.new(2)

  # Yields when few enough typechecks run: each keeps several processors busy,
  # and the tests that judge times run beside this one.
  def self.typecheck_turn
    TYPECHECK_TURNS.push(true)
    begin
      yield
    ensure
      TYPECHECK_TURNS.pop
    end
  end

  attr_reader :dir

  def self.open
    Dir.mktmpdir("tlruby-copy") do |root|
      project = File.join(root, "tlruby")
      Dir.mkdir(project)
      yield new(project)
    end
  end

  def initialize(dir)
    @dir = dir
    ENTRIES.each do |entry|
      source = File.join(ROOT, entry)
      next unless File.exist?(source)

      FileUtils.mkdir_p(File.dirname(File.join(dir, entry)))
      FileUtils.cp_r(source, File.join(dir, entry))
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

  def typecheck = self.class.typecheck_turn { run("bin/typecheck") }
end
