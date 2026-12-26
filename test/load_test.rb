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
