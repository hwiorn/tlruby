# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"

# Ruby says once in a process that IO::Buffer is experimental, on stderr, the
# first time the reactor reads for itself: in a plain run on macOS.
class IOBufferWarningTest < Minitest::Test
  LIB = File.expand_path("../lib", __dir__)

  # Reads a pipe in the reactor, gives another warning of the same category, and
  # has a command of its own meet IO::Buffer for the first time.
  SCRIPT = <<~'RUBY'
    require "rbconfig"
    require "tlruby"
    require "async"
    $stdout.sync = true
    Sync do
      reader, writer = IO.pipe
      Fiber.blocking { writer.syswrite("x") }
      reader.read_nonblock(1)
    end
    warn("another experimental warning", category: :experimental)
    p Warning[:experimental]
    system(RbConfig.ruby, "-e", "IO::Buffer.new(1)")
  RUBY

  def test_the_reactor_reads_without_the_warning_and_every_other_warning_is_as_before
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", LIB, "-e", SCRIPT)

    assert_predicate status, :success?, err
    assert_equal "true\n", out, "the category was left off"
    ours, theirs = err.lines.partition { |line| !line.start_with?("-e:") }
    assert_equal ["another experimental warning\n"], ours
    if Gem::Version.new(RUBY_VERSION) < Gem::Version.new("4.1")
      assert_equal 1, theirs.grep(/IO::Buffer is experimental/).size, "a command no longer warns"
    else
      assert_empty theirs.grep(/IO::Buffer is experimental/), "IO::Buffer is no longer experimental in Ruby #{RUBY_VERSION}"
    end
  end
end
