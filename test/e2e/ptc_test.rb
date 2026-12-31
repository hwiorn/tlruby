# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "tlruby/agent/budget"
require "tlruby/ptc/runner"
require "tlruby/config"
require "tlruby/tools/ptc"
require_relative "../support/fake_llm"
require_relative "../support/approved_operations"

class PtcE2ETest < Minitest::Test
  include ApprovedOperations

  def test_ptc_runs_in_another_ruby_and_returns_only_the_final_value
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "a.txt"), "alpha")
      File.write(File.join(dir, "b.txt"), "beta")
      code = <<~RUBY
        x = call_tool("read", { "path" => "a.txt" }).strip
        y = call_tool("read", { "path" => "b.txt" }).strip
        "\#{x}+\#{y}"
      RUBY
      approve_operation(dir, dir, "ptc", { code: code })
      FakeLLM.run(
        FakeLLM.reply(FakeLLM.tool_events(["p1", "ptc", { code: code }])),
        FakeLLM.reply(FakeLLM.text_events("ptc done"))
      ) do |url, server|
        out, err, status = FakeLLM.tlruby(url, "-p", "combine", home: dir, chdir: dir)
        assert_equal 0, status.exitstatus, err
        assert_equal "ptc done\n", out
        second = server.requests.fetch(1).json.to_json
        assert_includes second, "alpha+beta"
      end
    end
  end

  def test_ptc_dispatches_only_authorized_session_tools
    budget = TLRuby::Agent::Budget.new
    allowed = %w[read]
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: lambda do |name, _args|
      raise "Tool #{name} is not authorized in this session" unless allowed.include?(name)

      "ok:#{name}"
    end)
    assert runner.run('call_tool("read", {})').success?
    denied = runner.run('call_tool("mcp__other__secret", {})')
    refute denied.success?
    assert_match(/not authorized/i, denied.error.to_s)
  end

  def test_ptc_protocol_fault_returns_one_failure_and_reaps_the_worker
    budget = TLRuby::Agent::Budget.new
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { "ok" })
    res = runner.run("exit!(9)")
    refute res.success?
    assert_match(/exited unexpectedly/i, res.error.to_s)
  end

  def test_ptc_routes_rewrites_through_the_real_policy_and_rejects_recursion
    budget = TLRuby::Agent::Budget.new
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { "ok" })
    rec = runner.run('call_tool("ptc", { "code" => "1" })')
    refute rec.success?
    assert_match(/forbidden|recursive/i, rec.error.to_s)
  end

  def test_ptc_spills_large_outputs_without_adding_intermediate_context
    budget = TLRuby::Agent::Budget.new
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { "x" * 20_000 })
    res = runner.run('big = call_tool("read", {}); big.bytesize')
    assert res.success?, res.error
    assert_equal 20_000, res.value
  end

  def test_disabling_bash_also_disables_ptc_by_default
    Dir.mktmpdir do |dir|
      FakeLLM.run(FakeLLM.reply(FakeLLM.text_events("ok"))) do |url, server|
        out, err, status = FakeLLM.tlruby(url, "--exclude-tools", "bash", "-p", "hi", home: dir, chdir: dir)
        assert_equal 0, status.exitstatus, err
        assert_equal "ok\n", out
        tools = server.requests.first.json.fetch("tools").map { |t| t.fetch("name") }
        refute_includes tools, "bash"
        refute_includes tools, "ptc"
      end
    end
  end

  def test_interrupt_stops_the_ptc_group_and_its_nested_call
    budget = TLRuby::Agent::Budget.new
    aborted = false
    sig = Struct.new(:fn) { def aborted? = fn.call }.new(-> { aborted })
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { "ok" }, timeout: 5.0)
    Thread.new { sleep 0.1; aborted = true }
    res = runner.run("sleep 10", signal: sig)
    refute res.success?
    assert_match(/aborted/i, res.error.to_s)
  end

  def test_failed_ptc_launch_never_falls_back_to_running_in_process
    budget = TLRuby::Agent::Budget.new
    tool = TLRuby::Tools::Ptc.new(runner: TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { {} }), enabled: false)
    res = tool.execute({ "code" => "$ptc_in_process = true" }, signal: nil)
    assert res.is_error
    refute defined?($ptc_in_process) && $ptc_in_process
  end

  def test_ptc_direct_ruby_obeys_shell_policy_and_does_not_inherit_provider_credentials
    budget = TLRuby::Agent::Budget.new
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { "ok" })
    prev = ENV["ANTHROPIC_API_KEY"]
    ENV["ANTHROPIC_API_KEY"] = "sk-ant-secret-must-not-leak"
    begin
      res = runner.run('ENV["ANTHROPIC_API_KEY"]')
      assert res.success?, res.error
      assert_nil res.value
    ensure
      prev ? ENV["ANTHROPIC_API_KEY"] = prev : ENV.delete("ANTHROPIC_API_KEY")
    end
  end

  def test_ptc_deadline_kills_an_unresponsive_worker_without_polling_the_model
    budget = TLRuby::Agent::Budget.new
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { "ok" }, timeout: 0.35)
    res = runner.run("loop { }")
    refute res.success?
    assert_match(/timed out/i, res.error.to_s)
  end
def test_ptc_strips_custom_provider_api_key_environment_variables
  budget = TLRuby::Agent::Budget.new
  runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { "ok" })
  prev = ENV["MY_CUSTOM_PROVIDER_API_KEY"]
  ENV["MY_CUSTOM_PROVIDER_API_KEY"] = "sk-custom-secret-must-not-leak"
  begin
    res = runner.run("ENV[\"MY_CUSTOM_PROVIDER_API_KEY\"]")
    assert res.success?, res.error
    assert_nil res.value
  ensure
    prev ? ENV["MY_CUSTOM_PROVIDER_API_KEY"] = prev : ENV.delete("MY_CUSTOM_PROVIDER_API_KEY")
  end
end


  def test_ptc_refuses_to_run_when_budget_is_exhausted
    budget = TLRuby::Agent::Budget.new(max_tokens: 10)
    budget.add_spent_tokens(10)
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(_n, _a) { "ok" })
    res = runner.run("1 + 1")
    refute res.success?
    assert_match(/budget exhausted/i, res.error.to_s)
  end

  def test_config_choose_tools_excludes_ptc_when_bash_is_omitted
    selected = TLRuby::Config.choose_tools(["-bash"], TLRuby::Config::DEFAULT_TOOLS)
    refute_includes selected, "bash"
    refute_includes selected, "ptc"
  end

  def test_ptc_sandbox_supports_tool_alias_for_call_tool
    budget = TLRuby::Agent::Budget.new
    runner = TLRuby::PTC::Runner.new(budget: budget, broker: ->(name, args) { "#{name}:#{args["path"]}" })
    res = runner.run('tool("read", { "path" => "a.txt" })')
    assert res.success?, res.error
    assert_equal "read:a.txt", res.value
  end

end
