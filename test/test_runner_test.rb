# frozen_string_literal: true

require "test_helper"

# bin/test on stand-in files in a copy of the project.
class TestRunnerTest < Minitest::Test
  TWO = <<~RUBY
    require "test_helper"

    class TwoTest < Minitest::Test
      def test_kept = pass
      def test_left_out = flunk("this test was to be left out")
    end
  RUBY

  NOTHING_RAN = 'puts "0 runs, 0 assertions, 0 failures, 0 errors, 0 skips"'

  # Says in test/log when it started and when it ended.
  SLEEPER = <<~RUBY.freeze
    name = File.basename(__FILE__, ".rb")
    File.write("test/log", "start \#{name}\\n", mode: "a")
    sleep 1
    File.write("test/log", "end \#{name}\\n", mode: "a")
    #{NOTHING_RAN}
  RUBY

  # Stays until four files have started, as long as there is room for four.
  MEETER = <<~RUBY.freeze
    File.write("test/log", "start \#{File.basename(__FILE__, ".rb")}\\n", mode: "a")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    sleep 0.05 until File.read("test/log").scan(/^start/).size >= 4 ||
                     Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    File.write("test/log", "end \#{File.basename(__FILE__, ".rb")}\\n", mode: "a")
    #{NOTHING_RAN}
  RUBY

  # Stands in for typecheck_test.rb: waits to be told that the other files are
  # done, and says in test/log whether it was.
  WAITER = <<~RUBY.freeze
    freed = ENV.fetch("TLRUBY_TEST_FREED")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    sleep 0.05 until File.exist?(freed) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    File.write("test/log", "freed \#{File.exist?(freed)}\\n", mode: "a")
    #{NOTHING_RAN}
  RUBY

  # bin/check counts on this, to run each test once under the runtime check.
  def test_a_test_named_to_be_left_out_does_not_run_and_the_others_do
    ProjectCopy.open do |copy|
      copy.write("test/two_test.rb", TWO)
      output, status = copy.run("bin/test", "--exclude=test_left_out", "test/two_test.rb")

      assert_predicate status, :success?, output
      assert_includes output, "TOTAL 1 runs, 1 assertions, 0 failures, 0 errors, 0 skips"
    end
  end

  def test_three_files_run_at_once_while_the_spare_file_is_not_there
    assert_equal 3, most_at_once(SLEEPER) { |copy| File.join(copy, "not-there") }
  end

  def test_more_than_three_files_run_at_once_when_the_spare_file_is_there
    assert_operator most_at_once(MEETER) { |copy| File.join(copy, "test/test_helper.rb") }, :>, 3
  end

  def test_a_failure_in_the_longest_file_or_beside_it_fails_the_run_with_its_message
    ProjectCopy.open do |copy|
      %w[a typecheck].each do |name|
        copy.write("test/#{name}_test.rb", <<~RUBY)
          puts "broken in #{name}", "1 runs, 1 assertions, 1 failures, 0 errors, 0 skips"
          exit 1
        RUBY
      end
      output, status = copy.run("bin/test")

      assert_equal false, status.success?, output
      assert_includes output, "broken in a\n"
      assert_includes output, "broken in typecheck\n"
      assert_includes output, "TOTAL 2 runs, 2 assertions, 2 failures, 0 errors, 0 skips"
    end
  end

  def test_the_longest_file_is_told_when_the_others_are_done
    log = ran(%w[a b typecheck]) { |name| name == "typecheck" ? WAITER : SLEEPER }

    assert_equal ["end a_test", "end b_test"], log.grep(/\Aend/).sort
    assert_equal "freed true", log.last
  end

  def test_a_test_process_runs_at_most_two_typechecks_at_once
    lock = Mutex.new
    running = 0
    most = 0
    Array.new(5) do
      Thread.new do
        ProjectCopy.typecheck_turn do
          lock.synchronize { most = [most, running += 1].max }
          sleep 0.05
          lock.synchronize { running -= 1 }
        end
      end
    end.each(&:join)

    assert_equal 2, most
  end

  private

  # Runs bin/test on a stand-in test file of each name and returns test/log.
  def ran(names, options = ->(_folder) { [] })
    ProjectCopy.open do |copy|
      names.each { |name| copy.write("test/#{name}_test.rb", yield(name)) }
      output, status = copy.run("bin/test", *options.call(copy.dir))

      assert_predicate status, :success?, output
      File.readlines(File.join(copy.dir, "test/log"), chomp: true)
    end
  end

  # The most files that ran at the same time, of five that run +stand_in+, with
  # the spare file the block names for the folder of the copy.
  def most_at_once(stand_in)
    log = ran(%w[a b c d e], ->(folder) { ["--spare=#{yield folder}"] }) { stand_in }
    running = 0
    log.map { |line| running += line.start_with?("start") ? 1 : -1 }.max
  end
end
