# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "tlruby/tools/pipeline"

# Hooks that wrap: a plugin's hook gets a frozen value and what comes after it,
# and today's hooks behave as they did.
class HooksTest < Minitest::Test
  def setup
    @reports = []
    @time = 0.0
    @watch = TLRuby::Watch.new(->(owner, text, _error, _data) { @reports << "Plugin #{owner}: #{text}" },
                               clock: -> { @time })
    @hooks = TLRuby::Hooks.new(@watch)
  end

  def wrap(point, plugin, **given, &handler) = @hooks.around(point, plugin: plugin, **given, &handler)

  def run_point(value, **given) = @hooks.call("p", value, **given) { |received| "core got #{received}" }

  def test_a_hook_passes_on_passes_on_a_changed_value_or_answers_itself
    wrap("p", "same") { |value, following| following.call(value) }
    assert_equal "core got x", run_point("x")

    wrap("p", "change") { |value, following| following.call("#{value}!") }
    assert_equal "core got x!", run_point("x")

    wrap("p", "answer") { |value, _following| "answered #{value}" }
    assert_equal "answered x!", run_point("x")
  end

  def test_the_value_is_frozen_all_the_way_down
    seen = nil
    wrap("p", "look") { |value, following| seen = value and following.call(value) }
    given = { "args" => [+"a"] }
    run_point(given)

    assert_predicate seen, :frozen?
    assert_predicate seen.fetch("args").first, :frozen?
    refute_predicate given, :frozen?, "the caller's value was frozen"
  end

  def test_a_data_value_is_frozen_member_by_member_and_a_mutable_object_is_refused
    seen = nil
    wrap("p", "look") { |value, following| seen = value and following.call(value) }
    request = TLRuby::Hooks::ToolRequest.new(id: "c1", name: "bash", arguments: { "command" => +"ls" })
    run_point(request)

    assert_predicate seen.arguments.fetch("command"), :frozen?
    refute_predicate request.arguments, :frozen?
    error = assert_raises(ArgumentError) { run_point(Struct.new(:held).new(+"x")) }
    assert_includes error.message, "plain data"
  end

  def test_hooks_stack_by_their_order_and_then_as_registered_and_can_be_listed
    order = []
    [["late", 5], ["first", -1], ["second", 0], ["third", 0]].each do |name, place|
      wrap("p", name, order: place) do |value, following|
        order << name
        following.call(value)
      end
    end
    run_point("x")

    assert_equal %w[first second third late], order
    assert_equal order, @hooks.list.map { |_point, plugin, *| plugin }
  end

  def test_a_hook_is_asked_only_for_the_names_it_chose
    wrap("p", "only bash", only: "bash") { |value, following| following.call("#{value} seen") }

    assert_equal "core got x seen", run_point("x", subject: "bash")
    assert_equal "core got x", run_point("x", subject: "read")
  end

  def test_an_error_goes_on_with_the_value_as_it_was_before_and_names_the_plugin
    wrap("p", "outer") { |value, following| following.call("#{value}1") }
    wrap("p", "broken") { |_value, _following| raise "boom" }
    wrap("p", "inner") { |value, following| following.call("#{value}2") }

    assert_equal "core got x12", run_point("x")
    assert_equal "core got x12", run_point("x")
    assert_equal ["Plugin broken: p: boom (RuntimeError)"], @reports
  end

  def test_an_error_after_passing_on_keeps_what_came_back_and_runs_the_rest_once
    ran = 0
    wrap("p", "broken late") do |value, following|
      following.call(value)
      raise "after"
    end

    assert_equal "done", @hooks.call("p", "x") { ran += 1 and "done" }
    assert_equal 1, ran
  end

  def test_a_failure_of_the_core_is_not_taken_for_the_hooks
    wrap("p", "fine") { |value, following| following.call(value) }

    error = assert_raises(IOError) { @hooks.call("p", "x") { raise IOError, "disk" } }
    assert_equal "disk", error.message
    assert_empty @reports
  end

  def test_an_answer_of_the_wrong_kind_is_reported_and_passed_over
    wrap("p", "odd") { |_value, _following| 42 }

    assert_equal "core got x", run_point("x", accept: ->(answer) { answer.is_a?(String) })
    assert_equal ["Plugin odd: p: answered Integer, which is not expected"], @reports
  end

  def test_the_time_of_what_comes_after_is_not_counted_against_a_hook
    wrap("p", "quick", limit: 0.01) { |value, following| following.call(value) }
    5.times { @hooks.call("p", "x") { @time += 1.0 } }

    assert_empty @reports
  end

  def test_a_slow_hook_is_reported_once_and_skipped_after_three_overruns
    calls = 0
    wrap("p", "slow", limit: 0.01) do |value, following|
      calls += 1
      @time += 0.05
      following.call(value)
    end
    5.times { run_point("x") }

    assert_equal 3, calls
    assert_equal ["Plugin slow: p took 50 ms, over 10 ms", "Plugin slow: p was slow 3 times in a row and is skipped"], @reports
  end

  def refused(**given, &core) = assert_raises(TLRuby::Hooks::Refused) { @hooks.call("p", "x", **given, &core) }

  def test_a_guard_that_raises_refuses_the_action_and_says_who_and_why
    ran = false
    wrap("p", "wall", guard: true) { raise "broken rule" }
    error = refused { ran = true }

    assert_equal "Refused by plugin wall: p: broken rule (RuntimeError)", error.message
    refute ran
    assert_equal 1, @reports.size
  end

  def test_a_guard_that_answers_something_unusable_refuses_the_action
    wrap("p", "wall", guard: true) { 42 }
    error = refused(accept: ->(answer) { answer.is_a?(String) }) { "core" }

    assert_includes error.message, "answered Integer"
  end

  def test_a_slow_guard_stops_the_action_before_it_runs_and_is_never_skipped
    ran = 0
    wrap("p", "wall", guard: true, limit: 0.01) do |value, following|
      @time += 0.02
      following.call(value)
    end
    5.times { assert_equal "Refused by plugin wall: p took 20 ms, over 10 ms", refused { ran += 1 }.message }

    assert_equal 0, ran
    assert_equal ["Plugin wall: p took 20 ms, over 10 ms"], @reports
  end

  def test_a_guard_that_is_slow_after_the_action_withholds_the_result
    ran = 0
    wrap("p", "wall", guard: true, limit: 0.01) do |value, following|
      answer = following.call(value)
      @time += 0.02
      answer
    end
    error = refused { ran += 1 }

    assert_equal 1, ran
    assert_includes error.message, "after the action ran"
  end

  def test_a_guard_that_fails_after_the_action_withholds_the_result
    wrap("p", "redact", guard: true) do |value, following|
      following.call(value)
      raise "cannot read it"
    end

    assert_includes refused { "secret" }.message, "after the action ran"
  end

  def test_no_other_hook_can_let_through_what_a_guard_refused
    ran = false
    wrap("p", "soft", order: -1) do |value, following|
      following.call(value)
    rescue StandardError
      "done anyway"
    end
    wrap("p", "wall", guard: true) { raise "no" }

    refused { ran = true }
    refute ran
  end

  def test_a_guard_is_asked_even_when_the_same_plugin_was_skipped_for_being_slow
    wrap("p", "wall", limit: 0.01) do |value, following|
      @time += 0.02
      following.call(value)
    end
    wrap("p", "wall", guard: true) { |value, _following| "stopped #{value}" }
    3.times { run_point("x") }

    assert_equal "stopped x", run_point("x")
  end

  def test_a_guard_leaves_a_failure_of_the_core_as_it_is
    wrap("p", "wall", guard: true) { |value, following| following.call(value) }

    error = assert_raises(RuntimeError) { @hooks.call("p", "x") { raise "core broke" } }
    assert_equal "core broke", error.message
    assert_empty @reports
  end

  def test_what_comes_after_runs_at_most_once
    ran = 0
    wrap("p", "again") do |value, following|
      following.call(value)
      following.call(value)
    end

    assert_equal "core 1", @hooks.call("p", "x") { "core #{ran += 1}" }
    assert_equal 1, ran
    assert_match(/already run/, @reports.first)
  end

  def test_a_repeatable_point_runs_it_as_often_as_asked
    ran = 0
    wrap("p", "again") do |value, following|
      following.call(value)
      following.call(value)
    end
    @hooks.call("p", "x", repeatable: true) { ran += 1 }

    assert_equal 2, ran
    assert_empty @reports
  end

  def test_a_hook_that_fails_after_what_came_after_failed_does_not_run_it_again
    ran = 0
    wrap("p", "clumsy") do |value, following|
      following.call(value)
    rescue RuntimeError
      raise "something else"
    end

    error = assert_raises(RuntimeError) do
      @hooks.call("p", "x") do
        ran += 1
        raise "core broke"
      end
    end
    assert_equal ["core broke", 1], [error.message, ran]
  end

  def test_what_comes_after_cannot_be_run_once_the_hook_has_answered
    kept = nil
    ran = 0
    wrap("p", "late") do |_value, following|
      kept = following
      "mine"
    end
    @hooks.call("p", "x") { ran += 1 }

    assert_raises(TLRuby::Hooks::AlreadyRun) { kept.call("x") }
    assert_equal 0, ran
  end

  def test_only_overruns_in_a_row_count_against_a_hook
    slow = true
    wrap("p", "sometimes", limit: 0.01) do |value, following|
      @time += 0.02 if slow
      following.call("#{value}+")
    end
    2.times { run_point("x") }
    slow = false
    run_point("x")
    slow = true
    3.times { assert_equal "core got x+", run_point("x") }

    assert_equal "core got x", run_point("x")
  end

  def test_passing_on_what_is_not_plain_data_is_the_hooks_own_mistake
    wrap("p", "odd") { |_value, following| following.call(Struct.new(:held).new(+"x")) }

    assert_equal "core got x", run_point("x")
    assert_match(/Plugin odd: p: a hook value must be plain data/, @reports.first)
  end

  def test_a_removed_hook_is_gone
    remove = wrap("p", "gone") { |_value, _following| "mine" }
    remove.call

    assert_equal "core got x", run_point("x")
    assert_empty @hooks.list
  end

  def test_without_hooks_the_core_gets_the_value_itself
    value = +"mine"

    assert_same value, @hooks.call("p", value) { |received| received }
  end

  # --- today's hook and emit, and the pipeline's three hooks, on the new registry

  class Recorder
    def initialize(&applying)
      @applying = applying
    end

    def name = "recorder"
    def apply(context) = @applying.call(context)
  end

  def kernel_with(&applying)
    kernel = TLRuby::Kernel.new(warnings: StringIO.new)
    kernel.load(Recorder.new(&applying))
    kernel
  end

  def test_emit_calls_every_hook_in_order_and_an_error_still_comes_out
    seen = []
    kernel = kernel_with do |context|
      context.hook("thing") { |payload| seen << "one #{payload}" }
      context.hook("thing") { |payload| raise "no #{payload}" }
    end

    assert_raises(RuntimeError) { kernel.emit("thing", "x") }
    assert_equal ["one x"], seen
    kernel.unload("recorder")
    kernel.emit("thing", "y")
    assert_equal ["one x"], seen
  end

  Echo = Struct.new(:name, :description, :parameters) do
    def execute(arguments, signal: nil) = TLRuby::Tools::Result.text(arguments["say"].to_s)
    def changed_path(_arguments) = nil
  end

  def pipeline_run(say, &hooks)
    echo = Echo.new("echo", "says", { "type" => "object", "properties" => { "say" => { "type" => "string" } } })
    kernel = kernel_with do |context|
      context.tool(echo)
      hooks.call(context)
    end
    registry = Struct.new(:kernel) do
      def tools = kernel.tools
      def hooks(event) = kernel.registry.hooks.observers(event)
    end
    pipeline = TLRuby::Tools::Pipeline.new(registry.new(kernel))
    result = pipeline.call(TLRuby::LLM::ToolCall.new(id: "c1", name: "echo", arguments: { "say" => say }))
    [result.content.map(&:text).join, result.is_error]
  end

  def test_the_pipelines_three_hooks_behave_as_before_on_the_new_registry
    assert_equal ["hi", false], pipeline_run("hi") { |_context| nil }

    changed = pipeline_run("hi") { |c| c.hook("tool_call") { |call| { "say" => "#{call.arguments["say"]} there" } } }
    assert_equal ["hi there", false], changed

    denied = pipeline_run("hi") { |c| c.hook("tool_call") { |_call| [:deny, "not today"] } }
    assert_equal [true, true], [denied.first.include?("not today"), denied.last]

    stopped = pipeline_run("hi") { |c| c.hook("tool_execute") { |_call| raise "stop" } }
    assert_equal [true, true], [stopped.first.include?("stop"), stopped.last]

    replaced = pipeline_run("hi") do |c|
      c.hook("tool_result") { |_outcome| TLRuby::Tools::Result.text("other") }
    end
    assert_equal ["other", false], replaced
  end
end
