# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/tools/timer"

class TimerToolTest < Minitest::Test
  class Clock
    attr_reader :scheduled

    def initialize = @scheduled = []

    def schedule(seconds, task)
      @scheduled << [seconds, task]
      @scheduled.size
    end
  end

  def setup
    @clock = Clock.new
    @tool = TLRuby::Tools::Timer.new(@clock)
  end

  def test_rejects_invalid_input_before_coercion_and_after_rewrites
    good = { "seconds" => 1, "task" => "go" }
    bad = ["1", 0, true, false, -1, Float::INFINITY, Float::NAN, 1e300].map { |n| good.merge("seconds" => n) }
    bad.concat(["\t", nil, 1, true].map { |text| good.merge("task" => text) })
    bad << good.merge("every" => nil)
    bad.each do |args|
      assert_raises(TLRuby::Tools::Arguments::Invalid) { @tool.prepare_arguments(args) }
      assert_raises(TLRuby::Tools::Arguments::Invalid) { @tool.execute(args, signal: nil) }
    end
    assert_empty @clock.scheduled
    result = @tool.execute(good, signal: nil)
    assert_equal [[1, "go"]], @clock.scheduled
    assert_match(/Task #1/, result.content.first.text)
  end
end
