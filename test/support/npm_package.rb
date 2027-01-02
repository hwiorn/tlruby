# frozen_string_literal: true

require_relative "clean_environment"
require "fileutils"
require "open3"
require "rbconfig"
require "rubygems/package"
require "tmpdir"
require "zlib"

# The npm package of this checkout, built once, and a RubyGems source made of
# the .gem files the bundle holds, so that the launcher installs without the
# network. A test gives the launcher a home and an environment of its own.
module NpmPackage
  ROOT = File.dirname(__dir__, 2)
  # The gems tlruby asks for; theirs come with them.
  GEMS = Gem::Specification.load(File.join(ROOT, "tlruby.gemspec")).runtime_dependencies.map(&:name).freeze

  class << self
    # The real node on the search path, and not a shim of a version manager, or
    # nil where there is none.
    def node
      return @node if defined?(@node)

      found = program("node")
      @node = found && Open3.capture2(found, "-p", "process.execPath").first.chomp
    end

    def program(name)
      ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |folder| File.join(folder, name) }
         .find { |path| File.file?(path) && File.executable?(path) }
    end

    # A temporary folder that goes when the tests, or else the process, end.
    def temporary(name)
      made = File.realpath(Dir.mktmpdir("tlruby-npm-#{name}"))
      remove = -> { FileUtils.rm_rf(made) }
      defined?(Minitest.after_run) ? Minitest.after_run(&remove) : at_exit(&remove)
      made
    end

    def built = @built ||= build(ROOT, temporary("package"))

    # The package the script of the checkout +project+ makes in +folder+.
    def build(project, folder)
      said, status = Open3.capture2e(RbConfig.ruby, File.join(project, "script/npm_package"), folder)
      raise "script/npm_package failed: #{said}" unless status.success?

      folder
    end

    # A RubyGems source on this disk, as a file URL.
    def source
      @source ||= "file://#{temporary("source").tap { |folder| index(folder, cached) }}/"
    end

    # Whether the bundle keeps the .gem files a source can be made of.
    def cached? = cached.all? { |file| File.file?(file) }

    def cached
      @cached ||= begin
        wanted = GEMS.dup
        files = {}
        while (name = wanted.shift)
          next if files.key?(name)

          spec = Gem.loaded_specs[name] || Gem::Specification.find_by_name(name)
          files[name] = spec.cache_file
          wanted.concat(spec.runtime_dependencies.map(&:name))
        end
        files.values
      end
    end

    # +folder+ as a home whose RubyGems source is +from+.
    def home(folder, from = source)
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, ".gemrc"), "---\n:sources:\n- #{from}\n")
      folder
    end

    # The folder of sha256sum, when there is one: /usr/bin on Linux, but not on
    # macOS. The commands of a release are run with it in their path.
    def checksum_folders = [program("sha256sum")].compact.map { |path| File.dirname(path) }

    def environment(home, own = {})
      folders = [File.dirname(node), File.dirname(RbConfig.ruby), "/usr/bin", "/bin", *checksum_folders]
      { "PATH" => folders.uniq.join(File::PATH_SEPARATOR),
        "HOME" => home, "LANG" => "C.UTF-8", "TERM" => "xterm-256color",
        # Nothing but this machine answers.
        "http_proxy" => "http://127.0.0.1:9", "https_proxy" => "http://127.0.0.1:9",
        "no_proxy" => "127.0.0.1,localhost" }.merge(own)
    end

    # Where the launcher keeps its installations without XDG_DATA_HOME.
    def data(home)
      parts = RUBY_PLATFORM.include?("darwin") ? ["Library", "Application Support"] : [".local", "share"]
      File.join(home, *parts, "tlruby/npm")
    end

    def command(package) = [node, File.join(package, "bin/tlruby.js")]

    # Returns what the launcher of +package+ wrote and its exit status.
    def run(package, env, *argv, chdir:, stdin: "")
      out, err, status = Open3.capture3(env, *command(package), *argv, chdir: chdir, stdin_data: stdin,
                                                                      unsetenv_others: true)
      [out.force_encoding(Encoding::UTF_8), err.force_encoding(Encoding::UTF_8), status.exitstatus]
    end

    # An XDG_DATA_HOME into which the launcher has installed tlruby for the Ruby
    # of the tests. Tests only read it.
    def installed
      @installed ||= temporary("installed").tap do |folder|
        home = home(File.join(folder, "home"))
        _, err, status = run(built, environment(home, "XDG_DATA_HOME" => folder), "--version", chdir: home)
        raise "the launcher did not install: #{err}" unless status == 0
      end
    end

    private

    def index(folder, files)
      gems = FileUtils.mkdir_p(File.join(folder, "gems")).first
      quick = FileUtils.mkdir_p(File.join(folder, "quick/Marshal.4.8")).first
      specs = files.map do |file|
        FileUtils.cp(file, gems)
        Gem::Package.new(file).spec
      end
      specs.each do |spec|
        File.binwrite(File.join(quick, "#{spec.original_name}.gemspec.rz"), Zlib.deflate(Marshal.dump(spec)))
      end
      { "specs" => specs, "latest_specs" => specs, "prerelease_specs" => [] }.each do |name, listed|
        tuples = listed.map { |spec| [spec.name, spec.version, spec.platform.to_s] }
        File.binwrite(File.join(folder, "#{name}.4.8.gz"), Zlib.gzip(Marshal.dump(tuples)))
      end
    end
  end
end
