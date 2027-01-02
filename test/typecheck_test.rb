# frozen_string_literal: true

require "test_helper"
require "tlruby"

module TimedRun
  def seconds
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end
end

# REQ-TYPE-1 and REQ-TYPE-2: the real bin/typecheck on a copy of the project.
class TypecheckTest < Minitest::Test
  include TimedRun
  parallelize_me!

  def assert_accepted(copy)
    output, status = copy.typecheck
    assert_predicate status, :success?, output
  end

  def assert_rejected(copy, message = "bin/typecheck accepted the change")
    output, status = copy.typecheck
    assert_equal false, status.success?, "#{message}\n#{output}"
    output
  end

  def test_a_clean_copy_passes_within_120_seconds
    ProjectCopy.open do |copy|
      output, status, elapsed = ProjectCopy.typecheck_turn do
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        [*copy.run("bin/typecheck"), Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
      end
      assert_predicate status, :success?, output
      assert_time(elapsed, :<=, 120)
    end
  end

  # The tests run many checks at once. With Steep's own count, a worker for each
  # core, they overload the machine and the tests that judge times fail.
  def test_runs_no_more_than_two_steep_workers
    skip "counts the processes in /proc" unless File.exist?("/proc/self/cwd")

    ProjectCopy.open do |copy|
      folder = copy.run("pwd").first.strip
      check = Thread.new { copy.typecheck }
      most = 0
      while check.alive?
        most = [most, steep_processes_in(folder)].max
        sleep 0.05
      end

      assert_predicate check.value.last, :success?, check.value.first
      assert_includes 2..3, most, "the Steep processes of one check: its master and at most two workers"
    end
  end

  def steep_processes_in(folder)
    Dir.glob("/proc/[0-9]*").count do |process|
      File.readlink("#{process}/cwd") == folder && File.read("#{process}/cmdline").include?("steep")
    rescue SystemCallError
      false
    end
  end

  def test_rejects_a_method_without_a_signature
    ProjectCopy.open do |copy|
      copy.write("lib/tlruby/extra.rb", <<~RUBY)
        module TLRuby
          class Extra
            def call = 1
          end
        end
      RUBY
      output = assert_rejected(copy, "bin/typecheck accepted an unsigned method")
      assert_includes output, "lib/tlruby/extra.rb:3: method TLRuby::Extra#call has no RBS signature"
      assert_includes output, "lib/tlruby/extra.rb:2: class TLRuby::Extra has no RBS signature"
    end
  end

  def test_rejects_every_unsigned_definition_beside_a_signed_class
    ProjectCopy.open do |copy|
      copy.write("lib/tlruby/extra.rb", <<~RUBY)
        module TLRuby
          class Extra
            attr_accessor :name
            def self.build = new
            class << self
              def reset = nil
            end
            define_method(:later) { 1 }
            alias_method :other, :later
            Pair = Data.define(:left)
          end
          module Helpers
          end
        end
      RUBY
      copy.write("sig/tlruby/extra.rbs", "module TLRuby\n  class Extra\n  end\nend\n")
      output = assert_rejected(copy)
      [
        [3, "method TLRuby::Extra#name"], [3, "method TLRuby::Extra#name="],
        [4, "method TLRuby::Extra.build"], [6, "method TLRuby::Extra.reset"],
        [8, "method TLRuby::Extra#later"], [9, "method TLRuby::Extra#other"],
        [10, "class TLRuby::Extra::Pair"], [10, "method TLRuby::Extra::Pair#left"],
        [12, "module TLRuby::Helpers"]
      ].each do |line, name|
        assert_includes output, "lib/tlruby/extra.rb:#{line}: #{name} has no RBS signature"
      end
    end
  end

  def test_rejects_untyped_without_a_reason_comment
    ProjectCopy.open do |copy|
      copy.write("lib/tlruby/extra.rb", <<~RUBY)
        module TLRuby
          module Extra
            def self.pass(value) = value
          end
        end
      RUBY
      signature = <<~RBS
        module TLRuby
          module Extra
            def self.pass: (untyped value) -> untyped
          end
        end
      RBS
      copy.write("sig/tlruby/extra.rbs", signature)
      output = assert_rejected(copy, "bin/typecheck accepted untyped without a reason")
      assert_includes output, "sig/tlruby/extra.rbs:3: untyped without a reason comment"

      copy.write("sig/tlruby/extra.rbs", signature.sub("-> untyped", "-> untyped # any value passes through"))
      assert_accepted(copy)

      copy.write("sig/tlruby/extra.rbs", signature.sub("    def", "    # any value passes through\n    def"))
      assert_accepted(copy)
    end
  end

  def test_does_not_ask_vendor_signatures_for_reasons
    ProjectCopy.open do |copy|
      copy.write("sig/vendor/outside.rbs", "module Outside\n  def self.call: () -> untyped\nend\n")
      assert_accepted(copy)
    end
  end

  def test_fails_when_steep_is_not_installed
    ProjectCopy.open do |copy|
      copy.uninstall("steep")
      output = assert_rejected(copy, "bin/typecheck passed without Steep")
      assert_includes output, "typecheck: steep failed"
      assert_match(/steep-\d/, output)
    end
  end

  def test_rejects_a_wrong_return_type_and_accepts_the_fix
    ProjectCopy.open do |copy|
      copy.write("sig/tlruby/extra.rbs", "module TLRuby\n  module Extra\n    def self.label: () -> String\n  end\nend\n")
      copy.write("lib/tlruby/extra.rb", "module TLRuby\n  module Extra\n    def self.label = 42\n  end\nend\n")
      output = assert_rejected(copy)
      assert_match(%r{^lib/tlruby/extra\.rb:3:\d+: \[error\]}, output)
      assert_includes output, "Ruby::MethodBodyTypeMismatch"

      copy.write("lib/tlruby/extra.rb", "module TLRuby\n  module Extra\n    def self.label = \"extra\"\n  end\nend\n")
      assert_accepted(copy)
    end
  end

  def test_rejects_a_possibly_nil_value_used_as_is
    ProjectCopy.open do |copy|
      copy.write("sig/tlruby/extra.rbs", <<~RBS)
        module TLRuby
          module Extra
            def self.shout: (Array[String] words) -> String
          end
        end
      RBS
      copy.write("lib/tlruby/extra.rb", <<~RUBY)
        module TLRuby
          module Extra
            def self.shout(words) = words.first.upcase
          end
        end
      RUBY
      output = assert_rejected(copy)
      assert_match(%r{^lib/tlruby/extra\.rb:3:\d+: \[error\]}, output)
      assert_includes output, "Ruby::NoMethod"
    end
  end

  def test_rejects_a_gem_without_signatures_until_it_is_declared
    ProjectCopy.open do |copy|
      copy.write("sig/tlruby/extra.rbs", "module TLRuby\n  module Extra\n    def self.build: () -> void\n  end\nend\n")
      copy.write("lib/tlruby/extra.rb", <<~RUBY)
        require "concurrent/map"

        module TLRuby
          module Extra
            def self.build
              Concurrent::Map.new
            end
          end
        end
      RUBY
      output = assert_rejected(copy, "bin/typecheck accepted a gem without signatures")
      assert_match(%r{^lib/tlruby/extra\.rb:6:\d+: \[error\]}, output)
      assert_includes output, "Ruby::UnknownConstant"

      copy.write("sig/vendor/concurrent.rbs", "module Concurrent\n  class Map\n    def initialize: () -> void\n  end\nend\n")
      assert_accepted(copy)
    end
  end

  def test_checks_stdlib_calls_against_the_signatures_of_the_one_library_list
    ProjectCopy.open do |copy|
      copy.write("sig/tlruby/extra.rbs", "module TLRuby\n  module Extra\n    def self.host: () -> String\n  end\nend\n")
      host = "URI.parse(\"http://example\").hostname"
      copy.write("lib/tlruby/extra.rb", "require \"uri\"\n\nmodule TLRuby\n  module Extra\n    def self.host = #{host}\n  end\nend\n")
      output = assert_rejected(copy, "bin/typecheck accepted a host that may be nil")
      assert_includes output, "Ruby::MethodBodyTypeMismatch"

      copy.write("lib/tlruby/extra.rb", "require \"uri\"\n\nmodule TLRuby\n  module Extra\n    def self.host = #{host}.to_s\n  end\nend\n")
      assert_accepted(copy)

      copy.write("bin/rbs_libraries.rb", "RBS_LIBRARIES = [].freeze\nRBS_LIBRARY_OPTIONS = [].freeze\n")
      output = assert_rejected(copy, "bin/typecheck kept stdlib signatures that are not listed")
      assert_includes output, "typecheck: rbs validate failed"
      assert_includes output, "typecheck: steep failed"
    end
  end

  def test_rejects_an_invalid_signature
    ProjectCopy.open do |copy|
      copy.write("sig/tlruby/extra.rbs", "module TLRuby\n  class Extra < Missing\n  end\nend\n")
      output = assert_rejected(copy)
      assert_includes output, "typecheck: rbs validate failed"
    end
  end

  def test_rejects_steep_ignore_without_a_reason_comment
    ProjectCopy.open do |copy|
      copy.write("sig/tlruby/extra.rbs", <<~RBS)
        module TLRuby
          module Extra
            def self.line: () -> void
            def self.block: () -> void
          end
        end
      RBS
      source = <<~RUBY
        module TLRuby
          module Extra
            def self.line
              42.upcase # steep:ignore NoMethod
            end

            def self.block
              # steep:ignore:start
              42.upcase
              # steep:ignore:end
            end
          end
        end
      RUBY
      copy.write("lib/tlruby/extra.rb", source)
      output = assert_rejected(copy, "bin/typecheck accepted steep:ignore without a reason")
      assert_includes output, "lib/tlruby/extra.rb:4: steep:ignore without a reason comment"
      assert_includes output, "lib/tlruby/extra.rb:8: steep:ignore without a reason comment"
      refute_includes output, "lib/tlruby/extra.rb:10:"

      explained = source.sub("      42.upcase # steep", "      # upcase is added at run time\n      42.upcase # steep")
                        .sub("      # steep:ignore:start", "      # upcase is added at run time\n      # steep:ignore:start")
      copy.write("lib/tlruby/extra.rb", explained)
      assert_accepted(copy)
    end
  end

  def test_rejects_inline_untyped_without_a_reason_comment
    ProjectCopy.open do |copy|
      copy.write("sig/tlruby/extra.rbs", <<~RBS)
        module TLRuby
          module Extra
            def self.asserted: () -> String
            def self.annotated: () -> String
            def self.applied: () -> Array[String]
          end
        end
      RBS
      source = <<~RUBY
        module TLRuby
          module Extra
            def self.asserted
              42 #: untyped
            end

            def self.annotated
              # @type var first: untyped
              # @type var second: Array[untyped]
              first = 42
              second = [first]
              second.first
            end

            def self.applied
              [1].map { _1 } #$ untyped
            end
          end
        end
      RUBY
      copy.write("lib/tlruby/extra.rb", source)
      output = assert_rejected(copy, "bin/typecheck accepted an inline untyped without a reason")
      [4, 8, 9, 16].each do |line|
        assert_includes output, "lib/tlruby/extra.rb:#{line}: untyped without a reason comment"
      end

      explained = source.sub("#: untyped", "#: untyped # the value is checked by the caller")
                        .sub("      # @type var first", "      # both hold whatever the caller sent\n      # @type var first")
                        .sub("      # @type var second", "      # as above\n      # @type var second")
                        .sub("      [1].map", "      # the element type is chosen by the block\n      [1].map")
      copy.write("lib/tlruby/extra.rb", explained)
      assert_accepted(copy)
    end
  end
end

# The order in which bin/test starts its files, on stand-ins in a copy of the
# project.
class TestOrderTest < Minitest::Test
  # A test file that only says when it started, and then takes a moment.
  STAND_IN = <<~RUBY
    File.write(File.join(__dir__, "started"), "\#{File.basename(__FILE__, "_test.rb")}\\n", mode: "a")
    sleep #{Patience.patient(0.5)}
    puts "0 runs, 0 assertions, 0 failures, 0 errors, 0 skips"
  RUBY

  # The longest runs by itself. Then both runs' places are free, so twice as
  # many files run at once as otherwise, and one more is the last in the queue.
  def test_starts_the_longest_file_first_and_the_rest_in_name_order
    require File.join(ProjectCopy::ROOT, "bin/test_lanes")
    at_once = TestLanes.widths.first * 2
    names = ("a".."z").first(at_once + 1)
    ProjectCopy.open do |copy|
      [*names, "typecheck"].each { |name| copy.write("test/#{name}_test.rb", STAND_IN) }
      output, status = copy.run("bin/test")

      assert_predicate status, :success?, output
      started = copy.run("cat", "test/started").first.split
      assert_equal "typecheck", started.first, started.inspect
      assert_equal names.first(at_once), started[1, at_once].sort, started.inspect
      assert_equal names.last, started.last
    end
  end
end

# REQ-TYPE-3: the real bin/test --rbs on a copy of the project.
class RuntimeTypeCheckTest < Minitest::Test
  include TimedRun
  parallelize_me!

  def write_sample(copy, signature:, body:, call:, requires: [])
    copy.write("sig/tlruby/sample.rbs", "module TLRuby\n  module Sample\n    #{signature}\n  end\nend\n")
    copy.write("lib/tlruby/sample.rb", "module TLRuby\n  module Sample\n    #{body}\n  end\nend\n")
    copy.write("test/sample_test.rb", <<~RUBY)
      require "test_helper"
      #{[*requires, "tlruby/sample"].map { |name| "require #{name.dump}" }.join("\n")}

      class SampleTest < Minitest::Test
        def test_call
          #{call}
        end
      end
    RUBY
  end

  # The unit test passes without the check, so only the check can fail it.
  def assert_only_the_runtime_check_fails(copy)
    output, status = copy.run("bin/test", "test/sample_test.rb")
    assert_predicate status, :success?, output

    output, status = copy.run("bin/test", "--rbs", "test/sample_test.rb")
    assert_equal false, status.success?, "the runtime check accepted a wrong value\n#{output}"
    assert_match(/0 failures, 1 errors/, output)
    output
  end

  def test_fails_on_a_return_value_that_does_not_match
    ProjectCopy.open do |copy|
      write_sample(copy, signature: "def self.label: () -> String", body: "def self.label = 42",
                         call: "assert TLRuby::Sample.label")
      output = assert_only_the_runtime_check_fails(copy)
      assert_includes output, "TLRuby::Sample.label"
      assert_includes output, "expected `::String`"
    end
  end

  def test_fails_on_an_argument_that_does_not_match
    ProjectCopy.open do |copy|
      write_sample(copy, signature: "def self.echo: (String value) -> void", body: "def self.echo(value) = value",
                         call: "assert TLRuby::Sample.echo(42)")
      output = assert_only_the_runtime_check_fails(copy)
      assert_includes output, "TLRuby::Sample.echo"
      assert_includes output, "expected `::String`"
    end
  end

  def test_fails_on_an_argument_that_is_not_the_stdlib_type_in_the_signature
    ProjectCopy.open do |copy|
      write_sample(copy, signature: "def self.scan: (StringScanner scanner) -> void",
                         body: "def self.scan(scanner) = scanner", requires: %w[strscan],
                         call: "assert TLRuby::Sample.scan(42)")
      output = assert_only_the_runtime_check_fails(copy)
      assert_includes output, "TLRuby::Sample.scan"
      assert_includes output, "expected `::StringScanner`"
    end
  end

  def test_fails_on_a_wrong_type_sent_by_an_external_server
    ProjectCopy.open do |copy|
      write_sample(copy, signature: "def self.label: (String body) -> String",
                         body: "def self.label(body) = JSON.parse(body).fetch(\"name\")",
                         requires: %w[json socket], call: <<~RUBY)
                           server = TCPServer.new("127.0.0.1", 0)
                           sender = Thread.new do
                             client = server.accept
                             client.write('{"name": 42}')
                             client.close
                           end
                           body = TCPSocket.open("127.0.0.1", server.addr[1], &:read)
                           sender.join
                           server.close
                           assert TLRuby::Sample.label(body)
                         RUBY
      output = assert_only_the_runtime_check_fails(copy)
      assert_includes output, "TLRuby::Sample.label"
      assert_includes output, "expected `::String`"
    end
  end

  # The tests of this class run in parallel, and each of the two runs of all
  # tests judges times that it misses with the other beside it.
  def test_only_one_run_of_all_tests_goes_at_a_time
    running = 0
    most = 0
    Array.new(3) do
      Thread.new do
        in_turn do
          running += 1
          most = [most, running].max
          sleep 0.05
          running -= 1
        end
      end
    end.each(&:join)

    assert_equal 1, most
  end

  # bin/check runs those tests by their names, as parts of their own.
  def test_the_check_names_the_run_of_all_tests_that_it_runs_apart
    named = File.read(File.join(ProjectCopy::ROOT, "bin/check")).scan(/^(?:UNITS|SCREENS) = "(\w+)"$/).flatten

    assert_equal 2, named.size, "bin/check names #{named.inspect}"
    named.each { |name| assert self.class.method_defined?(name), "bin/check names #{name}, which is no test here" }
  end

  ONE_RUN_OF_ALL = Mutex.new

  def in_turn(&block) = ONE_RUN_OF_ALL.synchronize(&block)

  # Runs under the check the +part+ of all tests (bin/test_lanes.rb says which
  # files that is), plus a sample, on a copy of the project that has every test
  # file. This file is left out: it would run itself. Returns the seconds taken.
  def checked_run_of(part)
    require File.join(ProjectCopy::ROOT, "bin/test_lanes")
    ProjectCopy.open do |copy|
      write_sample(copy, signature: "def self.label: () -> String", body: "def self.label = \"sample\"",
                         call: "assert_equal \"sample\", TLRuby::Sample.label")
      others = Dir["test/**/*_test.rb", base: ProjectCopy::ROOT] - ["test/typecheck_test.rb"]
      others.each { |path| copy.write(path, File.read(File.join(ProjectCopy::ROOT, path))) }
      files = TestLanes.parts(others).fetch(part)
      # The run around this one says when its other files are done, and this one may then take their places.
      # Screen tests each spawn the real program on a pseudo terminal; capping them under the runtime check
      # keeps shared CI runners from starving them into timeouts.
      freed = ENV["TLRUBY_TEST_FREED"]
      limits = part == :screens ? ["--jobs=2"] : [("--spare=#{freed}" if freed)].compact
      elapsed = seconds do
        output, status = copy.run("bin/test", "--rbs", *limits, "test/sample_test.rb", *files)
        assert_predicate status, :success?, output
        # The run inside shows its output only when it fails, and what it left out has to be in the log.
        puts output.lines.grep(/left out \(/)
      end
      puts "the run inside, of the #{part}, took #{elapsed.round} s"
      elapsed
    end
  end

  def test_unit_tests_with_the_check_on_finish_within_five_minutes
    in_turn { assert_time(checked_run_of(:units), :<=, 300) }
  end

  def test_screen_tests_with_the_check_on_pass
    in_turn { checked_run_of(:screens) }
  end
end

# The skeleton command, so the runtime check has real TLRuby code to watch.
class CLITest < Minitest::Test
  def run_cli(*argv)
    require "tlruby"
    out = StringIO.new
    err = StringIO.new
    [TLRuby::CLI.run(argv, out: out, err: err), out.string, err.string]
  end

  def test_version_prints_the_name_and_version
    result = run_cli("--version")
    assert_equal [0, "tlruby #{TLRuby::VERSION}\n", ""], result
  end

  def test_an_argument_error_is_named_and_fails
    assert_equal [1, "", "Error: Unknown option: --nope\n"], run_cli("--nope")
    assert_equal [1, "", "Error: --model requires a value\n"], run_cli("--model")
  end

  def test_the_executable_answers_version
    output, status = Open3.capture2e(File.join(ProjectCopy::ROOT, "exe/tlruby"), "--version")
    assert_predicate status, :success?, output
    assert_equal "tlruby #{TLRuby::VERSION}\n", output
  end
end

class ProofScriptTest < Minitest::Test
  def test_an_unknown_scene_fails
    output, status = Open3.capture2e(File.join(ProjectCopy::ROOT, "script/proof"), "99")
    assert_equal false, status.success?, output
    assert_includes output, "unknown scene 99"
    refute_includes output, "PROOF OK"
  end
end

class GemPackageTest < Minitest::Test
  def specification = Gem::Specification.load(File.join(ProjectCopy::ROOT, "tlruby.gemspec"))

  def test_ships_the_mit_license_of_the_owner
    assert_equal "MIT", specification.license
    assert_includes specification.files, "LICENSE"
    license = File.read(File.join(ProjectCopy::ROOT, "LICENSE"))
    assert_includes license, "MIT License"
    assert_includes license, "Copyright (c) 2026 Tim Lee\n"
  end

  def test_names_the_author_without_an_email_and_the_repository_as_homepage
    assert_equal ["Tim Lee"], specification.authors
    assert_nil specification.email
    assert_equal "https://github.com/hwiorn/tlruby", specification.homepage
  end
end
