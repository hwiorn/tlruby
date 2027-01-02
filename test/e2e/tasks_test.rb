# frozen_string_literal: true

require "test_helper"
require "support/timer_helpers"
require "fileutils"
require "support/tui_session"

# /tasks in the real program: the commands and timers the model left behind.
class TasksE2eTest < Minitest::Test
  include TUISession
  include TimerHelpers

  UP = "\e[A"
  DOWN = "\e[B"
  PAGE_UP = "\e[5~"
  HEADING = /\A[\s│┃|]*(running|waiting|completed)\b[^→]{0,16}\z/i
  ELAPSED = /\d+(?:\.\d+)? ?(?:ms|s|m|h)\b|\d+:\d\d/
  LOG_ERROR = /could ?n.t|cannot|can.t|unable|unavailable|missing|removed|unreadable|denied|replaced|changed|not (?:a|the|found)/i
  SECRET = "sk-tlr-inspector-secret-0001"

  # ledger: REQ-JOB-2 input_classes
  # ledger: REQ-JOB-2 trust_boundary
  # ledger: REQ-JOB-2 reach
  # allium:protected-task-inspector
  def test_tasks_is_protected_and_lists_active_and_finished_work_by_kind
    ScreenFolder.make do |base|
      home, project = folders(base)
      lay(home, ".tlruby/agent/prompts/tasks.md", "Template tasks $1.")
      lay(home, ".tlruby/agent/skills/tasks/SKILL.md", "---\ndescription: Does tasks.\n---\nSteps of tasks.\n")
      work = [
        background("call_1", held("job-held", "release-held")),
        background("call_2", ": job-okay; printf 'out-%s\\n' okay"),
        background("call_3", ": job-broke; exit 4"),
        ["call_4", "timer", { seconds: 600, task: "water-the-plants" }]
      ]

      with_screen(script(work), home: home, project: project, rows: 50, cols: 120) do |screen, server|
        ready(screen)
        open_tasks(screen)
        screen.wait_for(/no (?:\w+ ){0,2}(?:tasks|jobs)/i, "an empty list says that there is no task")
        close_tasks(screen)

        ask(screen, "start the work")
        allow_until(screen, "the background calls were not answered", %w[job-held job-okay job-broke water-the-plants]) do
          screen.text.include?("launched-ok")
        end
        # The ends of two jobs start a turn of their own; what is asked during it goes along with it.
        ["Task #2: exit code 0", "Task #3: exit code 4"].each { |ended| screen.wait_for(ended) }
        screen.wait_until("the turn of the ended jobs never ended") { screen.lines.any? { |line| line.match?(/\A \S Done\b/) } }
        ask(screen, "hold the turn")
        screen.wait_for("busy-answer")
        open_tasks(screen)
        assert_listed(screen)
        close_tasks(screen)

        screen.key(:esc)
        screen.wait_for(/interrupted|aborted|cancel/i, "Esc stops the held turn")
        # What was asked comes back into the box.
        input_shows(screen, "hold the turn")
        screen.key(:ctrl_c)
        open_tasks(screen)
        assert_listed(screen)
        close_tasks(screen)

        refute(server.requests.any? { |request| request.body.match?(/Template tasks|Steps of tasks/) },
               "a template or a skill took the place of /tasks")
      ensure
        release(project, "release-held")
      end
    end
  end

  # ledger: REQ-JOB-2 state_order
  # ledger: REQ-JOB-2 cost
  # ledger: REQ-JOB-2 observability
  # allium:protected-task-inspector
  def test_details_follow_output_without_losing_search_or_scroll_position
    ScreenFolder.make do |base|
      home, project = folders(base)
      command = ": job-long #{SECRET}; " \
                "i=1; while [ $i -le 3000 ]; do printf 'row-%05d\\n' $i; i=$((i+1)); done; " \
                "#{gate("go-1")}; printf 'late-%s\\nneed' one; " \
                "#{gate("go-2")}; printf 'le-across\\nwide-\\355\\225'; " \
                "#{gate("go-3")}; printf '\\234-end\\n'; " \
                "#{gate("go-4")}; printf 'tail-%s\\n' row; " \
                "#{gate("go-5")}; exit $((1+2))"
      work = [background("call_1", held("job-first", "release-first")), background("call_2", command)]

      with_screen(script(work), env: { "ANTHROPIC_API_KEY" => SECRET }, home: home, project: project,
                                rows: 40, cols: 120) do |screen, server|
        ready(screen)
        ask(screen, "start the work")
        allow_until(screen, "the background commands were not handed back", %w[job-first job-long]) do
          screen.text.include?("launched-ok")
        end
        assert_task_numbers(server, 2)
        refute_includes screen.output, SECRET

        open_tasks(screen)
        select_row(screen, "job-long")
        screen.key(:enter)
        screen.wait_for("row-03000", "the details follow the output to its end")
        detail = window(screen)
        refute_includes detail, SECRET
        assert_match(/: job-long/, detail)
        assert_match(/(?:cwd|folder|directory|dir)\b.*project/i, detail)
        assert_match(/start\w*\W.*\d{1,2}:\d\d/i, detail)

        before = screen.output.bytesize
        release(project, "go-1")
        screen.wait_for("late-one")
        appended = screen.output.byteslice(before..).scrub
        refute_includes appended, "row-00001", "one new line drew the whole log again"
        assert_operator appended.bytesize, :<, 24_000, "one new line cost as much as the whole log"

        screen.type(PAGE_UP)
        screen.wait_gone("late-one")
        kept = window(screen)[/row-\d{5}/]
        release(project, "go-2")
        wait_written(screen, server, 2, "le-across")
        assert_includes window(screen), kept, "new output moved the place that was scrolled to"

        screen.type("/")
        screen.type("needle-across")
        screen.wait_until("a match split between two chunks is found") do
          window(screen).scan("needle-across").size >= 2
        end
        release(project, "go-3")
        wait_written(screen, server, 2, "-end")
        screen.resize(100, 30)
        screen.wait_until("the search and its match stay after a resize") do
          window(screen).scan("needle-across").size >= 2
        end

        back_to_list(screen)
        assert_match(/job-long/, selected_row(screen), "Esc did not go back to the row that was open")
        screen.key(:enter)
        screen.wait_for(/wide-한 ?-end/, "a wide character split between two chunks")
        release(project, "go-4")
        screen.wait_for("tail-row")
        release(project, "go-5")
        screen.wait_for(/exit\w*(?: code)?\W+3\b|code\W+3\b/i, "the exit code of the finished command")
        assert_match(/fail|exit|complet/i, window(screen))
        back_to_list(screen)
        assert_match(/job-long/, selected_row(screen))
      ensure
        release(project, *%w[release-first go-1 go-2 go-3 go-4 go-5])
      end
    end
  end

  # ledger: REQ-JOB-2 state_order
  # ledger: REQ-JOB-2 trust_boundary
  # ledger: REQ-JOB-2 observability
  # allium:protected-task-inspector
  def test_stopping_a_selected_task_survives_reordering_and_spares_its_neighbor
    ScreenFolder.make do |base|
      home, project = folders(base)
      work = [
        background("call_1", held("job-target", "release-target")),
        background("call_2", held("job-ending", "release-ending")),
        background("call_3", held("job-spared", "release-spared")),
        ["call_4", "timer", { seconds: 600, task: "timer-dropped" }],
        ["call_5", "timer", { seconds: 600, task: "timer-kept" }]
      ]
      later = [background("call_6", held("job-later", "release-later"))]
      replies = script(work, "start the later work" => later)

      with_screen(replies, home: home, project: project, rows: 50, cols: 120) do |screen, server|
        ready(screen)
        ask(screen, "start the work")
        allow_until(screen, "the background calls were not answered",
                    %w[job-target job-ending job-spared timer-dropped timer-kept]) do
          screen.text.include?("launched-ok")
        end
        assert_task_numbers(server, 3)
        target, ending, spared = %w[job-target job-ending job-spared].map do |name|
          command_started(File.join(project, "#{name}.pid"))
        end

        open_tasks(screen)
        select_row(screen, "job-target")
        release(project, "release-ending")
        screen.wait_until("the other command moves to the finished ones") do
          group_of(screen, "job-ending") == "completed"
        end
        refute group_alive?(ending)
        assert_match(/job-target/, selected_row(screen), "a row that moved took the selection with it")
        screen.type("x")
        screen.wait_until("the selected command is stopped") { !group_alive?(target) }
        screen.wait_until("the stopped command stays listed with its reason") do
          window(screen).match?(/job-target.*(?:cancel|stopp)/i) ||
            window(screen).match?(/(?:cancel|stopp)\w*.*job-target/i)
        end
        assert_equal "completed", group_of(screen, "job-target")
        assert group_alive?(spared), "stopping one command stopped its neighbor"

        select_row(screen, "timer-dropped")
        screen.type("x")
        screen.wait_until("the selected timer is cancelled") { group_of(screen, "timer-dropped") == "completed" }
        assert_equal "waiting", group_of(screen, "timer-kept")
        close_tasks(screen)
        assert group_alive?(spared), "Esc stopped a command"

        ask(screen, "/new")
        screen.wait_gone("launched-ok")
        ask(screen, "start the later work")
        allow_until(screen, "the later command was not answered", %w[job-later]) do
          screen.text.include?("launched-ok")
        end
        later_job = command_started(File.join(project, "job-later.pid"))
        earlier = group_alive?(spared)
        open_tasks(screen)
        select_row(screen, "job-later")
        screen.type("x")
        screen.wait_until("the command of the new session is stopped") { !group_alive?(later_job) }
        assert_equal earlier, group_alive?(spared), "a stop in the new session reached the earlier one"
        close_tasks(screen)
      ensure
        release(project, *%w[release-target release-ending release-spared release-later])
      end
    end
  end

  # ledger: REQ-JOB-2 dependency_failure
  # ledger: REQ-JOB-2 trust_boundary
  # allium:protected-task-inspector
  def test_unreadable_or_replaced_logs_cannot_inject_terminal_content
    ScreenFolder.make do |base|
      home, project = folders(base)
      foreign = File.join(base, "foreign")
      File.write(foreign, "FOREIGN-CONTENT-7f3a\n")
      File.write(File.join(project, "secret.txt"), "#{SECRET}\n")
      hostile = ": job-hostile; printf '\\033]0;PWNED-TITLE\\007\\033]52;c;UFdORUQ=\\007\\033[2J'; " \
                "printf 'shown-%s\\n' text; cat secret.txt; #{gate("release-hostile")}"
      names = %w[job-gone job-swapped job-locked]
      work = names.each_with_index.map { |name, at| background("call_#{at + 1}", held(name, "release-#{name}")) }
      work << background("call_4", hostile)

      with_screen(script(work), env: { "ANTHROPIC_API_KEY" => SECRET }, home: home, project: project,
                                rows: 40, cols: 120) do |screen, server|
        ready(screen)
        ask(screen, "start the work")
        allow_until(screen, "the background commands were not handed back", [*names, "job-hostile"]) do
          screen.text.include?("launched-ok")
        end
        gone, swapped, locked = (1..3).map { |number| output_path(server, number) }
        names.each { |name| command_started(File.join(project, "#{name}.pid")) }
        File.delete(gone)
        File.delete(swapped)
        File.symlink(foreign, swapped)
        File.chmod(0o000, locked)

        open_tasks(screen)
        names.each do |name|
          select_row(screen, name)
          screen.key(:enter)
          screen.wait_until("#{name} says why its output cannot be shown") { window(screen).match?(LOG_ERROR) }
          search_for_foreign_content(screen) if name == "job-swapped"
          back_to_list(screen)
        end

        select_row(screen, "job-hostile")
        screen.key(:enter)
        screen.wait_for("shown-text", "another task stays readable")
        screen.type("/")
        screen.type("sk-tlr-")
        screen.wait_for("sk-tlr-")
        refute_includes screen.text, SECRET
        back_to_list(screen)
        close_tasks(screen)

        refute_includes screen.output, "FOREIGN-CONTENT-7f3a"
        refute_includes screen.output, "\e]0;PWNED-TITLE"
        refute_includes screen.output, "\e]52;c;UFdORUQ="
        refute_includes screen.output, SECRET
      ensure
        release(project, "release-hostile", *names.map { |name| "release-#{name}" })
      end
    end
  end

  private

  def search_for_foreign_content(screen)
    screen.type("/")
    screen.type("FOREIGN")
    screen.wait_for("FOREIGN")
    refute_includes screen.text, "FOREIGN-CONTENT-7f3a"
  end

  def folders(base)
    %w[home project].map { |name| File.join(base, name).tap { |folder| FileUtils.mkdir_p(folder) } }
  end

  def lay(folder, path, content)
    target = File.join(folder, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.write(target, content)
  end

  # A shell wait for the file +name+, which gives up after half a minute.
  def gate(name) = "n=0; while [ ! -e #{name} ] && [ $n -lt 600 ]; do sleep 0.05; n=$((n+1)); done"

  def held(name, gate_name) = ": #{name}; echo $$ > #{name}.pid; #{gate(gate_name)}"

  def release(project, *names) = names.each { |name| FileUtils.touch(File.join(project, name)) }

  def background(id, command) = [id, "bash", { command: command, background: true }]

  # A model that makes the +work+ calls when asked for the work, holds a turn
  # open when told to, and otherwise answers with words.
  def script(work, others = {})
    grant_calls(*work, *others.values.flatten(1))
    asked = { "start the work" => work, **others }
    made = []
    lambda do |request|
      said = request.last_said.to_s
      next FakeLLM.reply(FakeLLM.text_events("busy-answer"), finish: :hang) if said == "hold the turn"

      calls_for = asked[said]
      next says("launched-ok") if calls_for.nil? || made.include?(said)

      made << said
      calls(*calls_for)
    end
  end

  # The exact grants in this temporary project must be sufficient.
  def allow_until(screen, message, expected)
    screen.wait_until(message) do
      flunk "unexpected question for #{expected.inspect}: #{screen.text}" if window_rows(screen)

      yield
    end
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # The rows of the window on top, or the whole screen when it has no frame.
  def window(screen)
    lines = screen.lines
    top = lines.index { |line| line.include?("╭─ Task #") } ||
          lines.index { |line| line.include?("╭─ Tasks ") }
    return "" unless top

    left = lines.fetch(top).index("╭")
    right = lines.fetch(top).index("╮")
    return "" unless left && right

    lines.drop(top).take_while { |line| line[left] != "╰" }.map { |line| line[left..right] }.join("\n")
  end

  def selected_row(screen) = window(screen).lines.grep(/\A[\s│┃|]*→ /).last.to_s

  # The heading that the row naming +name+ stands under.
  def group_of(screen, name)
    rows = window(screen).lines(chomp: true)
    at = rows.index { |row| row.include?(name) } or return
    rows.first(at).reverse.filter_map { |row| row.sub(/[\s│┃|]+\z/, "")[HEADING, 1]&.downcase }.first
  end

  def open_tasks(screen)
    ask(screen, "/tasks")
    screen.wait_until("/tasks opens its window") { window(screen).include?("Esc close") }
  end

  def close_tasks(screen)
    screen.key(:esc)
    screen.wait_gone("╭─ Tasks ")
  end

  # Leaves the search and the details of a task, to the list it was chosen from.
  def back_to_list(screen)
    if window(screen).include?("Find: ")
      screen.key(:esc)
      screen.wait_until("Esc closes the search") { !window(screen).include?("Find: ") }
    end
    screen.wait_for("╭─ Task #")
    screen.key(:esc)
    screen.wait_until("the list of tasks is back") do
      !screen.text.include?("╭─ Task #") && selected_row(screen).include?("job-")
    end
  end

  # Moves the selection to the row that names +name+, down the list and then up.
  def select_row(screen, name)
    screen.wait_until("#{name} is listed") { window(screen).include?(name) }
    ([DOWN] * 8 + [UP] * 8).each do |arrow|
      break if selected_row(screen).include?(name)

      before = selected_row(screen)
      sent = monotonic
      screen.type(arrow)
      screen.wait_until("the selection moves") { selected_row(screen) != before || monotonic - sent > 0.5 }
    end
    assert_includes selected_row(screen), name
  end

  def assert_listed(screen)
    { "job-held" => "running", "water-the-plants" => "waiting",
      "job-okay" => "completed", "job-broke" => "completed" }.each do |name, group|
      screen.wait_until("#{name} is listed under #{group}") { group_of(screen, name) == group }
      assert_match ELAPSED, window(screen).lines.grep(/#{name}/).first
    end
  end

  def strings(value)
    case value
    when String then [value]
    when Array then value.flat_map { |entry| strings(entry) }
    when Hash then value.values.flat_map { |entry| strings(entry) }
    else []
    end
  end

  # What the model was told about background task +number+.
  def told(server, number)
    server.requests.flat_map { |request| strings(request.json) }.find { |text| text.match?(/Task ##{number}\b/) }
  end

  def assert_task_numbers(server, count)
    (1..count).each { |number| assert told(server, number), "the model was not told of Task ##{number}" }
  end

  def output_path(server, number)
    text = told(server, number)
    assert text, "the model was not told of Task ##{number}"
    path = text.scan(%r{/[^\s"'`)\]]+}).map { |found| found.delete_suffix(".") }.find { |found| File.file?(found) }
    assert path, "Task ##{number} was handed back without its output file: #{text}"
    path
  end

  # Waits until the output file of task +number+ holds +text+.
  def wait_written(screen, server, number, text)
    path = output_path(server, number)
    screen.wait_until("the command wrote #{text}") { File.binread(path).include?(text) }
  end
end
