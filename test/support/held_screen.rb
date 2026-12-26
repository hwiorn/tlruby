# frozen_string_literal: true

require "json"
require "support/tui_session"

# The screen with the mod that holds hooks back, for tests that type while a
# run is at a given point. A test says which point with #hold.
module HeldScreen
  include TUISession

  WITH_MODS = File.expand_path("tlruby_with_mods", __dir__)
  ENTER = "\r"
  ALT_ENTER = "\e\r"

  # Yields the screen, the fake server, the folder through which hooks are held
  # and the home folder.
  def with_held(*replies, settings: nil, args: [])
    Dir.mktmpdir("tlruby-held") do |base|
      home, folder = %w[home folder].map { |name| File.join(base, name).tap { |path| Dir.mkdir(path) } }
      write(home, settings) if settings
      env = { "TLRUBY_TEST_MODS" => "held", "TLRUBY_TEST_HELD" => folder }
      with_screen(*replies, command: WITH_MODS, env: env, home: home, args: args, cols: 100,
                            rows: 40) do |screen, server, _|
        ready(screen)
        yield screen, server, folder, home
      end
    end
  end

  def write(home, settings)
    FileUtils.mkdir_p(File.join(home, ".tlruby/agent"), mode: 0o700)
    File.write(File.join(home, ".tlruby/agent/settings.json"), JSON.generate(settings))
  end

  def hold(folder, what) = File.write(File.join(folder, "#{what}.hold"), "")

  def held(screen, folder, what)
    screen.wait_until("#{what} was never held") { File.exist?(File.join(folder, "#{what}.held")) }
  end

  def free(folder, what) = File.delete(File.join(folder, "#{what}.hold"))

  def send_line(screen, text, key = ENTER) = screen.type("#{text}#{key}")

  # The same during a run, and waits until the screen shows it as waiting, so
  # that the test goes on only once the program has it.
  def queue(screen, text, key = ENTER)
    screen.type("#{text}#{key}")
    waiting(screen, text)
  end

  def waiting(screen, text)
    screen.wait_for(/(?:Steering|Follow-up): #{Regexp.escape(text)}/, "#{text.inspect} is not shown as waiting")
  end

  # What the user said in +request+, a message each.
  def said(request)
    mine = request.spoken.fetch("messages").select { it["role"] == "user" }
    mine.map { |message| Array(message["content"]).filter_map { it["text"] }.join }
  end

  def requests(screen, server, count)
    screen.wait_until("request #{count} never came") { server.requests.size >= count }
  end

  # The status row says Done once the run is over.
  def run_over(screen, message = "the run never ended")
    screen.wait_until(message) { screen.lines[-2].include?("Done") }
  end

  # The records of every session file under +home+, by path.
  def saved(home)
    Dir[File.join(home, ".tlruby/agent/sessions/**/*.jsonl")].sort.to_h do |path|
      [path, File.readlines(path).map { JSON.parse(it) }]
    end
  end

  def quit(screen)
    screen.key(:ctrl_c)
    screen.key(:ctrl_d)
    assert_equal 0, left(screen)
  end

  # A request that a usage limit refuses, which lifts +seconds+ from now.
  def limited(seconds)
    body = { type: "error", error: { type: "usage_limit_reached", message: "The usage limit has been reached",
                                     resets_at: Time.now.to_i + seconds } }
    FakeLLM.raw(JSON.generate(body), status: 429)
  end

  def answers(*words) = words.map { says(it) }
end
