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
    sleep #{Patience.patient(1)}
    File.write("test/log", "end \#{name}\\n", mode: "a")
    #{NOTHING_RAN}
  RUBY

  # Stays until four files have started, as long as there is room for four.
  MEETER = <<~RUBY.freeze
    File.write("test/log", "start \#{File.basename(__FILE__, ".rb")}\\n", mode: "a")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + #{Patience.patient(30)}
    sleep 0.05 until File.read("test/log").scan(/^start/).size >= 4 ||
                     Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    File.write("test/log", "end \#{File.basename(__FILE__, ".rb")}\\n", mode: "a")
    #{NOTHING_RAN}
  RUBY

  # Stands in for typecheck_test.rb: waits to be told that the other files are
  # done, and says in test/log whether it was.
  WAITER = <<~RUBY.freeze
    freed = ENV.fetch("TLRUBY_TEST_FREED")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + #{Patience.patient(30)}
    sleep 0.05 until File.exist?(freed) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    File.write("test/log", "freed \#{File.exist?(freed)}\\n", mode: "a")
    #{NOTHING_RAN}
  RUBY

  # A file bin/test runs in several processes, under the name of one it does. Each
  # test says in test/log in which process it ran.
  SHARED = <<~RUBY
    require "test_helper"

    class SharedTest < Minitest::Test
      def said(kind)
        line = [kind, self.name, Process.pid, ENV.key?("TLRUBY_TEST_SHARE")].join(" ")
        File.write(File.join(__dir__, "../log"), "\#{line}\\n", mode: "a")
      end

      def test_waits_1 = said("waits")
      def test_waits_2 = said("waits")
      def test_waits_3 = said("waits")
      def test_waits_4 = said("waits")
      def test_waits_5 = said("waits")
      def test_waits_6 = said("waits")

      def test_judges_1
        said("judges")
        assert_operator 1, :<, 2
      end

      def test_judges_2
        said("judges")
        assert_operator 1, :<, 2
      end
    end
  RUBY

  BROKEN = <<~RUBY
    require "test_helper"

    class BrokenTest < Minitest::Test
      def test_waits = flunk("broke while waiting")
      def test_judges = assert_operator(2, :<, 1, "broke a limit")
    end
  RUBY

  # Offers another test in each process, so no share can cover them all.
  CHANGING = <<~'RUBY'
    require "test_helper"

    class ChangingTest < Minitest::Test
      define_method("test_of_#{Process.pid}") { pass }
    end
  RUBY

  # For each kind of source, whether a test of it is known to judge no time.
  SOURCE = <<~RUBY
    class LaneTest
      def waited(screen) = screen.wait_for("x", within: 30)
      def measured = Process.clock_gettime(1)
      def test_waits = with_screen { |screen| assert_equal(1, waited(screen)) }

      def test_compares_outside_a_check
        found = [1, 2].count { |one| one > 1 }
        assert_equal(1, found)
      end

      def test_reads_the_clock = assert(measured)
      def test_sets_a_tight_limit = with_screen { |screen| screen.wait_for("x", within: 2) }
      def test_sets_a_limit_it_does_not_spell = with_screen { |screen| screen.wait_for("x", within: LIMIT) }
      def test_compares_sizes_in_a_check = assert([1].size < 2)
      def test_checks_a_limit = assert_operator(1, :<=, 2)
      def test_calls_what_is_not_known = assert(something_new)
      def test_names_the_timing_module = assert(Timing::ROUNDS)
    end
  RUBY

  # A test of a stand-in says its name, and whether the runtime check was on.
  NAMED = <<~RUBY
    require "test_helper"

    class CLASS < Minitest::Test
      def said
        line = [name, ("rbs" if ENV.key?("RBS_TEST_TARGET"))].compact.join(" ")
        File.write(File.join(__dir__, "log"), "\#{line}\\n", mode: "a")
        pass
      end

      TESTS
    end
  RUBY

  UNITS = "test_unit_tests_with_the_check_on_finish_within_five_minutes"
  SCREENS = "test_screen_tests_with_the_check_on_pass"

  def parted_copy
    ProjectCopy.open do |copy|
      { "other" => %w[test_one test_two], "typecheck" => ["test_gate", UNITS, SCREENS] }.each do |file, tests|
        body = tests.map { "def #{_1} = said" }.join("\n  ")
        copy.write("test/#{file}_test.rb", NAMED.sub("CLASS", "#{file.capitalize}Test").sub("TESTS", body))
      end
      copy.write("bin/typecheck", "#!/bin/sh\necho typecheck >> test/log\n")
      yield copy
    end
  end

  # What bin/check ran with +arguments+, a line a test.
  def checked(copy, *arguments)
    log = File.join(copy.dir, "test/log")
    FileUtils.rm_f(log)
    output, status = copy.run("bin/check", *arguments)

    assert_predicate status, :success?, output
    assert_equal "CHECK OK\n", output.lines.last
    File.readlines(log, chomp: true).sort
  end

  def test_the_parts_of_the_check_run_every_test_the_whole_does
    parted_copy do |copy|
      whole = checked(copy)
      plain, units, screens, types = %w[plain nested-units nested-screens types].map { checked(copy, _1) }

      assert_equal %w[test_one test_two], plain
      assert_equal [UNITS], units
      assert_equal [SCREENS], screens
      assert_equal ["test_gate rbs", "typecheck"], types
      names = ->(lines) { lines.map { _1.delete_suffix(" rbs") }.uniq.sort }
      assert_equal names.call(whole), names.call(plain + units + screens + types)
      assert_equal (units + screens).sort, checked(copy, "nested")
    end
  end

  def test_a_part_the_check_does_not_have_is_an_error
    parted_copy do |copy|
      [["fast"], %w[plain types], ["nested-"]].each do |arguments|
        output, status = copy.run("bin/check", *arguments)

        refute_predicate status, :success?, output
        assert_equal "usage: bin/check [plain|nested|nested-units|nested-screens|types]\n", output
        refute_path_exists File.join(copy.dir, "test/log")
      end
    end
  end

  def test_each_test_file_is_in_one_part_of_the_nested_run
    require File.join(ProjectCopy::ROOT, "bin/test_lanes")
    files = Dir["test/**/*_test.rb", base: ProjectCopy::ROOT] - ["test/typecheck_test.rb"]
    units, screens = TestLanes.parts(files).values_at(:units, :screens)

    assert_equal files.sort, (units + screens).sort
    assert_empty units & screens
    assert_empty files.grep(%r{\Atest/e2e/}) - screens
    assert_includes screens, "test/cli/args_test.rb"
    assert_includes units, "test/llm/http_test.rb"
  end

  def test_a_new_test_file_falls_into_a_part_by_what_it_starts
    require File.join(ProjectCopy::ROOT, "bin/test_lanes")
    sources = {
      "test/plain_test.rb" => "TLRuby::Session\n", "test/server_test.rb" => "FakeLLM.run { }\n",
      "test/drawn_test.rb" => "TerminalFilm.new\n", "test/e2e/any_test.rb" => "",
      "test/tui/seen_test.rb" => "include TUISession\n", "test/held_test.rb" => "include HeldScreen\n",
      "test/once_test.rb" => "FakeLLM.tlruby(dir)\n", "test/path_test.rb" => "[FakeLLM::EXE]\n",
      "test/named_test.rb" => "File.join(root, \"exe/tlruby\")\n", "test/pty_test.rb" => "PTY.spawn(\"sh\")\n",
      "test/screen_test.rb" => "PTYScreen.run(command)\n", "test/saved_test.rb" => "include SavedSessions\n",
      "test/writers_test.rb" => "include SessionFiles\n", "test/editor_test.rb" => "ACPApp.new\n",
      "test/npx_test.rb" => "NpmPackage.run(folder)\n"
    }
    Dir.mktmpdir do |root|
      sources.each do |path, source|
        FileUtils.mkdir_p(File.dirname(File.join(root, path)))
        File.write(File.join(root, path), source)
      end
      units, screens = TestLanes.parts(sources.keys, root: root).values_at(:units, :screens)

      assert_equal %w[test/plain_test.rb test/server_test.rb test/drawn_test.rb], units
      assert_equal sources.keys - units, screens
    end
  end

  # bin/check counts on this, to run each test once under the runtime check.
  def test_a_test_named_to_be_left_out_does_not_run_and_the_others_do
    ProjectCopy.open do |copy|
      copy.write("test/two_test.rb", TWO)
      output, status = copy.run("bin/test", "--exclude=test_left_out", "test/two_test.rb")

      assert_predicate status, :success?, output
      assert_includes output, "TOTAL 1 runs, 1 assertions, 0 failures, 0 errors, 0 skips"
    end
  end

  # As a failure that names a file in bytes that are no text, which macOS gives.
  def test_a_file_that_writes_bytes_that_are_no_text_is_shown_and_counted
    ProjectCopy.open do |copy|
      copy.write("test/raw_test.rb", <<~'RUBY')
        $stdout.write("a name: a\xFF.md\n".b, "1 runs, 1 assertions, 0 failures, 1 errors, 0 skips\n")
        exit 1
      RUBY
      output, status = copy.run("bin/test", "test/raw_test.rb")

      assert_equal false, status.success?
      assert_includes output.scrub, "a name: a"
      assert_includes output.scrub, "TOTAL 1 runs, 1 assertions, 0 failures, 1 errors, 0 skips"
    end
  end

  def test_a_machine_with_few_cores_runs_fewer_files_at_once
    require File.join(ProjectCopy::ROOT, "bin/test_lanes")

    assert_equal [3, 8], TestLanes.widths(32)
    assert_equal [3, 8], TestLanes.widths(8)
    assert_equal [2, 4], TestLanes.widths(4)
    assert_equal [2, 3], TestLanes.widths(3)
    assert_equal [2, 2], TestLanes.widths(1)
  end

  def test_three_files_run_at_once_while_the_spare_file_is_not_there
    require File.join(ProjectCopy::ROOT, "bin/test_lanes")

    assert_equal TestLanes.widths.first, most_at_once(SLEEPER) { |copy| File.join(copy, "not-there") }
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

  def test_the_longest_file_has_the_run_to_itself_and_is_told_so
    log = ran(%w[a b typecheck]) { |name| name == "typecheck" ? WAITER : SLEEPER }

    assert_equal "freed true", log.first
    assert_equal ["end a_test", "end b_test"], log.grep(/\Aend/).sort
  end

  # By name it would be the first; seven files at three at a time, so the one
  # that starts by itself is the last of the queue.
  def test_a_file_that_measures_processor_time_starts_after_the_others
    log = ran(%w[instructions j k l m n o]) { SLEEPER }

    assert_equal "start instructions_test", log.grep(/\Astart/).last
  end

  # Six places are open, but a time counted on a busy processor comes out longer.
  def test_no_more_than_four_files_that_measure_processor_time_run_at_once
    names = %w[instructions pi_import skills todo tui/editor tui/mouse]
    log = ran(names, ->(folder) { ["--spare=#{File.join(folder, "test/test_helper.rb")}"] }) { SLEEPER }

    assert_equal 4, peak(log)
  end

  def test_a_long_file_runs_every_test_once_and_those_that_judge_time_after_the_others
    ProjectCopy.open do |copy|
      copy.write("test/e2e/tui_test.rb", SHARED)
      output, status = copy.run("bin/test")
      ran = File.readlines(File.join(copy.dir, "test/log"), chomp: true).map(&:split)

      assert_predicate status, :success?, output
      assert_includes output, "TOTAL 8 runs, 4 assertions, 0 failures, 0 errors, 0 skips"
      assert_equal (1..2).map { |n| "test_judges_#{n}" } + (1..6).map { |n| "test_waits_#{n}" },
                   ran.map { |line| line[1] }.sort
      assert_equal %w[waits] * 6 + %w[judges] * 2, ran.map(&:first)
      waiting, judging = ran.partition { |line| line.first == "waits" }.map { |lines| lines.map { |line| line[2] }.uniq }
      assert_operator waiting.size, :>, 1, "one process ran them all"
      assert_empty waiting & judging
      assert_equal ["false"], ran.map(&:last).uniq, "a program a test starts would take a share too"
    end
  end

  # A heavy test cut into parts must not land with another of them by the chance of
  # its name: a hash of these eight names would give one process three of them.
  def test_the_processes_of_a_long_file_are_dealt_its_tests_in_turn
    ProjectCopy.open do |copy|
      more = "  def test_waits_7 = said(\"waits\")\n  def test_waits_8 = said(\"waits\")\n\n  def test_judges_1\n"
      copy.write("test/e2e/tui_test.rb", SHARED.sub("\n  def test_judges_1\n", more))
      output, status = copy.run("bin/test")
      ran = File.readlines(File.join(copy.dir, "test/log"), chomp: true).map(&:split)
      waiting = ran.select { |line| line.first == "waits" }.group_by { |line| line[2] }

      assert_predicate status, :success?, output
      assert_equal [2, 2, 2, 2], waiting.values.map(&:size)
    end
  end

  def test_a_failure_in_either_lane_fails_the_run_with_its_message
    ProjectCopy.open do |copy|
      copy.write("test/e2e/tui_test.rb", BROKEN)
      output, status = copy.run("bin/test")

      assert_equal false, status.success?, output
      assert_includes output, "broke while waiting"
      assert_includes output, "broke a limit"
      assert_includes output, "TOTAL 2 runs, 3 assertions, 2 failures, 0 errors, 0 skips"
    end
  end

  def test_shares_that_do_not_run_each_test_once_fail_the_run
    ProjectCopy.open do |copy|
      copy.write("test/e2e/tui_test.rb", CHANGING)
      output, status = copy.run("bin/test")

      assert_equal false, status.success?, output
      assert_includes output, "tui_test.rb did not run each of its tests once"
    end
  end

  def test_a_test_counts_as_judging_time_unless_its_source_shows_it_does_not
    require File.join(ProjectCopy::ROOT, "bin/test_lanes")

    Dir.mktmpdir("tlruby-lanes") do |folder|
      path = File.join(folder, "lane_test.rb")
      File.write(path, SOURCE)

      assert_equal %w[LaneTest#test_compares_outside_a_check LaneTest#test_waits], TestLanes.untimed(path).sort
    end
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

  # A `ruby` in a folder of its own beside +copy+: this Ruby, which marks what it
  # starts. `env ruby` takes the first `ruby` of PATH.
  def stand_in_ruby(copy)
    folder = File.join(File.dirname(copy.dir), "chosen")
    Dir.mkdir(folder)
    File.join(folder, "ruby").tap do |path|
      File.write(path, "#!/bin/sh\nTLRUBY_TEST_CHOSEN=yes exec '#{RbConfig.ruby}' \"$@\"\n")
      File.chmod(0o755, path)
    end
  end

  def test_the_ruby_named_with_ruby_runs_the_tests_and_stands_first_in_path
    ProjectCopy.open do |copy|
      stand_in = stand_in_ruby(copy)
      copy.write("test/x_test.rb", <<~RUBY)
        require "minitest/autorun"

        class XTest < Minitest::Test
          def test_the_chosen_ruby
            found = ENV.fetch("PATH").split(File::PATH_SEPARATOR).find { |dir| File.executable?(File.join(dir, "ruby")) }
            assert_equal ["yes", #{File.dirname(stand_in).dump}], [ENV["TLRUBY_TEST_CHOSEN"], found]
          end

          def test_left_out = flunk("--only was not passed on")
        end
      RUBY

      output, status = copy.run("bin/test", "--ruby=#{stand_in}", "--only=test_the_chosen_ruby", "test/x_test.rb")

      assert_predicate status, :success?, output
      assert_includes output, "TOTAL 1 runs, 1 assertions, 0 failures, 0 errors, 0 skips"
    end
  end

  def test_a_part_of_the_check_runs_with_the_ruby_named_with_ruby
    parted_copy do |copy|
      stand_in = stand_in_ruby(copy)
      copy.write("bin/typecheck", "#!/bin/sh\necho \"typecheck $TLRUBY_TEST_CHOSEN\" >> test/log\n")
      copy.write("test/other_test.rb", <<~RUBY)
        require "minitest/autorun"

        class OtherTest < Minitest::Test
          def test_one
            File.write(File.join(__dir__, "log"), "test \#{ENV["TLRUBY_TEST_CHOSEN"]}\\n", mode: "a")
            pass
          end
        end
      RUBY

      assert_equal ["test yes"], checked(copy, "--ruby=#{stand_in}", "plain")
      assert_equal ["test_gate rbs", "typecheck yes"], checked(copy, "types", "--ruby=#{stand_in}")
    end
  end

  def test_a_ruby_that_is_not_there_is_named
    ProjectCopy.open do |copy|
      output, status = copy.run("bin/test", "--ruby=/nowhere/ruby", "test/x_test.rb")

      assert_equal ["bin/test: no such Ruby: /nowhere/ruby\n", 1], [output, status.exitstatus]
    end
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
  def most_at_once(stand_in) = peak(ran(%w[a b c d e], ->(folder) { ["--spare=#{yield folder}"] }) { stand_in })

  # The most files that were between their start and end lines at one time.
  def peak(log)
    running = 0
    log.map { |line| running += line.start_with?("start") ? 1 : -1 }.max
  end
end
