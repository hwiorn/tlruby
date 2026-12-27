# frozen_string_literal: true

require "minitest/autorun"
require "tlruby/agent/budget"
require "tlruby/ptc/runner"
require "tlruby/tools/ptc"

class PtcE2ETest < Minitest::Test
  def test_ptc_runs_ruby_program_brokers_tools_and_forbids_recursive_ptc
    seen = []
    broker = lambda do |name, args|
      seen << [name, args]
      { "ok" => true, "text" => "echo:#{args["msg"]}" }
    end
    budget = TLRuby::Agent::Budget.new
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: broker, timeout: 10.0)

    program = <<~RUBY
      a = call_tool("read", { "msg" => "hello" })
      b = call_tool("read", { "msg" => "world" })
      { "combined" => "\#{a["text"]}+\#{b["text"]}" }
    RUBY

    res = runner.run(program)
    assert res.success?, res.error
    assert_equal "echo:hello+echo:world", res.value["combined"]
    assert_equal [["read", { "msg" => "hello" }], ["read", { "msg" => "world" }]], seen

    # Recursive PTC must be refused by the parent broker boundary
    recursive = runner.run('call_tool("ptc", { "code" => "1 + 1" })')
    refute recursive.success?
    assert_match(/recursive|forbidden|not allowed/i, recursive.error.to_s)
  end

  def test_ptc_can_be_disabled_and_stopped_cleanly
    budget = TLRuby::Agent::Budget.new
    disabled = TLRuby::Tools::Ptc.new(runner: TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { {} }), enabled: false)
    res = disabled.execute({ "code" => "1 + 1" }, signal: nil)
    assert res.is_error
    assert_match(/disabled/i, res.content.first.text)

    # Timeout/stop kills subprocess cleanly
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { {} }, timeout: 0.4)
    timed = runner.run("sleep 10")
    refute timed.success?
    assert_match(/timed out|aborted/i, timed.error.to_s)
  end
end
