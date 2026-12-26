# frozen_string_literal: true

require "test_helper"
require "async"
require "json"
require "rbconfig"
require "uri"
require "tlruby"

# Helpers shared by the tests of the error log and of the hang watch.
module ErrorLogSupport
  ROOT = File.dirname(__dir__)
  Plugin = Struct.new(:name, :version)

  # Clocks a test moves by hand: awake time, time with sleep, processor time.
  class Clocks
    attr_reader :monotonic, :boottime, :cpu

    def initialize
      @monotonic = 100.0
      @boottime = 100.0
      @cpu = 1.0
    end

    def pass(seconds, busy: 0.0, asleep: 0.0)
      @monotonic += seconds
      @boottime += seconds + asleep
      @cpu += busy
    end
  end

  def setup
    @home = Dir.mktmpdir("tlruby-log")
    @agent = File.join(@home, ".tlruby", "agent")
    @path = File.join(@agent, "logs", "errors.jsonl")
    @notices = []
  end

  def teardown
    FileUtils.chmod_R(0o700, @home)
    FileUtils.rm_rf(@home)
  end

  def open_log(**options)
    TLRuby::ErrorLog.new(@agent, **{ home: @home, env: {}, terminal_size: -> { [80, 24] },
                                     notify: ->(text) { @notices << text } }.merge(options))
  end

  def lines(path = @path)
    File.exist?(path) ? File.readlines(path).map { |line| JSON.parse(line) } : []
  end

  def written = [@path, "#{@path}.1"].filter_map { |path| File.read(path) if File.exist?(path) }.join

  def raised(error_class = RuntimeError, message = "boom")
    raise error_class, message
  rescue error_class => error
    error
  end

  def caught
    yield
    flunk "no error was raised"
  rescue StandardError => error
    error
  end

  # A ruby process of its own with the same load path, outside any type check.
  def ruby(script, *arguments)
    paths = $LOAD_PATH.grep(String).select { |dir| dir.start_with?(ROOT) }.flat_map { |dir| ["-I", dir] }
    [RbConfig.ruby, *paths, "-rtlruby", "-e", script, *arguments]
  end

  def run_ruby(script, *arguments) = Open3.capture2e(*ruby(script, *arguments))
end

class ErrorLogTest < Minitest::Test
  include ErrorLogSupport

  def test_a_plugin_hook_error_is_written_with_the_plugin_and_the_whole_call_path
    log = open_log
    log.session_id = "0192-session"
    hooks = [->(payload) { payload.fetch(:missing) }]
    error = caught { hooks.each { |hook| hook.call({}) } }

    log.record("plugin.hook", error, handled: "skipped the hook", plugin: Plugin.new("greet", "1.2.0"))

    entry = lines.fetch(0) { flunk "the error was not written to the log" }
    assert_equal "plugin.hook", entry["where"]
    assert_equal({ "name" => "greet", "version" => "1.2.0" }, entry["plugin"])
    assert_equal "KeyError", entry["error"]["class"]
    assert_equal "key not found: :missing", entry["error"]["message"]
    assert_equal error.backtrace, entry["error"]["backtrace"]
    assert_equal "skipped the hook", entry["handled"]
    assert_equal 1, entry["count"]
    assert_equal "0192-session", entry["session"]
    assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d+(Z|[+-]\d\d:\d\d)\z/, entry["time"])
    assert_equal TLRuby::VERSION, entry["tlruby"]
    assert_equal RUBY_VERSION, entry["ruby"]
    assert_equal RUBY_PLATFORM, entry["platform"]
    assert_equal [80, 24], entry["terminal"].values_at("columns", "rows")
  end

  def test_an_error_while_drawing_the_screen_is_written_with_its_call_path
    log = open_log(env: { "TERM" => "xterm-256color", "TERM_PROGRAM" => "ghostty" })
    draw = ->(frame) { frame.render_widget(nil) }

    log.record("tui.draw", caught { draw.call(Object.new) }, handled: "closed the screen")

    entry = lines.fetch(0)
    assert_equal "tui.draw", entry["where"]
    assert_equal "NoMethodError", entry["error"]["class"]
    assert_match(/undefined method [`']render_widget'/, entry["error"]["message"])
    assert(entry["error"]["backtrace"].any? { |frame| frame.include?("error_log_test.rb") })
    assert_equal %w[xterm-256color ghostty], entry["terminal"].values_at("TERM", "TERM_PROGRAM")
    assert_nil entry["plugin"]
  end

  def test_a_chain_of_causes_is_written_with_each_call_path
    error = caught do
      begin
        begin
          Integer(nil)
        rescue TypeError
          raise IOError, "the stream is closed"
        end
      rescue IOError
        raise "plugin greet failed to load"
      end
    end

    open_log.record("plugin.load", error, handled: "did not load the plugin")

    entry = lines.fetch(0)
    assert_equal %w[IOError TypeError], entry["causes"].map { |cause| cause["class"] }
    assert_equal "the stream is closed", entry["causes"][0]["message"]
    assert(entry["causes"].all? { |cause| cause["backtrace"].any? })
  end

  def test_a_very_long_message_and_call_path_are_cut_with_a_note
    error = RuntimeError.new("x " * 50_000)
    error.set_backtrace(Array.new(5_000) { |index| "lib/deep.rb:#{index}:in 'dig'" })

    open_log.record("tool.execute", error, handled: "returned an error")

    entry = lines.fetch(0)
    assert_operator entry["error"]["message"].length, :<, 2_100
    assert_match(/\[\.\.\. \d+ more characters cut\]\z/, entry["error"]["message"])
    frames = entry["error"]["backtrace"]
    assert_operator frames.length, :<=, 101
    assert_equal "lib/deep.rb:0:in 'dig'", frames.first
    assert_equal "lib/deep.rb:4999:in 'dig'", frames.last
    assert(frames.any? { |frame| frame.match?(/\A\[\.\.\. \d+ frames cut\]\z/) })
  end

  def test_an_error_that_cannot_give_its_message_is_still_written
    broken = Class.new(StandardError) { def message = raise(NotImplementedError, "no message") }

    open_log.record("tool.execute", caught { raise broken }, handled: "returned an error")

    assert_match(/message unavailable/, lines.fetch(0)["error"]["message"])
  end

  def test_the_same_error_repeating_is_counted_instead_of_written_again
    log = open_log

    first = log.record("tui.draw", raised, handled: "skipped the frame")
    assert_equal 1, lines.length, "the first one is written at once"
    reports = Array.new(999) { log.record("tui.draw", raised, handled: "skipped the frame") }

    assert first.first?
    assert reports.none?(&:first?)
    assert_operator lines.length, :<, 20
    assert_operator lines.last["count"], :>=, 512, "a crash now would lose at most half of the count"
    log.close
    last = lines.last
    assert_equal 1000, last["count"]
    assert_equal lines.first["id"], last["repeat_of"]
    assert_equal %w[tui.draw RuntimeError], last.values_at("where", "class")

    log.record("tui.draw", raised(ArgumentError), handled: "skipped the frame")
    assert_equal "ArgumentError", lines.last["error"]["class"], "another class is another error"
  end

  def test_the_next_start_says_so_after_a_run_was_killed
    script = <<~RUBY
      log = TLRuby::ErrorLog.new(ARGV[0])
      log.session_id = "dead-session"
      TLRuby::ErrorLog::RunMarker.new(log).guard { Process.kill(ARGV[1], Process.pid); sleep 5 }
    RUBY
    %w[KILL ABRT].each do |signal|
      _, status = run_ruby(script, @agent, signal)
      assert status.signaled?, "the child should die of SIG#{signal}"

      marker = TLRuby::ErrorLog::RunMarker.new(open_log)
      notice = marker.guard { marker.sweep }

      assert_equal "tlruby ended unexpectedly last time (details in ~/.tlruby/agent/logs/errors.jsonl)", notice
      entry = lines.last
      assert_equal "run", entry["where"]
      assert_match(/pid #{status.pid}, .*session dead-session/, entry["event"])
      assert_nil marker.sweep, "it is said once"
    end
  end

  def test_no_alarm_while_another_run_is_alive_or_after_an_ordinary_end
    script = <<~RUBY
      log = TLRuby::ErrorLog.new(ARGV[0])
      TLRuby::ErrorLog::RunMarker.new(log).guard do
        $stdout.puts "running"
        $stdout.flush
        case $stdin.gets.to_s.strip
        when "interrupt" then raise Interrupt
        when "exit" then exit 1
        when "term" then Process.kill(:TERM, Process.pid); sleep 5
        end
      end
    RUBY
    marker = TLRuby::ErrorLog::RunMarker.new(open_log)

    %w[done interrupt exit term].each do |way|
      Open3.popen3(*ruby(script, @agent)) do |input, output, errors, wait|
        assert_equal "running\n", output.gets, -> { errors.read }
        marker.guard { assert_nil marker.sweep, "another tlruby is still running" }
        input.puts way
        wait.value
      end
      marker.guard { assert_nil marker.sweep, "#{way} is an ordinary end" }
    end
    assert_empty Dir.children(File.join(@agent, "logs", "running"))
  end

  def test_an_exception_out_of_the_program_is_told_at_the_next_start
    marker = TLRuby::ErrorLog::RunMarker.new(open_log)
    assert_raises(IOError) { marker.guard { raise IOError, "gone" } }
    handled = TLRuby::ErrorLog::RunMarker.new(open_log)
    handled.guard { handled.crashed! }

    again = TLRuby::ErrorLog::RunMarker.new(open_log)
    notice = again.guard { again.sweep }

    assert_equal "tlruby ended unexpectedly 2 times (details in ~/.tlruby/agent/logs/errors.jsonl)", notice
  end

  def test_two_processes_writing_at_once_lose_and_tear_no_line
    script = <<~RUBY
      log = TLRuby::ErrorLog.new(ARGV[0], max_bytes: Integer(ARGV[2]))
      $stdin.gets
      150.times do |index|
        raise "writer \#{ARGV[1]} " + "y " * 450
      rescue RuntimeError => error
        log.record("\#{ARGV[1]}-\#{index}", error, handled: "kept going")
      end
    RUBY
    # Big enough to keep everything, small enough to rotate once.
    pipes = %w[a b].map { |name| IO.popen(ruby(script, @agent, name, "300000"), "w") }
    pipes.each { |pipe| pipe.puts "go" }
    pipes.each(&:close)

    assert File.exist?("#{@path}.1"), "the file was rotated while both wrote"
    wheres = (lines("#{@path}.1") + lines).map { |entry| entry["where"] }
    expected = %w[a b].flat_map { |name| Array.new(150) { |index| "#{name}-#{index}" } }
    assert_equal expected.sort, wheres.sort
  end

  def test_writing_from_the_event_loop_prints_nothing_over_the_screen
    script = <<~RUBY
      require "async"
      log = TLRuby::ErrorLog.new(ARGV[0])
      marker = TLRuby::ErrorLog::RunMarker.new(log)
      Sync do
        marker.guard do
          marker.sweep
          2.times { |index| log.record("tui.draw.\#{index}", RuntimeError.new("boom"), handled: "kept going") }
        end
      end
    RUBY
    run_ruby('TLRuby::ErrorLog::RunMarker.new(TLRuby::ErrorLog.new(ARGV[0])).guard { Process.kill(:KILL, Process.pid) }',
             @agent)

    output, status = run_ruby(script, @agent)

    assert status.success?, output
    assert_empty output
    assert_equal %w[run tui.draw.0 tui.draw.1], lines.map { |entry| entry["where"] }
  end

  def test_a_line_cut_short_earlier_does_not_spoil_the_next_one
    open_log.record("first", raised, handled: "kept going")
    File.write(@path, '{"half', mode: "a")

    open_log.record("second", raised, handled: "kept going")

    assert_equal "second", JSON.parse(File.readlines(@path).last)["where"]
  end

  def test_a_log_that_cannot_be_written_does_not_stop_the_program_and_is_said_once
    FileUtils.mkdir_p(@agent)
    File.write(File.join(@agent, "logs"), "a file where the folder should be")
    log = open_log

    reports = %w[a b c].map { |where| log.record(where, raised, handled: "kept going") }

    assert reports.none?(&:written)
    assert_equal "Error: boom (the error log could not be written)", reports.first.notice
    assert_equal 1, @notices.length
    assert_match(%r{\Acannot write the error log at ~/\.tlruby/agent/logs/errors\.jsonl: }, @notices.first)
    refute log.note("hang", "answered again")
    log.close
    assert_equal 1, @notices.length

    deaf = open_log(notify: ->(_) { raise IOError, "the screen is gone" })
    refute deaf.record("a", raised, handled: "kept going").written
    marker = TLRuby::ErrorLog::RunMarker.new(open_log(notify: ->(_) { raise IOError, "the screen is gone" }))
    assert_equal :ran, marker.guard { :ran }
    assert_match(/\Acannot write the error log/, deaf.failure)
  end

  def test_nothing_is_written_through_a_symlink_or_into_a_pipe
    outside = File.join(@home, "outside")
    Dir.mkdir(outside)
    target = File.join(outside, "target")
    File.write(target, "untouched\n")
    logs = File.join(@agent, "logs")
    lock = File.join(logs, "errors.lock")
    FileUtils.mkdir_p(logs)
    plants = {
      "a linked log" => -> { File.symlink(target, @path) },
      "a linked lock" => -> { File.symlink(target, lock) },
      "a named pipe" => -> { File.mkfifo(@path) },
      "a linked folder" => lambda {
        FileUtils.rm_rf(logs)
        File.symlink(outside, logs)
      }
    }

    plants.each do |name, plant|
      FileUtils.rm_f([@path, lock])
      plant.call
      report = open_log.record("cli.run", raised, handled: "ended")

      refute report.written, name
      assert_equal "untouched\n", File.read(target), name
      assert_equal ["target"], Dir.children(outside), name
    end
  end

  def test_without_a_home_folder_nothing_is_written_and_it_is_said_once
    log = TLRuby::ErrorLog.new(nil, env: {}, notify: ->(text) { @notices << text })

    reports = Array.new(2) { log.record("cli.run", raised, handled: "ended") }

    assert reports.none?(&:written)
    assert_equal ["cannot write the error log: there is no home folder"], @notices
    marker = TLRuby::ErrorLog::RunMarker.new(log)
    assert_nil marker.guard { marker.sweep }
  end

  def test_api_keys_are_removed_wherever_they_appear
    keys = ["given-key-0123456789", "env-key-abcdefgh", "later-key-ABCDEFGH", "pass/word+with space",
            "sk-ant-api03-shapedkey000000000000", "ghp_abcdefghijklmnopqrstuvwxyz0123456789",
            "bearer-token-1234567890", "url-password-9876", "query-value-5555",
            "AIzaSyA-abcdefghijklmnopqrstuvwxyz012345"]
    env = { "OPENAI_API_KEY" => keys[1], "DB_PASSWORD" => keys[3], "EMPTY_API_KEY" => "", "PWD" => @home }
    mask = TLRuby::KeyMask.new
    mask.add(keys[0], nil, "")
    log = open_log(env:, mask: mask)
    # A key learned after the log was made, as that of another model.
    mask.add(keys[2])
    message = <<~TEXT
      401 from https://user:#{keys[7]}@api.example.com/v1?key=#{keys[8]}&x=1
      Authorization: Bearer #{keys[6]} x-api-key: #{keys[4]} #{keys[0]} #{keys[1]} #{keys[2]}
      #{keys[5]} #{keys[9]} #{URI.encode_www_form_component(keys[3])} #{keys[3]} under #{@home}
    TEXT
    error = caught do
      begin
        raise IOError, "cause with #{keys[0]}"
      rescue IOError
        raise message
      end
    end

    report = log.record("llm #{keys[0]}", error, handled: "gave up on #{keys[1]}",
                        plugin: Plugin.new("p-#{keys[2]}", keys[0]), data: { keys[0].to_sym => "value" })
    log.note("llm", "retrying with #{keys[1]}")

    keys.each do |key|
      refute_includes written, key
      refute_includes written, URI.encode_www_form_component(key)
      refute_includes report.notice, key
    end
    assert_includes written, "api.example.com/v1", "what is no key stays"
    assert_includes written, "[removed]"
    assert_includes written, "under #{@home}", "PWD is no password"
  end

  def test_conversation_and_tool_results_are_written_only_as_kind_and_size
    prompt = "Please refactor the billing module for Margaret Hamilton"
    result = [{ type: "text", text: "first line of the hidden report\nsecond line: salary 182000 euros" }]
    log = open_log
    copies = [
      "cannot handle #{prompt}",
      "cannot handle #{prompt[10, 40]} here",
      "bad line: second line: salary 182000 euros",
      prompt.inspect
    ]

    copies.each_with_index do |text, index|
      log.record("tool.#{index}", RuntimeError.new(text), handled: "returned an error",
                                                          data: { prompt:, tool_result: result })
    end

    ["Margaret", "billing", "salary", "182000", "hidden report"].each { |word| refute_includes written, word }
    data = lines.first["data"]
    assert_equal({ "name" => "prompt", "type" => "String", "bytes" => prompt.bytesize }, data[0])
    assert_equal %w[tool_result Array], data[1].values_at("name", "type")
    assert_equal result[0].values.sum { |value| value.to_s.bytesize }, data[1]["bytes"]
    assert_equal "cannot handle [data]", lines.first["error"]["message"]
  end

  def test_ruby_errors_that_quote_values_are_written_without_them
    hidden = "Zanzibar wants 3 ponies"
    log = open_log
    errors = [
      caught { {}.fetch(hidden) },
      caught { Integer(hidden) },
      caught { JSON.parse("{\"a\": #{hidden}") },
      caught do
        case [hidden]
        in [Integer] then nil
        end
      end,
      caught { hidden.dup.freeze << "x" },
      caught { [hidden].freeze << 1 },
      caught { Regexp.new("(#{hidden}") },
      caught { 1.public_send(hidden) },
      caught { raise ArgumentError, "got #<struct text=#{hidden.inspect}>" },
      caught { raise ArgumentError, "no session matches '#{hidden}'" }
    ]

    errors.each_with_index { |error, index| log.record("case.#{index}", error, handled: "kept going") }

    %w[Zanzibar ponies].each { |word| refute_includes written, word }
    messages = lines.map { |entry| entry["error"]["message"] }
    assert_equal errors.length, messages.length
    assert_match(/\Akey not found: \[\d+ bytes\]\z/, messages[0])
    assert_match(/\Ainvalid value for Integer\(\): \[\d+ bytes\]\z/, messages[1])
    assert_match(/\A\[message of \d+ bytes not written\]\z/, messages[2])
    assert_match(/\A\[message of \d+ bytes not written\]\z/, messages[3])
    assert_match(/\Acan't modify frozen String: \[\d+ bytes\]\z/, messages[4])
  end

  def test_a_wrapping_error_repeats_its_cause_only_as_the_cause_is_written
    hidden = "Zanzibar wants 3 ponies"
    error = caught do
      JSON.parse("{\"a\": #{hidden}")
    rescue JSON::ParserError => failure
      raise "plugin greet failed to load: #{failure.message}"
    end

    open_log.record("plugin.load", error, handled: "did not load the plugin")

    refute_includes written, "Zanzibar"
    assert_match(/\Aplugin greet failed to load: \[message of \d+ bytes not written\]\z/,
                 lines.fetch(0)["error"]["message"])
  end

  def test_data_in_any_collection_is_taken_out_and_too_much_of_it_drops_the_message
    log = open_log

    log.record("a", RuntimeError.new("no file for Margaret Hamilton"), handled: "kept going",
                                                                       data: { names: Set["Margaret Hamilton"] })
    log.record("b", RuntimeError.new("no file for anyone"), handled: "kept going",
                                                            data: { result: "z " * 2_100_000 })

    assert_equal "no file for [data]", lines[0]["error"]["message"]
    assert_match(/\A\[message of 18 bytes not written\]\z/, lines[1]["error"]["message"])
  end

  def test_a_large_repetitive_result_does_not_hold_up_the_log
    script = <<~RUBY
      log = TLRuby::ErrorLog.new(ARGV[0])
      message = "a" * 8_000
      data = { result: "a" * 1_000_000, lines: Array.new(20_000) { |index| "line number \#{index} of it" } }
      cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      log.record("tool.execute", RuntimeError.new(message), handled: "kept going", data:)
      puts Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
    RUBY

    seconds = Array.new(3) do
      output, status = run_within(60, *ruby(script, @agent))
      assert status&.success?, "did not finish: #{output}"
      Float(output.lines.last)
    end

    puts "processor seconds to record 1 MB of data: #{seconds.map { |value| value.round(3) }.join(" ")}"
    assert_time(seconds.min, :<, 1.0)
  end

  # What +command+ said and how it ended, without a status when it did not end
  # within +seconds+. macOS has no timeout command.
  def run_within(seconds, *command)
    Open3.popen2e(*command) do |input, output, waiter|
      input.close
      said = Thread.new { output.read }
      ended = waiter.join(patient(seconds))
      Process.kill(:KILL, waiter.pid) unless ended
      [said.value, ended && waiter.value]
    end
  end

  def test_names_that_are_part_of_the_code_stay_readable
    log = open_log

    log.record("a", caught { {}.fetch("stop_reason") }, handled: "kept going")
    log.record("b", caught { nil.upcase }, handled: "kept going")
    log.record("c", caught { File.read("/nonexistent/tlruby") }, handled: "kept going")

    assert_equal ["key not found: \"stop_reason\"", "undefined method 'upcase' for nil",
                  "No such file or directory @ rb_sysopen - /nonexistent/tlruby"],
                 lines.map { |entry| entry["error"]["message"].tr("`", "'") }

    error = RuntimeError.new("TLRuby::Token::Store and Auth::Secret::Manager, token == expected")
    error.set_backtrace(["lib/secret.rb:12:in 'TLRuby::Secret::Resolver#resolve'"])
    log.record("d", error, handled: "kept going")

    assert_equal error.message, lines.last["error"]["message"]
    assert_equal error.backtrace, lines.last["error"]["backtrace"]
  end

  def test_bytes_that_are_no_text_are_written_as_text
    open_log.record("tool.execute", RuntimeError.new("bad \xff\xfe bytes".b), handled: "returned an error",
                                                                              data: { result: "\xff".b * 100 })

    assert_match(/\Abad .* bytes\z/, lines.fetch(0)["error"]["message"])
  end

  def test_only_the_owner_can_read_the_log
    previous = File.umask(0)
    open_log.record("cli.run", raised, handled: "ended")

    assert_equal 0o700, File.stat(File.dirname(@path)).mode & 0o777
    assert_equal 0o600, File.stat(@path).mode & 0o777

    File.chmod(0o644, @path)
    File.chmod(0o755, File.dirname(@path))
    open_log.record("cli.run", raised, handled: "ended")

    assert_equal 0o700, File.stat(File.dirname(@path)).mode & 0o777
    assert_equal 0o600, File.stat(@path).mode & 0o777
  ensure
    File.umask(previous)
  end

  def test_the_oldest_lines_go_first_when_the_log_is_over_its_size
    log = open_log(max_bytes: 20_000)

    200.times { |index| log.record("where-#{index}", raised, handled: "kept going") }

    [@path, "#{@path}.1"].each { |path| assert_operator File.size(path), :<=, 20_000 }
    kept = (lines("#{@path}.1") + lines).map { |entry| Integer(entry["where"].delete_prefix("where-")) }
    assert_equal 199, kept.last
    assert_equal (kept.first..199).to_a, kept, "nothing newer than the oldest kept one is missing"
    refute_includes kept, 0
  end

  def test_the_screen_line_names_the_reason_and_where_it_was_written
    log = open_log

    plain = log.record("tui.draw", RuntimeError.new("no \e[31mcolour\a\nsecond line"), handled: "skipped")
    plugin = log.record("plugin.hook", raised(IOError, "z" * 900), handled: "skipped",
                                                                   plugin: Plugin.new("greet", "1"))

    assert_equal "Error: no colour (details in ~/.tlruby/agent/logs/errors.jsonl)", plain.notice
    assert_match(%r{\APlugin greet failed: z+\.\.\. \(details in ~/\.tlruby/agent/logs/errors\.jsonl\)\z},
                 plugin.notice)
    assert_operator plugin.notice.length, :<, 300
  end

  def test_what_tlruby_says_is_english
    log = open_log
    notices = [log.record("a", RuntimeError.new(""), handled: "skipped").notice]
    marker = TLRuby::ErrorLog::RunMarker.new(log)
    assert_raises(IOError) { marker.guard { raise IOError } }
    notices << marker.sweep

    assert_equal "Error: RuntimeError (details in ~/.tlruby/agent/logs/errors.jsonl)", notices.first
    notices.each { |notice| assert_match(/\A[\x20-\x7e]+\z/, notice) }
  end
end

class HangWatchTest < Minitest::Test
  include ErrorLogSupport

  def hangs = lines.select { |entry| entry["where"] == "hang" && entry["error"] }
  def events = lines.filter_map { |entry| entry["event"] }

  def watch(clocks = Clocks.new)
    [TLRuby::HangWatch.new(open_log, thread: Thread.current, clocks:), clocks]
  end

  def pass(watcher, clocks, seconds, **time)
    seconds.times do
      clocks.pass(1.0, **time)
      watcher.check
    end
  end

  # The reactor of the program in little: a task that beats and the work under it.
  def with_event_loop(watcher)
    Sync do |task|
      beating = task.async do
        loop do
          watcher.beat
          sleep 0.05
        end
      end
      watcher.start
      sleep patient(0.2)
      yield
      sleep patient(0.2)
    ensure
      watcher.stop
      beating&.stop
    end
  end

  def quick_watch = TLRuby::HangWatch.new(open_log, thread: Thread.current, limit: patient(0.4), beat: 0.05, tick: 0.05)

  def endless_mod(seconds)
    stop_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    nil while Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop_at
  end

  def test_an_endless_loop_is_written_with_the_call_path_it_was_in
    watcher = quick_watch

    with_event_loop(watcher) { endless_mod(patient(1.5)) }

    assert_equal 1, hangs.length
    assert(hangs[0]["error"]["backtrace"].any? { |frame| frame.include?("endless_mod") })
    assert_equal "TLRuby::HangWatch::Hang", hangs[0]["error"]["class"]
    assert_match(/\Athe event loop has not run for \d+\.\d s\z/, hangs[0]["error"]["message"])
    told = Float(events.join[/answered again after ([\d.]+) s/, 1])
    assert_operator told, :>=, patient(1.5) - 0.5
    assert_operator told, :<, patient(1.5) + patient(0.5)
  end

  def test_a_long_tool_run_that_leaves_the_loop_running_is_not_a_hang
    watcher = quick_watch

    with_event_loop(watcher) do
      sleep patient(1.0)
      Process.wait(Process.spawn("sleep", patient(1).to_s))
      watcher.pause { Thread.new { sleep patient(1.0) }.join }
      watcher.pause { watcher.pause { endless_mod(patient(1.0)) } }
    end

    assert_empty lines
  end

  def test_one_hang_makes_one_record
    watcher, clocks = watch
    watcher.beat

    pass(watcher, clocks, 5)
    assert_empty hangs, "five seconds are not yet over five seconds"
    pass(watcher, clocks, 60)

    assert_equal 1, hangs.length
    watcher.beat
    pass(watcher, clocks, 20)
    assert_equal 2, hangs.length, "the next hang is another record, though it is in the same place"
    assert_equal hangs[0]["error"]["backtrace"].first, hangs[1]["error"]["backtrace"].first
  end

  def test_nothing_is_written_before_the_event_loop_first_runs
    watcher, clocks = watch

    pass(watcher, clocks, 60)

    assert_empty lines
  end

  def test_waking_from_sleep_or_from_a_stop_is_not_a_hang
    watcher, clocks = watch
    watcher.beat
    pass(watcher, clocks, 4)

    # The computer slept: only the clock that counts sleep went on.
    clocks.pass(1.0, asleep: 3600.0)
    watcher.check
    pass(watcher, clocks, 4)
    assert_empty hangs
    assert_nil watcher.beat

    # Ctrl+Z, or a system whose plain clock runs on in sleep: the watch itself is late.
    clocks.pass(3600.0, busy: 0.01)
    watcher.check
    pass(watcher, clocks, 4)
    assert_empty hangs
    assert_nil watcher.beat

    # The event loop may be first to run after the stop.
    clocks.pass(3600.0, busy: 0.01)
    assert_nil watcher.beat
    watcher.check
    assert_empty lines
  end

  def test_a_stopped_process_is_not_reported_as_hung
    script = <<~RUBY
      require "async"
      log = TLRuby::ErrorLog.new(ARGV[0])
      watch = TLRuby::HangWatch.new(log, limit: #{patient(0.5)}, beat: 0.05, tick: 0.1)
      Sync do |task|
        beating = task.async { loop { watch.beat; sleep 0.05 } }
        watch.start
        # The script's own pipe, outside the reactor so that it warns of nothing.
        Fiber.blocking do
          $stdout.puts "running"
          $stdout.flush
          $stdin.gets
        end
        sleep #{patient(0.5)}
        watch.stop
        beating.stop
      end
    RUBY
    output = ""
    IO.popen(ruby(script, @agent), "r+", err: %i[child out]) do |child|
      assert_equal "running\n", child.gets
      Process.kill(:STOP, child.pid)
      sleep patient(2.5)
      Process.kill(:CONT, child.pid)
      child.puts "go on"
      output = child.read
    end

    assert $?.success?
    assert_empty output
    assert_empty lines
  end

  def test_the_length_of_the_hang_is_told_when_the_loop_answers
    watcher, clocks = watch
    watcher.beat
    pass(watcher, clocks, 7, busy: 1.0)
    # Stopped in the middle of a hang: the stop is not part of its length.
    clocks.pass(100.0)
    watcher.check
    pass(watcher, clocks, 5, busy: 1.0)

    assert_in_delta 13.0, watcher.beat, 1.1
    assert_equal ["the event loop answered again after 13.0 s"], events
    assert_nil watcher.beat
    assert_equal 1, hangs.length
  end

  def test_a_hang_the_watch_could_not_see_is_written_when_it_ends
    watcher, clocks = watch
    watcher.beat

    # A native call that keeps the interpreter lock: no look of the watch at all.
    clocks.pass(30.0, busy: 29.0)

    assert_in_delta 30.0, watcher.beat
    assert_equal ["the event loop did not run for 30.0 s; no call path, the watch did not see it"], events
    assert_empty hangs
  end

  def test_a_watch_that_fails_says_so_and_does_not_print_on_the_screen
    clocks = Clocks.new
    def clocks.boottime = @fail ? raise(IOError, "clock gone") : super
    watcher = TLRuby::HangWatch.new(open_log, thread: Thread.current, tick: 0.02, clocks:)

    _, errors = capture_subprocess_io do
      watcher.start
      clocks.instance_variable_set(:@fail, true)
      sleep patient(0.2)
      watcher.stop
      watcher.stop
    end

    assert_empty errors
    assert_equal ["hang_watch"], lines.map { |entry| entry["where"] }
  end

  def test_watching_while_idle_stays_under_one_percent_of_the_processor
    script = <<~RUBY
      require "async"
      log = TLRuby::ErrorLog.new(ARGV[0])
      watch = TLRuby::HangWatch.new(log)
      Sync do |task|
        beating = task.async { loop { watch.beat; sleep TLRuby::HangWatch::BEAT_SECONDS } }
        watch.start
        sleep 0.5
        cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        sleep 4
        used = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu
        puts used / (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 100
        watch.stop
        beating.stop
      end
    RUBY

    percents = Array.new(3) do
      output, status = run_ruby(script, @agent)
      assert status.success?, output
      Float(output.lines.last)
    end

    puts "idle processor use with the watch, percent: #{percents.map { |value| value.round(3) }.join(" ")}"
    assert_operator percents.min, :<=, 1.0
    assert_empty lines
  end
end
