# frozen_string_literal: true

# Cases ported from Pi's grep, find and ls tests (packages/coding-agent/test/
# tools.test.ts and suite/regressions at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc.
#
# Every case runs twice: once with rg and fd, once with the Ruby search that
# stands in for them.

require "test_helper"
require "json"
require "rbconfig"
require "support/tool_pipeline"
require "tlruby/tools/grep"
require "tlruby/tools/find"
require "tlruby/tools/ls"

module SearchCases
  include ToolPipeline

  ROOT = File.dirname(__dir__, 2)

  # One tree with each kind of thing a search has to get right.
  FIXTURE = {
    ".gitignore" => "# build products\n*.log\n!keep.log\nbuild/\n/root_only.txt\ndocs/**/draft.txt\n\ncache[0-9].txt\n",
    ".git/info/exclude" => "excluded.txt\n",
    "a.txt" => "alpha\nneedle one\nbeta\n",
    "src/b.rb" => "needle two\n",
    "src/deep/c.rb" => "x\nNeedle three\n",
    ".hidden/d.txt" => "needle hidden\n",
    "skip.log" => "needle log\n",
    "keep.log" => "needle kept\n",
    "build/out.txt" => "needle built\n",
    "root_only.txt" => "needle root\n",
    "src/root_only.txt" => "needle sub-root\n",
    "docs/a/b/draft.txt" => "needle draft\n",
    "docs/a/notes.txt" => "needle notes\n",
    "src/.gitignore" => "secret.txt\n!*.log\n",
    "src/secret.txt" => "needle secret\n",
    "src/trace.log" => "needle trace\n",
    "cache1.txt" => "needle cache\n",
    "excluded.txt" => "needle excluded\n",
    "crlf.txt" => "one\r\nneedle four\r\n",
    "binary.bin" => "\0needle\n"
  }.freeze

  MATCHES = [
    ".hidden/d.txt:1: needle hidden", "a.txt:2: needle one", "crlf.txt:2: needle four",
    "docs/a/notes.txt:1: needle notes", "keep.log:1: needle kept", "src/b.rb:1: needle two",
    "src/root_only.txt:1: needle sub-root", "src/trace.log:1: needle trace"
  ].freeze

  def setup
    @dir = Dir.mktmpdir("tlruby-search")
    @tree = tree("tree", FIXTURE)
    File.symlink("../docs", File.join(@tree, "src/linked"))
    File.symlink("a.txt", File.join(@tree, "linked.txt"))
  end

  def teardown
    FileUtils.chmod_R(0o700, @dir)
    FileUtils.remove_entry(@dir)
  end

  def tree(name, files)
    root = File.join(@dir, name)
    FileUtils.mkdir_p(root)
    files.each do |path, content|
      target = File.join(root, path)
      FileUtils.mkdir_p(File.dirname(target))
      File.binwrite(target, content)
    end
    root
  end

  def tools(cwd)
    TLRuby::Tools::Pipeline.new(Registry.new([TLRuby::Tools::Grep.new(cwd: cwd, rg: rg),
                                              TLRuby::Tools::Find.new(cwd: cwd, fd: fd),
                                              TLRuby::Tools::Ls.new(cwd: cwd)]))
  end

  def run_tool(name, arguments, cwd: @tree, signal: nil) = call_tool(tools(cwd), name, arguments, signal: signal)

  def grep(pattern, cwd: @tree, **options)
    run_tool("grep", { "pattern" => pattern }.merge(options.transform_keys(&:to_s)), cwd: cwd)
  end

  def find(pattern, cwd: @tree, **options)
    run_tool("find", { "pattern" => pattern }.merge(options.transform_keys(&:to_s)), cwd: cwd)
  end

  def ls(cwd: @tree, **options) = run_tool("ls", options.transform_keys(&:to_s), cwd: cwd)

  # The lines of a result without its notice, in an order that does not depend
  # on which file was searched first.
  def listed(result)
    refute result.is_error, text_of(result)
    text_of(result).split("\n\n[").first.split("\n").sort
  end

  def found(pattern, **options)
    result = find(pattern, **options)
    text_of(result) == "No files found matching pattern" ? [] : listed(result)
  end

  def test_grep_searches_what_git_would_not_ignore
    assert_equal MATCHES, listed(grep("needle"))
  end

  def test_find_lists_what_git_would_not_ignore
    assert_equal [".hidden/d.txt", "a.txt", "crlf.txt", "docs/a/notes.txt", "linked.txt", "src/root_only.txt"],
                 found("*.txt")
    assert_equal ["binary.bin", "docs/a/b/", "src/b.rb", "src/deep/c.rb"], found("*b*")
  end

  def test_outside_a_repository_only_find_reads_gitignore_as_in_pi
    plain = tree("plain", ".gitignore" => "*.log\n", "a.log" => "needle\n", "b.txt" => "needle\n",
                          "sub/c.log" => "needle\n")

    assert_equal ["a.log:1: needle", "b.txt:1: needle", "sub/c.log:1: needle"], listed(grep("needle", cwd: plain))
    assert_equal ["b.txt"], found("*.[lt]*", cwd: plain)
  end

  def test_grep_shows_the_name_of_a_single_file
    result = grep("one", path: "a.txt")

    assert_equal "a.txt:2: needle one", text_of(result)
    assert_equal "b.rb:1: needle two", text_of(grep("needle", path: File.join(@tree, "src/b.rb")))
  end

  def test_grep_paths_are_relative_to_the_searched_directory
    assert_equal ["b.rb:1: needle two"], listed(grep("two", path: "src"))
  end

  def test_grep_can_ignore_case_and_take_the_pattern_literally
    assert_equal ["src/deep/c.rb:2: Needle three"], listed(grep("needle three", ignoreCase: true))
    root = tree("literal", "a.txt" => "a.c\nabc\n(x\n")

    assert_equal ["a.txt:1: a.c", "a.txt:2: abc"], listed(grep("a.c", cwd: root))
    assert_equal ["a.txt:1: a.c"], listed(grep("a.c", cwd: root, literal: true))
    assert_equal ["a.txt:3: (x"], listed(grep("(x", cwd: root, literal: true))
  end

  # Lines are found where they stand in a file, whatever is looked at first.
  def test_grep_finds_lines_at_the_edges_of_lines_and_files
    root = tree("edges", "one.txt" => "alpha\nmid\nomega", "two.txt" => "\uFEFFalpha beta\nends here\n",
                         "ko.txt" => "첫째 줄\n바늘 하나\n", "empty.txt" => "")
    first = ["one.txt:1: alpha", "two.txt:1: alpha beta"]
    {
      "^alpha" => first, "al.*a$" => first, "omega$" => ["one.txt:3: omega"],
      "here$|^mid" => ["one.txt:2: mid", "two.txt:2: ends here"], "바늘 하나" => ["ko.txt:2: 바늘 하나"],
      "alpha\\.|a\\ b" => ["two.txt:1: alpha beta"], "alph." => first
    }.each { |pattern, expected| assert_equal expected, listed(grep(pattern, cwd: root)), pattern }
    assert_equal first, listed(grep("ALPHA", cwd: root, ignoreCase: true))
    assert_equal "No matches found", text_of(grep("nothing_here", cwd: root))
  end

  def test_grep_adds_context_and_stops_at_the_limit
    root = tree("context", "context.txt" => "before\nmatch one\nafter\nmiddle\nmatch two\nafter two")
    result = grep("match", cwd: root, limit: 1, context: 1)

    assert_equal "context.txt-1- before\ncontext.txt:2: match one\ncontext.txt-3- after\n\n" \
                 "[1 matches limit reached. Use limit=2 for more, or refine pattern]", text_of(result)
    assert_equal({ matchLimitReached: 1 }, result.details)
  end

  def test_grep_prints_overlapping_context_once
    root = tree("overlap", "o.txt" => "match a\nmatch b\nc\nd\nmatch e\n")

    assert_equal "o.txt:1: match a\no.txt:2: match b\no.txt-3- c\no.txt-4- d\no.txt:5: match e",
                 text_of(grep("match", cwd: root, context: 2))
    assert_equal "o.txt:1: match a\no.txt-2- match b\no.txt-3- c\n\n" \
                 "[1 matches limit reached. Use limit=2 for more, or refine pattern]",
                 text_of(grep("match", cwd: root, limit: 1, context: 2))
  end

  def test_grep_keeps_a_lone_carriage_return_and_strips_crlf
    root = tree("cr", "lone-cr.txt" => "before\rprogress\nneedle\nafter", "mixed-cr.txt" => "one\rtwo found\r\n")

    assert_equal "lone-cr.txt-1- before\rprogress\nlone-cr.txt:2: needle\nlone-cr.txt-3- after",
                 text_of(grep("needle", cwd: root, context: 1))
    assert_equal "mixed-cr.txt:1: one\rtwo found", text_of(grep("found", cwd: root))
  end

  def test_grep_reads_utf16_files_that_start_with_a_byte_order_mark
    root = tree("utf16", "utf16.txt" => "\uFEFFfirst\nneedle 中文\n".encode("UTF-16LE").b)

    assert_equal "utf16.txt-1- first\nutf16.txt:2: needle 中文", text_of(grep("needle", cwd: root, context: 1))
  end

  def test_grep_cuts_long_lines_and_says_so
    root = tree("long", "long.txt" => "needle#{"x" * 600}\n")
    result = grep("needle", cwd: root)

    assert_equal "long.txt:1: needle#{"x" * 494}... [truncated]\n\n" \
                 "[Some lines truncated to 500 chars. Use read tool to see full lines]", text_of(result)
    assert_equal({ linesTruncated: true }, result.details)
  end

  def test_grep_stops_at_50_kilobytes_and_counts_the_rest
    root = tree("bytes", "big.txt" => "#{"needle #{"y" * 400}\n" * 150}")
    result = grep("needle", cwd: root, limit: 200)

    assert text_of(result).end_with?("\n\n[50.0KB limit reached]")
    assert_equal 150, result.details.fetch(:truncation).fetch(:totalLines)
    assert_operator text_of(result).bytesize, :<, 52_000
  end

  def test_says_when_nothing_is_found
    assert_equal ["No matches found", false, {}], grep("zebra").then { [text_of(_1), _1.is_error, _1.details] }
    assert_equal "No files found matching pattern", text_of(find("*.zebra"))
  end

  def test_an_empty_directory_gives_empty_results
    empty = tree("empty", {})

    assert_equal "No matches found", text_of(grep("needle", cwd: empty))
    assert_equal "No files found matching pattern", text_of(find("*", cwd: empty))
    assert_equal "(empty directory)", text_of(ls(cwd: empty))
  end

  def test_reports_an_invalid_pattern
    result = grep("(unclosed")

    assert result.is_error
    assert_match(/regex parse error/, text_of(result))
    result = find("[")
    assert result.is_error
    assert_match(/error parsing glob/, text_of(result))
    result = grep("needle", glob: "[")
    assert result.is_error
    assert_match(/error parsing glob/, text_of(result))
  end

  def test_keeps_results_up_to_the_limit
    root = tree("limit", "a.txt" => "n\n", "b.txt" => "n\n", "c.txt" => "n\n")

    assert_equal 2, listed(grep("n", cwd: root, limit: 2)).size
    assert_equal 2, listed(find("*.txt", cwd: root, limit: 2)).size
    assert_equal ["a.txt", "b.txt"], listed(ls(cwd: root, limit: 2))
    [0, -5, 0.5, 1.9].each do |limit|
      assert_equal "a.txt\n\n[1 entries limit reached. Use limit=2 for more]", text_of(ls(cwd: root, limit: limit))
      assert_equal 1, listed(find("*.txt", cwd: root, limit: limit)).size
    end
  end

  def test_says_when_a_limit_was_reached
    root = tree("notice", "a.txt" => "n\n", "b.txt" => "n\n", "c.txt" => "n\n")

    assert_match(/\n\n\[2 matches limit reached\. Use limit=4 for more, or refine pattern\]\z/,
                 text_of(grep("n", cwd: root, limit: 2)))
    result = find("*.txt", cwd: root, limit: 2)
    assert_match(/\n\n\[2 results limit reached\. Use limit=4 for more, or refine pattern\]\z/, text_of(result))
    assert_equal({ resultLimitReached: 2 }, result.details)
    result = ls(cwd: root, limit: 2)
    assert_equal "a.txt\nb.txt\n\n[2 entries limit reached. Use limit=4 for more]", text_of(result)
    assert_equal({ entryLimitReached: 2 }, result.details)
    [grep("n", cwd: root, limit: 3), find("*.txt", cwd: root, limit: 3), ls(cwd: root, limit: 3)].each do |exact|
      refute_match(/limit reached/, text_of(exact))
      assert_empty exact.details
    end
  end

  def test_find_and_ls_stop_at_50_kilobytes
    root = tree("names", (1..300).to_h { |i| [format("%03d-%s", i, "n" * 200), ""] })
    [find("*", cwd: root), ls(cwd: root)].each do |result|
      assert text_of(result).end_with?("\n\n[50.0KB limit reached]"), text_of(result)[-100..]
      assert_equal 300, result.details.fetch(:truncation).fetch(:totalLines)
      assert_operator text_of(result).bytesize, :<, 52_000
    end
  end

  def test_a_pattern_starting_with_a_hyphen_is_data
    root = tree("hyphen", "-dash.txt" => "-e needle\n--pre=rm\n")

    assert_equal ["-dash.txt:1: -e needle"], listed(grep("-e needle", cwd: root))
    assert_equal ["-dash.txt:2: --pre=rm"], listed(grep("--pre=rm", cwd: root))
    assert_equal "No matches found", text_of(grep("--files", cwd: root))
    assert_equal "-dash.txt:1: -e needle", text_of(grep("-e", cwd: root, path: "-dash.txt"))
    assert_equal ["-dash.txt"], found("-d*", cwd: root)
    assert_equal "No files found matching pattern", text_of(find("--help", cwd: root))
  end

  def test_grep_ignores_the_users_ripgrep_config
    config = File.join(@dir, "ripgreprc")
    File.write(config, "--max-count=0\n")
    previous = ENV.fetch("RIPGREP_CONFIG_PATH", nil)
    ENV["RIPGREP_CONFIG_PATH"] = config

    assert_equal ["a.txt:2: needle one"], listed(grep("one", path: "a.txt"))
  ensure
    ENV["RIPGREP_CONFIG_PATH"] = previous
  end

  def test_ls_sorts_without_regard_to_case_and_marks_directories
    root = tree("ls", ".hidden-file" => "", "Beta.txt" => "", "alpha.txt" => "", ".hidden-dir/x" => "", "Gamma/x" => "")
    File.symlink("Gamma", File.join(root, "delta"))
    File.symlink("nowhere", File.join(root, "broken"))

    assert_equal ".hidden-dir/\n.hidden-file\nalpha.txt\nBeta.txt\ndelta/\nGamma/", text_of(ls(cwd: root))
    assert_equal "x", text_of(ls(cwd: root, path: "Gamma"))
  end

  def test_says_when_a_path_is_missing_or_not_a_directory
    missing = File.join(@tree, "nope")

    assert_equal "Path not found: #{missing}", text_of(grep("x", path: "nope"))
    assert_equal "Path not found: #{missing}", text_of(find("x", path: "nope"))
    assert_equal "Path not found: #{missing}", text_of(ls(path: "nope"))
    assert_equal "Not a directory: #{File.join(@tree, "a.txt")}", text_of(ls(path: "a.txt"))
  end

  def test_stops_when_cancelled
    %w[grep find ls].each do |name|
      result = run_tool(name, { "pattern" => "needle" }, signal: Flag.new(true))

      assert_equal ["Operation aborted", true], [text_of(result), result.is_error], name
    end
  end

  # Searches the tree in a process of its own, so the time is that of the tools
  # and not of the runtime type check some test runs turn on.
  def seconds_to_search(root)
    script = <<~RUBY
      require "json"
      require "tlruby/tools/grep"
      require "tlruby/tools/find"
      require "tlruby/tools/ls"
      root, rg, fd = ARGV.map { |argument| argument unless argument.empty? }
      tools = { "grep" => [TLRuby::Tools::Grep.new(cwd: root, rg: rg), { "pattern" => "needle" }],
                "find" => [TLRuby::Tools::Find.new(cwd: root, fd: fd), { "pattern" => "f50.txt", "limit" => 200 }],
                "ls" => [TLRuby::Tools::Ls.new(cwd: root), {}] }
      times = tools.to_h do |name, (tool, arguments)|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        tool.execute(arguments, signal: nil)
        [name, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
      end
      puts JSON.generate(times)
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", script, root, rg.to_s, fd.to_s)
    assert status.success?, output
    JSON.parse(output.lines.last)
  end

  def test_ten_thousand_files_take_at_most_two_seconds
    root = tree("many", {})
    100.times do |d|
      FileUtils.mkdir(File.join(root, "d#{d}"))
      100.times { |f| File.write(File.join(root, "d#{d}/f#{f}.txt"), "line one\nline two\n") }
    end
    File.write(File.join(root, "d50/f50.txt"), "the needle\n")
    times = seconds_to_search(root)

    assert_equal %w[grep find ls], times.keys
    times.each { |name, seconds| assert_time(seconds, :<=, 2.0, name) }
    assert_equal "d50/f50.txt:1: the needle", text_of(grep("needle", cwd: root))
    assert_equal 100, listed(find("f50.txt", cwd: root)).size
  end

  def test_describes_itself_as_pi_does
    grep, find, ls = [TLRuby::Tools::Grep.new(cwd: @tree, rg: rg), TLRuby::Tools::Find.new(cwd: @tree, fd: fd),
                      TLRuby::Tools::Ls.new(cwd: @tree)]

    assert_equal %w[grep find ls], [grep, find, ls].map(&:name)
    assert_equal "Search file contents for a pattern. Returns matching lines with file paths and line numbers. " \
                 "Respects .gitignore. Output is truncated to 100 matches or 50KB (whichever is hit first). " \
                 "Long lines are truncated to 500 chars.", grep.description
    assert_equal "Search for files by glob pattern. Returns matching file paths relative to the search directory. " \
                 "Respects .gitignore. Output is truncated to 1000 results or 50KB (whichever is hit first).",
                 find.description
    assert_equal "List directory contents. Returns entries sorted alphabetically, with '/' suffix for " \
                 "directories. Includes dotfiles. Output is truncated to 500 entries or 50KB (whichever is hit " \
                 "first).", ls.description
    assert_equal %w[pattern path glob ignoreCase literal context limit], grep.parameters.fetch("properties").keys
    assert_equal [["pattern"], ["pattern"], nil], [grep, find, ls].map { _1.parameters["required"] }
  end

  def test_a_nested_gitignore_covers_only_its_own_directory
    root = tree("nested", "a/.gitignore" => "ignored.txt\n", "a/ignored.txt" => "", "a/kept.txt" => "",
                          "b/ignored.txt" => "", "a/deep/.gitignore" => "secret.txt\n", "a/deep/secret.txt" => "",
                          "a/secret.txt" => "", "root.txt" => "")

    assert_equal ["a/kept.txt", "a/secret.txt", "b/ignored.txt", "root.txt"], found("**/*.txt", cwd: root)
  end

  PATTERN_TREE = %w[
    some/parent/child/file.ext some/parent/child/test.spec.ts src/a.spec.ts src/e.spec.ts src/nested/b.spec.ts
    src/A.ts src/b.ts pkg/src/d.ts lib/b.ts odd/a&(1).txt odd/*.ts odd/x.ts
  ].to_h { [_1, ""] }.freeze

  def test_find_matches_path_globs_against_the_searched_directory
    root = tree("globs", PATTERN_TREE)
    files = %w[some/parent/child/file.ext some/parent/child/test.spec.ts]
    {
      "some/parent/child/**" => files,
      "**/parent/child/*" => files,
      "src/**/*.spec.ts" => %w[src/a.spec.ts src/e.spec.ts src/nested/b.spec.ts],
      "src/*.spec.ts" => %w[src/a.spec.ts src/e.spec.ts],
      "./src/*.spec.ts" => %w[src/a.spec.ts src/e.spec.ts],
      "././*.ext" => %w[some/parent/child/file.ext],
      "*.spec.ts" => %w[some/parent/child/test.spec.ts src/a.spec.ts src/e.spec.ts src/nested/b.spec.ts],
      "{src,some}/**/[et]*.spec.ts" => %w[some/parent/child/test.spec.ts src/e.spec.ts],
      "src/[!ae]*.ts" => %w[src/b.ts],
      "a&(1).*" => %w[odd/a&(1).txt],
      "odd/\\*.ts" => %w[odd/*.ts],
      "**/src/?.ts" => %w[pkg/src/d.ts src/A.ts src/b.ts],
      "app/**/*.ts" => [],
      "#{root}/lib/*.ts" => %w[lib/b.ts],
      "src/a.ts" => %w[src/A.ts],
      "src/B.ts" => []
    }.each { |pattern, expected| assert_equal expected, found(pattern, cwd: root), pattern }
  end

  def test_find_takes_glob_characters_in_the_searched_path_literally
    root = tree("we[ir]d{1,2}*", "src/a.ts" => "")

    assert_equal ["src/a.ts"], found("src/*.ts", cwd: root)
    File.symlink(root, File.join(@dir, "alias"))
    assert_equal ["src/a.ts"], found("src/*.ts", path: File.join(@dir, "alias"))
    assert_equal ["a.ts:1: x"], listed(grep("x", cwd: tree("plain-a", "a.ts" => "x\n")))
  end

  def test_grep_filters_files_by_glob
    assert_equal ["src/b.rb:1: needle two"], listed(grep("needle", glob: "src/*.rb"))
    assert_equal ["src/b.rb:1: needle two"], listed(grep("needle", glob: "./src/*.rb"))
    assert_equal ["src/b.rb:1: needle two", "src/deep/c.rb:2: Needle three"],
                 listed(grep("needle", ignoreCase: true, glob: "*.rb"))
    assert_equal ["crlf.txt:2: needle four", "src/root_only.txt:1: needle sub-root"],
                 listed(grep("needle", glob: "{crlf,src/root_only}.txt"))
    assert_equal ["src/b.rb:1: needle two"], listed(grep("needle", glob: "!{*.txt,*.log}"))
    # A file the glob names is searched even though git ignores it.
    assert_equal ["keep.log:1: needle kept", "skip.log:1: needle log", "src/trace.log:1: needle trace"],
                 listed(grep("needle", glob: "*.log"))
  end
end

class SearchWithProgramsTest < Minitest::Test
  include SearchCases

  def rg = TLRuby::Tools::Search.program("rg")
  def fd = TLRuby::Tools::Search.program("fd", "fdfind")

  def test_rg_and_fd_are_the_ones_under_test
    assert File.executable?(rg.to_s), "rg is not installed"
    assert File.executable?(fd.to_s), "fd is not installed"
  end
end

class SearchInRubyTest < Minitest::Test
  include SearchCases

  def rg = nil
  def fd = nil

  # What tells a line's end apart from the file's is matched line by line, not
  # first against the whole file.
  def test_anchors_and_lookarounds_are_matched_against_each_line
    root = tree("per-line", "a.txt" => "one beta\nbeta two\nalpha beta\n")
    both = ["a.txt:2: beta two"]

    assert_equal both, listed(grep("\\Abeta", cwd: root))
    assert_equal both, listed(grep("(?<![a-z\\n ])beta", cwd: root))
    assert_equal ["a.txt:1: one beta", "a.txt:3: alpha beta"], listed(grep("beta(?!\\n| )", cwd: root))
    assert_equal ["a.txt:1: one beta", "a.txt:3: alpha beta"], listed(grep("beta\\z", cwd: root))
  end

  def test_searches_without_rg_and_fd
    script = <<~RUBY
      require "json"
      require "tlruby/tools/grep"
      require "tlruby/tools/find"
      grep = TLRuby::Tools::Grep.new(cwd: ARGV[0]).execute({ "pattern" => "needle" }, signal: nil)
      find = TLRuby::Tools::Find.new(cwd: ARGV[0]).execute({ "pattern" => "*.rb" }, signal: nil)
      puts JSON.generate([grep.content.first.text.split("\\n").sort, find.content.first.text.split("\\n").sort])
    RUBY
    empty = tree("no-programs", {})
    output, status = Open3.capture2e({ "PATH" => empty }, RbConfig.ruby, "-I", File.join(ROOT, "lib"),
                                     "-e", script, @tree)

    assert status.success?, output
    assert_equal [MATCHES, ["src/b.rb", "src/deep/c.rb"]], JSON.parse(output.lines.last)
  end
end
