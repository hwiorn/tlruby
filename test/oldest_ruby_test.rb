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
    begin
      Bundler.ui.silence { Bundler.setup(:default) }
    rescue Bundler::GemNotFound
      puts "no bundle"
      exit
    end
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

    check_lib(rubies)
  end

  def test_a_ruby_without_its_bundle_is_passed_over_and_named
    Dir.mktmpdir("tlruby-no-bundle") do |folder|
      out, = capture_io { check_lib({ "9.9" => bundleless(folder), "0.0" => RbConfig.ruby }) }

      assert_equal "Ruby 9.9 compiles lib/ but does not load it: its bundle is not installed in this checkout\n", out
    end
  end

  def test_the_check_fails_when_no_ruby_could_load_lib
    Dir.mktmpdir("tlruby-no-bundle") do |folder|
      error = assert_raises(Minitest::Assertion) { capture_io { check_lib({ "9.9" => bundleless(folder) }) } }

      assert_includes error.message, "no Ruby could load lib/"
    end
  end

  private

  # +ruby+ as it is where this checkout has no gems installed for it.
  def bundleless(folder)
    File.join(folder, "ruby").tap do |path|
      File.write(path, "#!/bin/sh\nBUNDLE_APP_CONFIG='#{folder}' BUNDLE_PATH='#{folder}' exec '#{RbConfig.ruby}' \"$@\"\n")
      File.chmod(0o755, path)
    end
  end

  # Compiles lib/ with each of +rubies+, which needs no gem, and loads it with
  # those that have their bundle in this checkout; the others are named. One at
  # least has to load it.
  def check_lib(rubies)
    lib = File.join(ProjectCopy::ROOT, "lib")
    env = ProjectCopy::ENVIRONMENT.merge("BUNDLE_GEMFILE" => File.join(ProjectCopy::ROOT, "Gemfile"))
    loaded = rubies.select do |minor, ruby|
      out, err, status = Open3.capture3(env, ruby, "-e", CHECK, lib, unsetenv_others: true)

      assert_equal ["", true], [err, status.success?], minor
      if out == "no bundle\n"
        puts "Ruby #{minor} compiles lib/ but does not load it: its bundle is not installed in this checkout"
        next false
      end
      assert_equal "#{Dir[File.join(lib, "**/*.rb")].size}\n", out, minor
    end

    refute_empty loaded, "no Ruby could load lib/: none of #{rubies.keys.join(", ")} has its bundle here"
  end
end
