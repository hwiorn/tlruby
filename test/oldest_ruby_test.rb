# frozen_string_literal: true

require "test_helper"

# What keeps tlruby working with the oldest Ruby it supports.
class OldestRubyTest < Minitest::Test
  OLDEST = "3.3"
  # Compiles every file of lib/ with all warnings on, then requires each as a
  # run of tlruby would. Before Ruby 3.4 `it` in a block is a method call: it
  # compiles, loads and fails only when run, so what -w says of it counts.
  CHECK = <<~'RUBY'
    files = Dir[File.join(ARGV.fetch(0), "**/*.rb")].sort
    said = []
    warn_as_before = Warning.method(:warn)
    Warning.define_singleton_method(:warn) { |message, **| said << message }
    $VERBOSE = true
    files.each { |file| RubyVM::InstructionSequence.compile_file(file) }
    $VERBOSE = false
    Warning.define_singleton_method(:warn, warn_as_before)
    $stderr.write(said.grep(/`it` calls/).join)
    require "bundler"
    Bundler.ui.silence { Bundler.setup(:default) }
    files.each { |file| require file }
    puts files.size
  RUBY

  # The newest installed release of each supported minor version that mise
  # holds, as { "3.3" => "/…/bin/ruby" }. Previews are not releases.
  def self.installed_rubies
    folders = Dir[File.join(ENV.fetch(CleanEnvironment::PROGRAMS), "ruby", "*")]
    releases = folders.select { |folder| File.basename(folder).match?(/\A\d+\.\d+\.\d+\z/) }
    supported = releases.sort_by { |folder| Gem::Version.new(File.basename(folder)) }
    supported.to_h { |folder| [File.basename(folder)[/\A\d+\.\d+/], File.join(folder, "bin/ruby")] }
             .select { |minor, ruby| Gem::Version.new(minor) >= Gem::Version.new(OLDEST) && File.executable?(ruby) }
  end

  def test_the_gem_asks_for_ruby_3_3_or_newer
    needed = Gem::Specification.load(File.join(ProjectCopy::ROOT, "tlruby.gemspec")).required_ruby_version

    assert needed.satisfied_by?(Gem::Version.new("#{OLDEST}.0")), needed.to_s
    refute needed.satisfied_by?(Gem::Version.new("3.2.99")), needed.to_s
  end

  def test_every_file_of_lib_parses_and_loads_with_each_installed_supported_ruby
    rubies = self.class.installed_rubies
    skip "Ruby #{OLDEST}, the oldest supported, is not installed with mise" unless rubies.key?(OLDEST)

    lib = File.join(ProjectCopy::ROOT, "lib")
    env = ProjectCopy::ENVIRONMENT.merge("BUNDLE_GEMFILE" => File.join(ProjectCopy::ROOT, "Gemfile"))
    rubies.each do |minor, ruby|
      out, err, status = Open3.capture3(env, ruby, "-e", CHECK, lib, unsetenv_others: true)

      assert_equal ["#{Dir[File.join(lib, "**/*.rb")].size}\n", "", true], [out, err, status.success?], minor
    end
  end
end
