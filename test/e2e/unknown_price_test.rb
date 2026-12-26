# frozen_string_literal: true

require "test_helper"
require "json"
require "support/tui_session"

# What the screen says of the cost of a provider of the user's own: a price
# models.json does not give is unknown, one of zeros is nothing.
class UnknownPriceTest < Minitest::Test
  include TUISession

  # The real program with the plugin that shows what a status area is told.
  WITH_MODS = File.expand_path("../support/tlruby_with_mods", __dir__)
  ZEROS = { "input" => 0, "output" => 0, "cacheRead" => 0, "cacheWrite" => 0 }.freeze

  def test_a_model_without_cost_is_told_as_of_unknown_cost
    assert_cost_shown({}, told: "nil", reported: "cost unknown")
  end

  def test_a_model_with_a_cost_of_zeros_is_told_as_free
    assert_cost_shown({ "cost" => ZEROS }, told: "0.0", reported: "$0.000")
  end

  private

  def assert_cost_shown(said, told:, reported:)
    reply = FakeLLM.completion([FakeLLM.chunk({ content: "from the lab" }),
                                FakeLLM.chunk(finish: "stop", usage: { prompt_tokens: 1000, completion_tokens: 200 })])
    Dir.mktmpdir("tlruby-price") do |home|
      FileUtils.mkdir_p(File.join(home, ".tlruby", "agent"), mode: 0o700)
      FakeLLM.run(reply) do |url, _server|
        lab = { "baseUrl" => "#{url}/v1", "api" => "openai-completions", "apiKey" => "lab-key",
                "models" => [{ "id" => "local" }.merge(said)] }
        File.write(File.join(home, ".tlruby", "agent", "models.json"), JSON.generate({ providers: { lab: lab } }),
                   perm: 0o600)
        env = FakeLLM.environment(url, home, { "TERM" => "xterm-256color", "TLRUBY_TEST_MODS" => "values" })
        PTYScreen.run([WITH_MODS, "--model", "lab/local"], env: env, chdir: home, rows: 30, cols: 100) do |screen|
          ready(screen)
          ask(screen, "go")
          answered(screen, "from the lab")
          screen.wait_for("holds 1200, cost #{told}", "the reply was not told of")
          ask(screen, "/usage")
          screen.wait_for("cache write 0 · #{reported}", "/usage did not say the cost")
          close_window(screen)
          screen.key(:ctrl_d)
          assert_equal 0, left(screen)
        end
      end
    end
  end
end
