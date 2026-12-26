# frozen_string_literal: true

require "test_helper"
require "socket"
require "support/release_files"

# REQ-DIST-2: the files of a release as a user gets them. The built files are
# served over HTTP on this machine, redirected to as GitHub does, and the
# commands of the text of the release are run with the address of that server.
class ReleaseDownloadTest < Minitest::Test
  # The part of GitHub that hands out the files of a release.
  class Releases
    attr_reader :asked

    def initialize(folder)
      @folder = folder
      @asked = Queue.new
      @server = TCPServer.new("127.0.0.1", 0)
      @thread = Thread.new { serve }
    end

    def address = "http://127.0.0.1:#{@server.addr[1]}/hwiorn/tlruby"

    def close
      @server.close
      @thread.join
    end

    private

    def serve
      loop do
        Thread.new(@server.accept) { |socket| answer(socket) }
      end
    rescue IOError
      # The server was closed: nothing more is asked.
    end

    def answer(socket)
      path = socket.gets.to_s.split[1].to_s
      nil until socket.gets.to_s.strip.empty?
      @asked << path
      wanted = path[%r{\A/hwiorn/tlruby/releases/download/v[\d.]+/([\w.-]+)\z}, 1]
      stored = path[%r{\A/stored/([\w.-]+)\z}, 1]
      if wanted && file?(wanted)
        reply(socket, "302 Found", "", "Location: /stored/#{wanted}\r\n")
      elsif stored && file?(stored)
        reply(socket, "200 OK", File.binread(File.join(@folder, stored)))
      else
        reply(socket, "404 Not Found", "")
      end
    ensure
      socket.close
    end

    def file?(name) = File.file?(File.join(@folder, name))

    def reply(socket, status, body, headers = "")
      socket.write("HTTP/1.1 #{status}\r\n#{headers}Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n")
      socket.write(body)
    end
  end

  def setup
    skip "node is not installed" unless NpmPackage.node
    skip "npm is not installed beside node" unless File.executable?(File.join(File.dirname(NpmPackage.node), "npx"))
    skip "curl is not installed" unless NpmPackage.program("curl")
    skip "the bundle keeps no .gem files to install from" unless NpmPackage.cached?

    @releases = Releases.new(ReleaseFiles.built)
    @folder = NpmPackage.temporary("download")
    @home = NpmPackage.home(File.join(@folder, "home"))
  end

  def teardown
    @releases&.close
  end

  # The command lines of the text of the release, those of +tool+, with the
  # address of the server in place of GitHub's.
  def commands(tool)
    notes = File.read(File.join(ReleaseFiles.built, "NOTES.md"))
    block = notes.scan(/^```sh\n(.*?)^```$/m).flatten.find { |lines| lines.match?(/^#{tool} /) }
    refute_nil block, "the text of the release has no command for #{tool}"
    block.gsub(ReleaseFiles::REPOSITORY, @releases.address)
  end

  def environment(own = {})
    ReleaseFiles.environment(@home, { "GEMRC" => File.join(@home, ".gemrc"),
                                      "npm_config_registry" => "http://127.0.0.1:9" }.merge(own))
  end

  def shell(script, env = environment)
    out, err, status = Open3.capture3(env, "bash", "-eo", "pipefail", "-c", script, chdir: @folder,
                                                                                    unsetenv_others: true)
    assert_predicate status, :success?, "#{script}\n#{out}#{err}"
    out
  end

  def downloads
    paths = []
    paths << @releases.asked.pop until @releases.asked.empty?
    paths.grep(%r{\A/stored/})
  end

  def test_npx_runs_the_package_from_the_address_of_the_release
    command = commands("npx").sub(/^npx (.*)$/) { "npx --yes #{Regexp.last_match(1)} --version" }

    assert_equal "tlruby #{ReleaseFiles::VERSION}\n", shell(command)
    assert_equal ["/stored/#{ReleaseFiles::PACKAGE_FILE}"], downloads.uniq

    assert_equal "tlruby #{ReleaseFiles::VERSION}\n", shell(command)
    assert_equal 1, Dir.glob("_npx/*/node_modules/tlruby", base: File.join(@home, ".npm")).size,
                 "npx did not keep the one copy it had installed"
  end

  def test_gem_installs_the_file_of_the_release
    mac = RUBY_PLATFORM.include?("darwin")
    checker = mac ? "shasum" : "sha256sum"
    skip "#{checker} is not installed" unless NpmPackage.program(checker)

    gems = File.join(@folder, "gems")
    env = environment("GEM_HOME" => gems, "GEM_PATH" => gems)
    env["PATH"] = "#{File.join(gems, "bin")}#{File::PATH_SEPARATOR}#{env["PATH"]}"
    typed = commands("curl")
    # What the notes of the release tell a Mac to type: its sha256sum reads no
    # list from a pipe.
    typed = typed.sub("sha256sum -c", "shasum -a 256 -c") if mac

    out = shell("#{typed}tlruby --version\n", env)

    assert_includes out, "#{ReleaseFiles::GEM_FILE}: OK"
    assert_equal "tlruby #{ReleaseFiles::VERSION}", out.lines(chomp: true).last
  end
end
