# frozen_string_literal: true

require "test_helper"
require "digest"
require "json"
require "prism"
require "rbconfig"
require "rubygems/package"
require "yaml"
require "zlib"
require "support/installed_gem"
require "support/release_files"

# REQ-DOC-1: what an installed gem holds and says. The gem is built and then
# installed into a folder of its own, without its dependencies and without the
# network.
class ReleaseTest < Minitest::Test
  ROOT = File.dirname(__dir__)
  # What a comment says of a file that carries code or data of another project.
  MARK = /[Ss]ee NOTICE|[Aa]dapted from|A port of/
  PROJECTS = ["Pi", "ruby_llm", "acp-sdk", "ansi-regex"].freeze
  # A comment says whose code it is by name, or by the path in Pi's repository.
  SOURCE = %r{\b(?:#{PROJECTS.join("|")})\b|\bpackages/(?:ai|agent|schema|tui|coding-agent)\b}
  # Files that carry ported code, by the project NOTICE names for it.
  PORTED = {
    "Pi" => %w[agent/loop cli/args compaction/run folder_import llm/anthropic llm/limit llm/openai_completions
               llm/openai_responses llm/retry session/migrate session/store skills system_prompt tools/bash
               tools/edit tools/find tools/grep tools/ls tools/pipeline tools/read tools/write tui/editor
               tui/keybindings],
    "ruby_llm" => %w[llm/anthropic],
    "acp-sdk" => %w[acp/connection acp/stdio],
    "ansi-regex" => %w[shell_line]
  }.freeze

  # The folder of the installed gem, in a temporary folder that goes away after
  # the run.
  def self.temporary
    @temporary ||= Dir.mktmpdir("tlruby-release").tap { |folder| Minitest.after_run { FileUtils.rm_rf(folder) } }
  end

  def self.installed = @installed ||= InstalledGem.install(temporary)

  def installed = self.class.installed

  def packaged = InstalledGem.files(installed)

  def packaged_file(name)
    assert(packaged.include?(name), "the gem does not ship #{name}")
    File.read(File.join(installed, name), encoding: Encoding::UTF_8)
  end

  def comments(name) = packaged_file(name).scan(/^\s*#(.*)$/).flatten.map(&:strip).join(" ")

  # The comment a file starts with.
  def top(name)
    packaged_file(name)[/\A(?:#.*\n|\n)*/].scan(/^#(.*)$/).flatten.map(&:strip).join(" ")
  end

  def test_the_marks_stand_at_the_top_in_the_usual_form
    %w[tui/menus usage llm/prefix_guard folder_import].each do |name|
      said = top("lib/tlruby/#{name}.rb")

      assert_match(/\bPi\b|\bpackages\//, said, name)
      assert_match(/\bMIT License\b/, said, name)
      assert_includes said, "Copyright (c) 2026 Earendil Inc.", name
      assert_match(/See NOTICE/, said, name)
    end
  end

  # NOTICE names whom the licence files of the projects name, and no file names
  # anyone else.
  def test_every_copyright_a_file_names_is_one_notice_names
    notice = packaged_file("NOTICE")
    packaged.grep(%r{\Alib/.*\.rb\z}).each do |file|
      comments(file).scan(/Copyright \(c\)(?: [\d-]+)? [A-Z]\w+(?: [A-Z]\w+)*(?: Inc)?/).each do |holder|
        assert_includes notice, holder, "#{file} names a copyright that NOTICE does not"
      end
    end
  end

  def test_ships_the_required_notices
    notice = packaged_file("NOTICE")
    PROJECTS.each { |name| assert_includes notice, name, "NOTICE is missing #{name}" }
    ["Earendil Inc.", "Carmine Paolino", "Jake Bottrall", "Sindre Sorhus"].each do |holder|
      assert_includes notice, holder, "NOTICE is missing the copyright of #{holder}"
    end
    assert_includes notice, "lib/tlruby/models", "NOTICE is missing the model data made from Pi's"
    assert_includes packaged_file("LICENSE"), "MIT License"
  end

  def test_every_ported_file_in_the_gem_says_where_it_comes_from
    marked = packaged.grep(%r{\Alib/.*\.rb\z}).select { comments(_1).match?(MARK) }
    PORTED.each do |project, files|
      files.map { "lib/tlruby/#{_1}.rb" }.each do |file|
        assert_includes marked, file, "#{file} carries code of #{project} and has no mark"
        assert_includes comments(file), project, "#{file} does not name #{project}"
      end
    end
    marked.each do |file|
      assert_match(SOURCE, comments(file), "#{file} does not say which project")
      assert_match(/\bMIT\b/, comments(file), "#{file} does not say the licence")
    end
  end

  def test_ships_the_documents_and_no_file_of_the_work_on_tlruby
    pages = ["README.md", *Dir[File.join("docs", "guide", "*.md"), base: ROOT]]

    assert_operator pages.size, :>, 1, "there is no user guide"
    assert_empty pages - packaged, "these pages are not in the gem"
    assert_empty packaged.grep_v(%r{\A(?:LICENSE|NOTICE|README\.md|docs/guide/[\w-]+\.md|exe/|lib/|sig/)}),
                 "the gem ships files that are not the program or its documents"
    assert_empty packaged.grep(/_test\.rb\z|handoff|requirements|ledger|allium/)
  end

  def test_the_readme_says_before_the_first_run_when_tlruby_asks_and_what_stays_open
    readme = packaged_file("README.md")
    sections = readme.split(/^## /).drop(1).to_h { [_1.lines.first.strip, _1] }

    assert_includes sections.keys, "When tlruby asks"
    assert_operator sections.keys.index("When tlruby asks"), :<, sections.keys.index("First run"),
                    "the warning comes after the first run"
    said = sections.fetch("When tlruby asks").split.join(" ")
    ["without asking, such as reading and searching", "Before other changes and commands it asks",
     "Without a screen, a call that needs permission is refused",
     "can write only in the project folder where the system can enforce that",
     "does not limit what they read or their use of the network", "API keys included",
     "There is no undo"].each do |said_so|
      assert_includes said, said_so, "the README does not say: #{said_so}"
    end
  end

  def test_the_guide_says_what_acp_lacks
    page = packaged_file("docs/guide/editor-integration.md")
    limits = page.split(/^## /).find { _1.start_with?("Limits today") }

    assert limits, "the guide page on editors lists no limits"
    assert_includes page, "session/load"
    assert_includes page, "session/set_config_option"
    said = limits.split.join(" ")
    ["Permission questions go to the client", "cannot ask you a question",
     "No HTTP or SSE", "No images", "thinking level"].each do |limit|
      assert_includes said, limit, "the guide does not say this limit of ACP: #{limit}"
    end
  end

  def test_the_installed_command_answers_from_the_files_of_the_gem_alone
    # No bundle, and the guard against other machines.
    environment = InstalledGem.environment(self.class.temporary, NetworkGuard::OPTION)
    output, status = Open3.capture2e(environment, RbConfig.ruby, File.join(installed, "exe/tlruby"), "--version",
                                     chdir: installed, unsetenv_others: true)

    assert_predicate status, :success?, output
    assert_equal "tlruby #{ReleaseFiles::VERSION}\n", output
  end
end

# REQ-DIST-2: a pushed tag is tested, built and released on GitHub. The
# workflows are read as YAML, and the scripts of their steps are run here. Only
# GitHub itself has a stand-in.
class ReleaseWorkflowTest < Minitest::Test
  ROOT = ProjectCopy::ROOT
  VERSION = ReleaseFiles::VERSION
  TAG = "v#{VERSION}".freeze
  # The parts CI runs each as a job: the two of bin/check's nested, not nested itself.
  PARTS = %w[plain nested-units nested-screens types].freeze

  # A stand-in for gh: releases live in a file, and GH_FAIL breaks an upload or
  # the publishing, as a dropped connection would.
  GH = <<~'GH'
    require "json"
    state = ENV.fetch("GH_STATE")
    releases = File.exist?(state) ? JSON.parse(File.read(state)) : {}
    File.write("#{state}.log", "#{ARGV.join(" ")}\n", mode: "a")
    abort "unknown command" unless ARGV.shift == "release"
    verb, tag, *rest = ARGV
    release = releases[tag]
    case verb
    when "view"
      abort "release not found" unless release
      puts rest.include?("isDraft") ? release["draft"] : release["assets"]
    when "delete"
      abort "release not found" unless releases.delete(tag)
    when "create"
      abort "a release with the same tag already exists" if release
      made = { "draft" => false, "assets" => [] }
      until rest.empty?
        case (word = rest.shift)
        when "--draft" then made["draft"] = true
        when "--verify-tag" then next
        when "--title" then made["title"] = rest.shift
        when "--notes-file" then made["notes"] = File.read(rest.shift)
        else
          abort "no such file: #{word}" unless File.file?(word)
          made["assets"] << File.basename(word)
        end
      end
      releases[tag] = made
      if ENV["GH_FAIL"] == "upload"
        made["assets"] = made["assets"].first(1)
        File.write(state, JSON.generate(releases))
        abort "upload failed"
      end
    when "upload"
      abort "release not found" unless release
      abort "already there" if release["assets"].intersect?(rest.map { |file| File.basename(file) })
      release["assets"] += rest.map { |file| File.basename(file) }
    when "edit"
      abort "publishing failed" if ENV["GH_FAIL"] == "publish"
      release["draft"] = false if rest == ["--draft=false"]
    else
      abort "unknown command"
    end
    File.write(state, JSON.generate(releases))
  GH

  def path_of(name) = File.join(ROOT, ".github/workflows/#{name}.yml")

  def workflow(name)
    assert_path_exists path_of(name), "the #{name} workflow is missing"
    YAML.safe_load_file(path_of(name))
  end

  def text_of(name)
    workflow(name)
    File.read(path_of(name))
  end

  def jobs(name) = workflow(name).fetch("jobs")

  def every_job = %w[ci release].flat_map { |name| jobs(name).map { |id, job| ["#{name}/#{id}", job] } }

  def every_step = every_job.flat_map { |_, job| job.fetch("steps", []) }

  def triggers(name) = workflow(name).fetch("on")

  def needs(job) = Array(jobs("release").fetch(job)["needs"])

  # The script of the step called +title+ in the job +job+ of the release.
  def script(job, title)
    step = jobs("release").fetch(job).fetch("steps").find { |one| one["name"] == title }
    refute_nil step, "the job #{job} has no step called #{title.inspect}"
    step.fetch("run")
  end

  # Runs +script+ as GitHub's bash runs a step.
  def bash(script, env)
    Open3.capture2e(env, "bash", "-eo", "pipefail", "-c", script, chdir: ROOT, unsetenv_others: true)
  end

  def plain_environment(own = {})
    folders = [RbConfig::CONFIG["bindir"], "/usr/bin", "/bin", *NpmPackage.checksum_folders]
    { "PATH" => folders.uniq.join(File::PATH_SEPARATOR), "HOME" => Dir.tmpdir, "LANG" => "C.UTF-8" }.merge(own)
  end

  def check_tag(tag)
    bash(script("version", "The tag is the version"), plain_environment("GITHUB_REF_NAME" => tag))
  end

  def test_a_tag_named_as_the_version_passes_the_check_and_leads_to_a_release
    require "tlruby"
    out, status = check_tag("v#{TLRuby::VERSION}")

    assert_predicate status, :success?, out
    assert_equal [["version"], %w[version tests], ["build"]], [needs("tests"), needs("build"), needs("publish")]
  end

  def test_a_tag_that_is_not_the_version_stops_before_anything_is_tested_or_built
    ["v9.9.9", VERSION, "v#{VERSION}.1", "vnext"].each do |tag|
      out, status = check_tag(tag)

      assert_equal 1, status.exitstatus, "#{tag}: #{out}"
      assert_includes out, "the version of tlruby", tag
    end
    assert_equal ["version"], needs("tests")
    assert_equal %w[version tests], needs("build")
  end

  def test_a_commit_on_main_is_tested_and_releases_nothing
    assert_equal({ "branches" => ["main"] }, triggers("ci").fetch("push"))
    assert_equal %w[push workflow_dispatch], triggers("release").keys.sort
    assert_equal({ "tags" => ["v*"] }, triggers("release").fetch("push"))
  end

  def test_a_pull_request_is_tested_and_releases_nothing
    assert_includes triggers("ci").keys, "pull_request"
    refute_includes triggers("ci").keys, "pull_request_target"
    refute(triggers("release").keys.any? { |event| event.start_with?("pull_request") })
  end

  def test_each_part_of_the_check_runs_on_each_supported_ruby_on_linux_and_on_macos
    job = jobs("ci").fetch("test")
    matrix = job.fetch("strategy").fetch("matrix")
    runs = matrix["os"].product(matrix["ruby"], matrix["part"]) +
           matrix["include"].map { |one| one.values_at("os", "ruby", "part") }
    oldest = Gem::Specification.load(File.join(ROOT, "tlruby.gemspec")).required_ruby_version.requirements[0][1]
    linux = runs.select { |os, _, _| os.start_with?("ubuntu") }
    macos = runs.select { |os, _, _| os.start_with?("macos") }

    assert_equal ["3.3", "3.4", "4.0", "4.1"].product(PARTS).sort, linux.map { |run| run.drop(1) }.sort
    assert_equal oldest.to_s, linux.map { |run| run[1] }.min
    assert_equal ["4.1"].product(PARTS).sort, macos.map { |run| run.drop(1) }.sort
    declared = File.read(File.join(ROOT, "bin/check")).scan(/^  "([\w-]+)" => ->/).flatten
    assert_equal (PARTS + ["nested"]).sort, declared.sort
    assert_equal ['bin/check "$PART"'], job.fetch("steps").filter_map { |step| step["run"] }.grep(/bin\/check/)
    assert_equal "1", job.fetch("env").fetch(LeftOut::SWITCH)
  end

  # The launcher is run by whatever Node the user has, and Node 18 is the oldest
  # the package names. On macOS the job "test" runs these tests with its Node.
  def test_the_npm_package_is_tested_with_the_oldest_node_it_names
    job = jobs("ci").fetch("oldest-node")
    node = job.fetch("steps").find { |step| step["uses"].to_s.start_with?("actions/setup-node@") }
    named = JSON.parse(File.read(File.join(ROOT, "npm/package.json"))).dig("engines", "node")

    assert_equal ">=#{node.fetch("with").fetch("node-version")}", named
    assert_includes job.fetch("steps").filter_map { |step| step["run"] },
                    "bin/test test/npm_package_test.rb test/e2e/npm_test.rb"
  end

  def test_a_release_needs_every_test_job
    assert_equal "./.github/workflows/ci.yml", jobs("release").fetch("tests").fetch("uses")
    assert_includes triggers("ci").keys, "workflow_call"
    assert_equal [%w[version tests], ["build"]], [needs("build"), needs("publish")]
    [*every_job.map(&:last), *every_step].each do |one|
      refute one.key?("continue-on-error"), one.inspect
      refute_match(/always\(\)|failure\(\)|(?<!!)cancelled\(\)/, one["if"].to_s)
    end
    assert_equal false, jobs("ci").fetch("test").fetch("strategy").fetch("fail-fast")
  end

  def test_only_the_job_that_creates_the_release_may_write
    %w[ci release].each { |name| assert_equal({ "contents" => "read" }, workflow(name).fetch("permissions"), name) }
    writing = every_job.select { |_, job| job.fetch("permissions", {}).value?("write") }

    assert_equal %w[release/publish release/publish_rubygems], writing.map(&:first).sort
    assert_equal({ "contents" => "write" }, jobs("release").fetch("publish").fetch("permissions"))
    assert_equal({ "contents" => "read", "id-token" => "write" },
                 jobs("release").fetch("publish_rubygems").fetch("permissions"))
    assert_equal "release", jobs("release").fetch("publish_rubygems").fetch("environment")
    # The jobs that may write run nothing of the repository.
    %w[publish publish_rubygems].each do |job_name|
      refute(jobs("release").fetch(job_name).fetch("steps").any? { |step| step["uses"].to_s.include?("checkout") })
    end
  end

  def test_every_action_is_pinned_to_a_commit_with_its_version_beside_it
    used = %w[ci release].flat_map { |name| text_of(name).lines.grep(/^\s*(?:- )?uses:/) }
    outside = used.grep_v(%r{uses: \./})

    refute_empty outside
    outside.each do |line|
      assert_match(%r{uses: [\w.-]+/[\w.-]+@[0-9a-f]{40} # v\d+\.\d+\.\d+$}, line.chomp)
    end
    every_step.select { |step| step["uses"].to_s.start_with?("actions/checkout@") }.each do |step|
      assert_equal false, step.fetch("with").fetch("persist-credentials")
    end
  end

  def test_no_secret_but_the_token_of_the_job_is_used
    text = text_of("ci") + text_of("release")
    tokens = every_step.filter_map { |step| step.dig("env", "GH_TOKEN") }

    refute_match(/secrets|NPM_TOKEN|RUBYGEMS|GEM_HOST|registry-url|npm publish/, text)
    refute_match(/id-token|gem push/, text_of("ci"))
    assert_equal ["${{ github.token }}"], tokens
  end

  def test_no_script_has_text_of_the_event_pasted_into_it
    every_step.filter_map { |step| step["run"] }.each { |run| refute_includes run, "${{" }
  end

  def test_every_job_has_a_time_limit_and_each_workflow_a_concurrency_group
    every_job.each do |name, job|
      # A job that calls a workflow takes the limits of the jobs it calls.
      assert_kind_of Integer, job["timeout-minutes"], name unless job.key?("uses")
    end
    %w[ci release].each { |name| assert_kind_of String, workflow(name).dig("concurrency", "group"), name }
    assert_equal false, workflow("release").dig("concurrency", "cancel-in-progress")
  end

  def packed(path)
    Zlib::GzipReader.open(path) do |unzipped|
      Gem::Package::TarReader.new(unzipped).to_h { |entry| [entry.full_name, entry.read] }
    end
  end

  def test_release_files_writes_the_gem_the_package_and_their_hashes
    skip_without_npm
    folder = ReleaseFiles.built
    sums = File.readlines(File.join(folder, "SHA256SUMS"), chomp: true).to_h { |line| line.split("  ", 2).reverse }
    inside = packed(File.join(folder, ReleaseFiles::PACKAGE_FILE))

    assert_equal ["NOTES.md", *ReleaseFiles::ASSETS].sort, Dir.children(folder).sort
    assert_equal [ReleaseFiles::GEM_FILE, ReleaseFiles::PACKAGE_FILE], sums.keys.sort
    sums.each { |name, sum| assert_equal Digest::SHA256.file(File.join(folder, name)).hexdigest, sum, name }
    assert_equal File.binread(File.join(folder, ReleaseFiles::GEM_FILE)),
                 inside.fetch("package/gem/#{ReleaseFiles::GEM_FILE}").b,
                 "the package holds another gem than the release"
    assert_equal [VERSION, ReleaseFiles::REPOSITORY],
                 JSON.parse(inside.fetch("package/package.json")).values_at("version", "repository")
  end

  def test_release_files_replaces_what_an_earlier_run_left
    skip_without_npm
    Dir.mktmpdir("tlruby-releasing") do |folder|
      ["tlruby-0.0.1.tgz", "tlruby-0.0.1.gem", "keep.txt"].each { |name| File.write(File.join(folder, name), "old") }
      ReleaseFiles.write(folder)

      assert_equal ["NOTES.md", "keep.txt", *ReleaseFiles::ASSETS].sort, Dir.children(folder).sort
    end
  end

  def test_the_gem_and_the_package_name_the_repository
    spec = Gem::Specification.load(File.join(ROOT, "tlruby.gemspec"))
    package = JSON.parse(File.read(File.join(ROOT, "npm/package.json")))

    assert_equal [ReleaseFiles::REPOSITORY] * 3,
                 [spec.homepage, spec.metadata["source_code_uri"], package["repository"]]
  end

  def test_the_text_of_the_release_holds_the_commands_that_install_it
    skip_without_npm
    notes = File.read(File.join(ReleaseFiles.built, "NOTES.md"))
    address = "#{ReleaseFiles::REPOSITORY}/releases/download/#{TAG}"
    commands = [
      "npx #{address}/#{ReleaseFiles::PACKAGE_FILE}",
      "curl -LO #{address}/#{ReleaseFiles::GEM_FILE}",
      "curl -LO #{address}/SHA256SUMS",
      "grep #{ReleaseFiles::GEM_FILE} SHA256SUMS | sha256sum -c",
      "gem install -E ./#{ReleaseFiles::GEM_FILE}"
    ]

    assert_empty commands - notes.lines(chomp: true), "commands the text of the release does not hold"
    assert_includes script("publish", "Create the release"), '--notes-file "$FILES/NOTES.md"'
  end

  # The step that installs and runs both, on +files+.
  def install_and_run(files, folder)
    home = NpmPackage.home(File.join(folder, "home"))
    env = ReleaseFiles.environment(home, "GEMRC" => File.join(home, ".gemrc"), "FILES" => files,
                                         "TMPDIR" => folder)
    bash(script("build", "Install and run both from the built files"), env)
  end

  def test_the_built_gem_and_package_install_and_run_in_the_step_of_the_release
    skip_without_npm
    skip_without_sha256sum
    Dir.mktmpdir("tlruby-installing") do |folder|
      out, status = install_and_run(ReleaseFiles.built, folder)

      assert_predicate status, :success?, out
    end
  end

  def test_the_step_of_the_release_fails_on_a_file_that_is_not_what_was_built
    skip_without_npm
    skip_without_sha256sum
    Dir.mktmpdir("tlruby-installing") do |folder|
      files = File.join(folder, "files")
      FileUtils.cp_r(ReleaseFiles.built, files)
      File.write(File.join(files, ReleaseFiles::GEM_FILE), "changed", mode: "a")
      out, status = install_and_run(files, folder)

      refute_predicate status, :success?, out
    end
  end

  # Runs the step that creates the release against the stand-in of +folder+.
  def publish(folder, fail_at: nil)
    stand_in = File.join(folder, "bin/gh")
    FileUtils.mkdir_p(File.dirname(stand_in))
    File.write(stand_in, "#!#{RbConfig.ruby}\n#{GH}")
    File.chmod(0o755, stand_in)
    env = plain_environment("FILES" => ReleaseFiles.built, "GITHUB_REF_NAME" => TAG,
                            "GH_STATE" => File.join(folder, "releases.json"), "GH_FAIL" => fail_at)
    env["PATH"] = "#{File.dirname(stand_in)}#{File::PATH_SEPARATOR}#{env["PATH"]}"
    bash(script("publish", "Create the release"), env.compact)
  end

  def releases(folder) = JSON.parse(File.read(File.join(folder, "releases.json")))

  def test_running_the_same_tag_again_leaves_one_whole_release
    skip_without_npm
    skip_without_sha256sum
    Dir.mktmpdir("tlruby-publishing") do |folder|
      %w[upload publish].each do |fail_at|
        out, status = publish(folder, fail_at: fail_at)

        refute_predicate status, :success?, out
        assert releases(folder).fetch(TAG).fetch("draft"), "a release that failed at #{fail_at} was published"
      end
      2.times do
        out, status = publish(folder)

        assert_predicate status, :success?, out
        assert_equal [TAG], releases(folder).keys
        release = releases(folder).fetch(TAG)
        assert_equal [false, ReleaseFiles::ASSETS], [release["draft"], release["assets"].sort]
        assert_equal File.read(File.join(ReleaseFiles.built, "NOTES.md")), release["notes"]
      end
      created = File.readlines(File.join(folder, "releases.json.log")).grep(/\Arelease create /)

      assert_equal 3, created.size, "the published release was created again"
    end
  end

  # A release made by hand, whose text is the user's own.
  def test_a_published_release_without_files_is_given_them_and_keeps_its_text
    skip_without_npm
    skip_without_sha256sum
    Dir.mktmpdir("tlruby-publishing") do |folder|
      by_hand = { TAG => { "draft" => false, "assets" => [], "title" => TAG, "notes" => "By hand." } }
      File.write(File.join(folder, "releases.json"), JSON.generate(by_hand))
      2.times do
        out, status = publish(folder)

        assert_predicate status, :success?, out
        release = releases(folder).fetch(TAG)
        assert_equal ReleaseFiles::ASSETS, release["assets"].sort
        assert_equal by_hand.fetch(TAG).except("assets"), release.except("assets")
      end
    end
  end

  # What it holds may be of another build, which the hashes would not fit.
  def test_a_published_release_with_a_part_of_its_files_is_not_taken_for_done
    skip_without_npm
    skip_without_sha256sum
    Dir.mktmpdir("tlruby-publishing") do |folder|
      partly = { TAG => { "draft" => false, "assets" => ["SHA256SUMS"] } }
      File.write(File.join(folder, "releases.json"), JSON.generate(partly))
      out, status = publish(folder)

      refute_predicate status, :success?, out
      assert_includes out, "is published without"
      assert_equal partly, releases(folder)
    end
  end

  # A run by hand starts on main, which has moved on since the tag.
  def test_a_run_by_hand_checks_and_builds_the_tag_it_names
    %w[version build].each do |job|
      checkout = jobs("release").fetch(job).fetch("steps").find { |step| step["uses"].to_s.include?("checkout") }

      assert_equal "${{ inputs.publish_tag && format('refs/tags/{0}', inputs.publish_tag) || github.ref }}",
                   checkout.fetch("with")["ref"], job
    end
  end

  def skip_without_npm
    skip "node is not installed" unless NpmPackage.node
    skip "npm is not installed beside node" unless File.executable?(File.join(File.dirname(NpmPackage.node), "npm"))
    skip "the bundle keeps no .gem files to install from" unless NpmPackage.cached?
  end

  def skip_without_sha256sum
    skip "the steps of the release run on Linux, with sha256sum" unless NpmPackage.program("sha256sum")
  end
end

# The tests a machine cannot run or cannot judge: each is named, and the switch
# of a shared runner leaves out those that judge how fast the machine is.
class LeftOutTest < Minitest::Test
  # The class or module => the tests it defines, of every test file.
  def defined_tests
    found = Hash.new { |all, type| all[type] = [] }
    walk = lambda do |node, type|
      type = node.constant_path.slice if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
      found[type] << node.name.to_s if node.is_a?(Prism::DefNode) && node.name.start_with?("test_")
      node.compact_child_nodes.each { |child| walk.call(child, type) }
    end
    Dir[File.join(ProjectCopy::ROOT, "test/**/*_test.rb")].each { |file| walk.call(Prism.parse_file(file).value, nil) }
    found
  end

  def test_every_test_left_out_is_a_test_of_the_project
    # The copy that runs under the type check leaves this file out, so as not to run itself.
    skip "a copy of the project has no typecheck_test.rb" unless
      File.file?(File.join(ProjectCopy::ROOT, "test/typecheck_test.rb"))

    tests = defined_tests
    listed = [LeftOut::TIMES, LeftOut::PARTS, LeftOut::PROC, LeftOut::GNU_FIND, LeftOut::DEV_FULL,
              LeftOut::RAW_NAMES].flat_map do |list|
      list.flat_map { |type, names| names.map { |name| [type, name] } }
    end

    refute_empty listed
    assert_empty listed.reject { |type, name| tests.fetch(type, []).include?(name) },
                 "these are no test of the project"
  end

  def one_test(switch)
    env = { LeftOut::SWITCH => switch }
    Open3.capture2e(env, RbConfig.ruby, "-Ilib", "-Itest", "test/compaction_test.rb", "--name",
                    "test_finds_the_cut_in_2000_messages_within_100ms_of_cpu", chdir: ProjectCopy::ROOT)
  end

  def test_the_switch_leaves_a_timed_test_out_and_names_it_in_the_log
    out, status = one_test("1")
    named = "left out (#{LeftOut::SWITCH} is set): " \
            "CompactionTest#test_finds_the_cut_in_2000_messages_within_100ms_of_cpu\n"

    assert_predicate status, :success?, out
    assert_includes out, named
    assert_includes out, "1 runs, 0 assertions, 0 failures, 0 errors, 1 skips"
  end

  def test_without_the_switch_the_timed_test_runs
    out, _status = one_test(nil)

    refute_includes out, "left out"
    assert_match(/1 runs, [1-9]\d* assertions, \d+ failures, 0 errors, 0 skips/, out)
  end

  def test_a_wait_is_longer_on_a_shared_runner_and_only_there
    assert_equal 2, Patience.patient(2, {})
    assert_equal 2 * Patience::FACTOR, Patience.patient(2, { LeftOut::SWITCH => "1" })
  end

  def test_a_test_named_in_parts_runs_and_only_its_time_is_left_out_and_named
    out, status = Open3.capture2e({ LeftOut::SWITCH => "1" }, RbConfig.ruby, "-Ilib", "-Itest",
                                  "test/compaction_test.rb", "--name",
                                  "test_a_cancelled_summary_leaves_the_conversation_as_it_was",
                                  chdir: ProjectCopy::ROOT)

    assert_predicate status, :success?, out
    assert_includes out, "left out (#{LeftOut::SWITCH} is set): the time judged by " \
                         "CompactionTest#test_a_cancelled_summary_leaves_the_conversation_as_it_was\n"
    assert_match(/1 runs, [1-9]\d* assertions, 0 failures, 0 errors, 0 skips/, out)
  end

  # Judges a time in each of the ways there are, and is in neither list.
  FORGOTTEN = <<~RUBY
    require "test_helper"
    require "support/timing"

    class ForgottenTest < Minitest::Test
      include Timing

      def test_a_bound = assert_time(1, :<=, 2)
      def test_a_measurement = timing("forgotten", [1.0])
    end
  RUBY

  def forgotten(switch)
    Open3.capture2e({ LeftOut::SWITCH => switch }, RbConfig.ruby, "-Ilib", "-Itest", "-e", FORGOTTEN,
                    chdir: ProjectCopy::ROOT)
  end

  def test_a_new_test_that_judges_a_time_fails_on_a_shared_runner_until_it_is_listed
    out, status = forgotten("1")

    refute_predicate status, :success?, out
    assert_includes out, "2 runs, 2 assertions, 2 failures, 0 errors, 0 skips"
    %w[test_a_bound test_a_measurement].each do |name|
      assert_includes out, "ForgottenTest##{name} judges a time: name it in LeftOut::TIMES, " \
                           "or in LeftOut::PARTS if it shows behaviour too"
    end
    out, status = forgotten(nil)

    assert_predicate status, :success?, out
  end

  # What a measured time is called where one is bounded.
  A_TIME = /\b(timing|took|elapsed|seconds|median|p95|clock_gettime|times?|best_p95|best|spent|keystrokes)\b/

  # The bounds from above on something called a time that do not go through
  # assert_time, so that the switch would not know of them, each with the test
  # it stands in. A bound that only says "it did not hang" is written with patient.
  def unguarded(file)
    found = []
    walk = lambda do |node, test|
      test = node.name.to_s if node.is_a?(Prism::DefNode) && node.name.start_with?("test_")
      if node.is_a?(Prism::CallNode) && node.name == :assert_operator
        value, operator, limit = node.arguments.arguments
        bounded = %w[< <=].include?(operator.unescaped) && value.slice.match?(A_TIME)
        found << ["#{file}:#{node.location.start_line}", test] if bounded && !limit.slice.include?("patient(")
      end
      node.compact_child_nodes.each { |child| walk.call(child, test) }
    end
    walk.call(Prism.parse_file(File.join(ProjectCopy::ROOT, file)).value, nil)
    found
  end

  def test_no_test_bounds_a_time_past_the_guard
    whole = LeftOut::TIMES.values.flatten
    files = Dir["test/**/*_test.rb", base: ProjectCopy::ROOT]
    past = files.flat_map { |file| unguarded(file) }.reject { |_, test| whole.include?(test) }

    assert_empty past.map(&:first), "use assert_time, so that a shared runner leaves the judgement out"
  end

  def test_what_is_not_there_leaves_its_tests_out_by_name_too
    name = LeftOut::PROC.fetch("BashTest").first

    assert_nil LeftOut.reason("BashTest", name, {}, proc: true)
    assert_match(/\/proc/, LeftOut.reason("BashTest", name, {}, proc: false))
  end

  def test_a_test_of_a_name_that_is_not_utf8_is_left_out_where_no_file_can_have_one
    name = LeftOut::RAW_NAMES.fetch("SkillsTest").first

    assert_nil LeftOut.reason("SkillsTest", name, {}, raw_names: true)
    assert_match(/UTF-8/, LeftOut.reason("SkillsTest", name, {}, raw_names: false))
  end
end
