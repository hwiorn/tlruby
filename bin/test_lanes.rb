# frozen_string_literal: true

require "etc"
require "prism"

# What bin/test knows of the test files that take long: in which order to start
# them, which of their tests judge no time, and in how many processes those run.
# And what bin/check nested knows of them all: which start the real program or a
# screen, and so run apart from the unit tests.
module TestLanes
  ROOT = File.dirname(__dir__)

  # The names by which a test starts the real program, a pseudo terminal, or a
  # screen on one: its own calls and the helpers of test/support that do. A
  # server stood in for a provider (FakeLLM.run) is not one.
  STARTS_THE_PROGRAM = %r{
    \b(?:PTYScreen\.run | PTY\.(?:spawn|open) | TUISession | HeldScreen | SessionFiles | SavedSessions |
         ACPApp | NpmPackage\.(?:run|command) | FakeLLM(?:::EXE|\.tlruby))\b |
    exe/tlruby
  }x

  # Each file's number is how many processes share its tests that judge no time,
  # beside the one for those that do. Nil keeps the file whole, among the tests
  # that judge time: too little of it could run beside others to pay for another
  # process.
  #
  # The longest files, longest first, so that none of them starts last. The first
  # three are that long under the runtime check only.
  LONGEST = {
    "test/tui/scrollback_rebuild_test.rb" => 8,
    "test/tui/tool_output_rebuild_test.rb" => 2,
    "test/tui/to_bottom_test.rb" => 2,
    "test/durability_test.rb" => nil,
    "test/e2e/tui_test.rb" => 4,
    "test/tui/app_test.rb" => 2,
    "test/e2e/print_mode_test.rb" => 2,
    "test/summary_limit_test.rb" => 2,
    "test/error_log_test.rb" => nil,
    "test/acp_test.rb" => 1
  }.freeze

  # The files that judge processor time, longest first. A time counted on a busy
  # processor comes out longer, so they start after all the others, when the
  # typechecks that run beside the first of those have ended.
  MEASURING = {
    "test/npm_package_test.rb" => 2,
    "test/tui/scrollback_test.rb" => nil,
    "test/tui/effects_test.rb" => nil,
    "test/tui/paste_test.rb" => nil,
    "test/tui/logo_test.rb" => nil,
    "test/tui/fuzzy_test.rb" => nil,
    "test/tui/unwrap_test.rb" => 1,
    "test/tui/session_details_test.rb" => 1,
    "test/tui/skills_window_test.rb" => nil,
    "test/skills_test.rb" => nil,
    "test/tui/commands_test.rb" => nil,
    "test/tui/mouse_test.rb" => nil,
    "test/tui/editor_test.rb" => nil,
    "test/tui/pickers_test.rb" => nil,
    "test/instructions_test.rb" => nil,
    "test/pi_import_test.rb" => nil,
    "test/tui/theme_test.rb" => nil,
    "test/tui/popup_test.rb" => nil,
    "test/todo_test.rb" => nil,
    "test/compaction_test.rb" => 1
  }.freeze

  SHARES = LONGEST.merge(MEASURING).freeze

  # How many files run at once, [of those that judge a time, of those that do
  # not], on a machine of +cores+. With few, more at once only makes each wait
  # longer, until a screen test gives up.
  def self.widths(cores = Etc.nprocessors) = cores < 8 ? [2, cores.clamp(2, 4)] : [3, 8]

  # What a test may call without a receiver and still be known to judge no time:
  # checks of what something is, and helpers that only prepare, wait or look.
  # Anything else that is not a method of the test's own file counts as judging.
  NO_TIME = %i[
    assert assert_empty assert_equal assert_includes assert_instance_of assert_kind_of assert_match assert_nil
    assert_path_exists assert_predicate assert_raises assert_same refute refute_empty refute_equal refute_includes
    refute_instance_of refute_kind_of refute_match refute_nil refute_path_exists refute_predicate flunk pass

    __dir__ catch format lambda loop patient puts raise require sleep Array Async Float Integer Sync capture_subprocess_io

    answered ask calls command_started entry environment finish group_alive? header input_shows left long_answer
    png quit ready records said saved_session says session_files session_folder spoken_by tlruby tool_results
    with_clipboard with_moving_terminal with_screen with_stilled_terminal with_system_command write_session
  ].freeze

  # A wait may be given this long and longer without that being a limit the test
  # judges: it is what every wait on the screen gets.
  USUAL_WAIT = 8

  class << self
    # Whether the test file +path+, within the project, starts the real program
    # or a screen: all of test/e2e does, and a file that names one of the ways.
    def screen?(path, root: ROOT)
      path.start_with?("test/e2e/") || File.read(File.join(root, path)).match?(STARTS_THE_PROGRAM)
    end

    # The test files +paths+, each in one part: {units: [...], screens: [...]}.
    def parts(paths, root: ROOT)
      screens, units = paths.partition { |path| screen?(path, root: root) }
      { units: units, screens: screens }
    end

    # Where +file+, a path within the project, stands in the queue: the longest
    # first, the files nothing is said of next, and those that measure last.
    def place(file)
      longest = LONGEST.keys.index(file)
      return [0, longest] if longest

      measuring = MEASURING.keys.index(file)
      measuring ? [2, measuring] : [1, 0]
    end

    # "Class#test_name" of each test of +path+ that is known to judge no time.
    def untimed(path)
      found = methods_of(Prism.parse_file(path).value)
      own = found.group_by { |_, method| method.name }
      found.filter_map do |type, method|
        "#{type}##{method.name}" if method.name.start_with?("test_") && !judges?(method, own)
      end
    end

    private

    # Each method of the file with the name of the class or module it stands in.
    def methods_of(node, type = nil, found = [])
      case node
      when Prism::ClassNode, Prism::ModuleNode then type = node.constant_path.slice
      when Prism::DefNode then found << [type, node]
      end
      node.compact_child_nodes.each { |child| methods_of(child, type, found) }
      found
    end

    # Whether +method+, or a method of the file it calls, may judge a time.
    def judges?(method, own)
      seen = { method.name => true }
      queue = [method]
      while (body = queue.shift)
        each_node(body) do |node|
          return true if node.is_a?(Prism::ConstantReadNode) && node.name == :Timing
          next unless node.is_a?(Prism::CallNode)
          return true if reads_clock?(node) || limits_a_wait?(node) || compares_in_check?(node)
          next if node.receiver

          helpers = own[node.name]
          return true unless helpers || NO_TIME.include?(node.name)

          queue.concat(helpers.map(&:last)) if helpers && !seen.key?(node.name)
          seen[node.name] = true
        end
      end
      false
    end

    def each_node(node, &block)
      yield node
      node.compact_child_nodes.each { |child| each_node(child, &block) }
    end

    def reads_clock?(call) = call.name == :clock_gettime

    def limits_a_wait?(call)
      pairs = call.arguments&.arguments.to_a.grep(Prism::KeywordHashNode).flat_map(&:elements)
      limit = pairs.grep(Prism::AssocNode).find { |pair| pair.key.slice == "within:" }
      return false unless limit

      value = limit.value
      !((value.is_a?(Prism::IntegerNode) || value.is_a?(Prism::FloatNode)) && value.value >= USUAL_WAIT)
    end

    def compares_in_check?(call)
      return false unless call.receiver.nil? && call.name.start_with?("assert", "refute") && call.arguments

      found = false
      each_node(call.arguments) do |node|
        found ||= node.is_a?(Prism::CallNode) && %i[< <= > >= between?].include?(node.name)
      end
      found
    end
  end
end
