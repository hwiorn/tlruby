# frozen_string_literal: true

require "test_helper"

# bin/test on a stand-in file in a copy of the project.
class TestRunnerTest < Minitest::Test
  TWO = <<~RUBY
    require "test_helper"

    class TwoTest < Minitest::Test
      def test_kept = pass
      def test_left_out = flunk("this test was to be left out")
    end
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
end
