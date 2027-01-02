# frozen_string_literal: true

require "test_helper"
require "tlruby"
require "support/fake_llm"

class KernelTest < Minitest::Test
  Tool = Data.define(:name, :description, :parameters)

  FakePlugin = Data.define(:name, :body) do
    def apply(context) = body.call(context)
  end

  def setup
    @warnings = StringIO.new
    @kernel = TLRuby::Kernel.new(warnings: @warnings)
    @seen = []
  end

  def plugin(name, &body) = FakePlugin.new(name: name, body: body)

  def tool(name) = Tool.new(name: name, description: "#{name} tool", parameters: {})

  # A plugin with one tool, one hook and one service, all named after it.
  def full_plugin(name)
    plugin(name) do |context|
      context.tool(tool("#{name}-tool"))
      context.hook("tick") { |payload| @seen << [name, payload] }
      context.service("#{name}-service", :"#{name}_object")
    end
  end

  def tool_names = @kernel.tools.map(&:name)

  def assert_no_service(name)
    error = assert_raises(TLRuby::Kernel::PluginError) { @kernel.service(name) }
    assert_includes error.message, name
  end

  def assert_nothing_registered
    @kernel.emit("tick", 1)

    assert_empty tool_names
    assert_empty @seen
    assert_empty @kernel.plugins
  end

  def test_a_loaded_plugin_lists_its_tool_and_has_its_hook_called
    @kernel.load(full_plugin("a"))
    @kernel.emit("tick", 7)

    assert_equal ["a-tool"], tool_names
    assert_equal [["a", 7]], @seen
    assert_equal :a_object, @kernel.service("a-service")
    assert_equal ["a"], @kernel.plugins
  end

  def test_a_plugin_with_an_empty_name_is_rejected
    ["", "  "].each do |name|
      assert_raises(TLRuby::Kernel::PluginError) { @kernel.load(plugin(name) { |context| context.tool(tool("x")) }) }
    end

    assert_nothing_registered
  end

  def test_two_tools_with_one_name_are_rejected
    twice = plugin("twice") do |context|
      context.tool(tool("same"))
      context.tool(tool("same"))
    end
    error = assert_raises(TLRuby::Kernel::PluginError) { @kernel.load(twice) }

    assert_includes error.message, "same"
    assert_nothing_registered

    @kernel.load(plugin("first") { |context| context.tool(tool("same")) })
    assert_raises(TLRuby::Kernel::PluginError) do
      @kernel.load(plugin("second") { |context| context.tool(tool("same")) })
    end
    assert_equal ["same"], tool_names
    assert_equal ["first"], @kernel.plugins
  end

  def test_two_plugins_or_services_with_one_name_are_rejected
    @kernel.load(full_plugin("a"))

    assert_raises(TLRuby::Kernel::PluginError) { @kernel.load(full_plugin("a")) }
    assert_raises(TLRuby::Kernel::PluginError) do
      @kernel.load(plugin("b") { |context| context.service("a-service", :other) })
    end
    assert_equal :a_object, @kernel.service("a-service")
    assert_equal ["a-tool"], tool_names
  end

  def test_injecting_a_missing_service_rejects_the_plugin
    needy = plugin("needy") do |context|
      context.tool(tool("half"))
      context.inject("absent")
    end
    error = assert_raises(TLRuby::Kernel::PluginError) { @kernel.load(needy) }

    assert_includes error.message, "needy"
    assert_includes error.message, "absent"
    assert_nothing_registered
  end

  def test_two_plugins_that_need_each_other_are_both_rejected
    first, second = [%w[a b], %w[b a]].map do |own, other|
      plugin(own) do |context|
        context.service("#{own}-service", own)
        context.inject("#{other}-service")
      end
    end

    assert_raises(TLRuby::Kernel::PluginError) { @kernel.load(first) }
    assert_raises(TLRuby::Kernel::PluginError) { @kernel.load(second) }
    assert_empty @kernel.plugins
    assert_no_service("a-service")
    assert_no_service("b-service")
  end

  def test_an_apply_that_raises_leaves_nothing_behind
    released = []
    broken = plugin("broken") do |context|
      context.tool(tool("half"))
      context.hook("tick") { |payload| @seen << payload }
      context.service("half-service", 1)
      context.on_dispose { released << :first }
      context.on_dispose { released << :second }
      raise IOError, "disk gone"
    end

    assert_raises(TLRuby::Kernel::PluginError) { @kernel.load(broken) }
    assert_nothing_registered
    assert_no_service("half-service")
    assert_equal %i[second first], released
  end

  def test_a_failed_load_names_the_plugin_and_the_cause
    broken = plugin("broken") { raise IOError, "disk gone" }
    error = assert_raises(TLRuby::Kernel::PluginError) { @kernel.load(broken) }

    assert_equal "plugin broken failed to load: disk gone", error.message
    assert_instance_of IOError, error.cause
  end

  def test_an_interrupted_apply_also_leaves_nothing_behind
    interrupted = plugin("interrupted") do |context|
      context.tool(tool("half"))
      raise Interrupt
    end

    assert_raises(Interrupt) { @kernel.load(interrupted) }
    assert_nothing_registered
  end

  def test_unloading_removes_only_what_that_plugin_registered
    @kernel.load(full_plugin("a"))
    @kernel.load(full_plugin("b"))

    assert @kernel.unload("a")
    @kernel.emit("tick", 2)

    assert_equal ["b-tool"], tool_names
    assert_equal [["b", 2]], @seen
    assert_no_service("a-service")
    assert_equal :b_object, @kernel.service("b-service")
    assert_equal ["b"], @kernel.plugins
  end

  def test_unloading_twice_does_nothing_the_second_time
    @kernel.load(full_plugin("a"))
    @kernel.load(full_plugin("b"))
    @kernel.unload("a")

    refute @kernel.unload("a")
    assert_equal ["b-tool"], tool_names
    assert_empty @warnings.string
  end

  def test_a_plugin_that_others_still_need_is_not_unloaded
    @kernel.load(full_plugin("base"))
    @kernel.load(plugin("user") { |context| context.inject("base-service") })

    error = assert_raises(TLRuby::Kernel::PluginError) { @kernel.unload("base") }

    assert_includes error.message, "user"
    assert_equal ["base-tool"], tool_names
    assert_equal :base_object, @kernel.service("base-service")

    assert @kernel.unload("user")
    assert @kernel.unload("base")
    assert_empty tool_names
  end

  def test_a_plugin_can_be_loaded_again_after_unloading
    @kernel.load(full_plugin("a"))
    @kernel.unload("a")
    @kernel.load(full_plugin("a"))
    @kernel.emit("tick", 3)

    assert_equal ["a-tool"], tool_names
    assert_equal [["a", 3]], @seen
  end

  def failing_disposer_plugin(released)
    plugin("leaky") do |context|
      context.tool(tool("leaky-tool"))
      context.on_dispose { released << :first }
      context.on_dispose { raise IOError, "socket stuck" }
      context.on_dispose { released << :last }
    end
  end

  def test_a_failing_disposer_does_not_stop_the_others
    released = []
    @kernel.load(failing_disposer_plugin(released))

    assert @kernel.unload("leaky")
    assert_equal %i[last first], released
    assert_empty tool_names
    assert_empty @kernel.plugins
  end

  def test_a_failing_disposer_is_recorded_and_reported
    @kernel.load(failing_disposer_plugin([]))
    @kernel.unload("leaky")

    message = "plugin leaky did not release everything: IOError: socket stuck"
    assert_equal [message], @kernel.failures
    assert_equal "#{message}\n", @warnings.string
  end

  def test_hooks_run_in_the_order_they_were_registered
    @kernel.load(plugin("one") { |context| context.hook("tick") { @seen << 1 } })
    @kernel.load(plugin("two") { |context| context.hook("tick") { @seen << 2 } })
    @kernel.emit("tick", nil)
    @kernel.emit("unheard", nil)

    assert_equal [1, 2], @seen
  end

  BUILT_IN_TOOLS = %w[read bash edit write grep find ls ask timer subagent ptc].freeze

  def test_every_built_in_is_in_the_kernel_plugin_list
    kernel = TLRuby::CLI.boot({ "ANTHROPIC_API_KEY" => "test-key" }, warnings: @warnings)

    assert_equal ["anthropic", "tools", *BUILT_IN_TOOLS], kernel.plugins
    # The model is told of them by name, the same on every turn.
    assert_equal BUILT_IN_TOOLS.sort, kernel.tools.map(&:name)
    assert kernel.service("llm")
    # Every built-in tool is registered; the model is offered Pi's four, ask and timer.
    assert_equal %w[ask bash edit ptc read subagent timer write], kernel.service("tools").tools.map(&:name)
    assert_empty @warnings.string
  end

  def test_the_chosen_tools_are_the_ones_offered_to_the_model
    FakeLLM.run(text: "ok") do |url, server|
      out = StringIO.new
      env = { "ANTHROPIC_API_KEY" => "test-key", "ANTHROPIC_BASE_URL" => url }
      status = TLRuby::CLI.run(["-p", "hi"], out: out, err: @warnings, input: StringIO.new, env: env,
                                             tools: %w[grep read])

      assert_equal [0, "ok\n"], [status, out.string]
      assert_equal %w[grep read], server.requests.first.json["tools"].map { |tool| tool["name"] }
    end
  end

  # Seconds from starting the command to its first request reaching the server.
  def seconds_to_first_request
    FakeLLM.run(text: "ok") do |url, server|
      Dir.mktmpdir("tlruby-home") do |home|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        pid = Process.spawn(FakeLLM.environment(url, home), FakeLLM::EXE, "-p", "hi", out: File::NULL)
        sleep 0.002 while server.requests.empty? && Process.clock_gettime(Process::CLOCK_MONOTONIC) - started < 10
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        Process.wait(pid)
        refute_empty server.requests
        elapsed
      end
    end
  end

  def test_the_first_request_is_sent_within_half_a_second
    # The best of three, so that other test processes on the machine do not count.
    attempts = Array.new(3) { seconds_to_first_request }

    assert_operator attempts.min, :<=, 0.5, attempts.inspect
  end
end
