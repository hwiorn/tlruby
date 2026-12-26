# frozen_string_literal: true

require "test_helper"
require "tlruby/tools/process_group"

# macOS refuses a signal to a process group of which only zombies are left
# (XNU, killpg1: EPERM), where Linux takes it. A command that was just ended is
# such a group until it is reaped. That answer is played here, as Linux does not
# give it.
class ProcessGroupTest < Minitest::Test
  def with_the_answer_of_macos_for_an_ended_group
    own = Process.singleton_class.instance_method(:kill)
    Process.singleton_class.define_method(:kill) do |signal, *pids|
      raise Errno::EPERM if signal == 0 && pids.all?(&:negative?)

      own.bind_call(self, signal, *pids)
    end
    yield
  ensure
    Process.singleton_class.define_method(:kill, own)
  end

  def test_a_group_that_answers_eperm_is_ended_and_is_not_an_error
    group = TLRuby::Tools::ProcessGroup.new(["sh", "-c", "echo started; exec sleep 30"], cwd: __dir__)
    said = +""
    with_the_answer_of_macos_for_an_ended_group do
      assert_equal :timed_out, group.follow(0.2, -> { false }) { |chunk| said << chunk.to_s }
      group.stop
      group.terminate { |chunk| said << chunk.to_s }
    end

    assert_equal "started\n", said
    refute_predicate group.status, :success?
  ensure
    group&.close
  end
end
