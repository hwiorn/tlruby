# frozen_string_literal: true

require "rbconfig"
require "tmpdir"

module TLRuby
  module Tools
    # Keeps what a command writes inside the work folder: Landlock on Linux and
    # sandbox-exec on macOS. It limits writes to files only, not reading, the
    # network or changes of a file's mode, owner or times.
    class Sandbox
      class Unavailable < StandardError; end

      LAUNCHER = File.expand_path("sandbox_launcher.rb", __dir__.to_s)

      PROFILE = <<~PROFILE
        (version 1)
        (allow default)
        (deny file-write*)
        (allow file-write* (subpath (param "PROJECT")) (literal "/dev/null"))
      PROFILE

      # Writes where it may and then where it may not.
      PROBE = "echo > probe; echo > ../outside/probe"

      def initialize(cwd:)
        @cwd = cwd
        @proven = false
      end

      # True once a probe has shown a write inside to work and one outside to be
      # refused. A failure is not remembered.
      def available? = @proven || (@proven = proven?)

      # +argv+ as the command line that runs it confined to the work folder.
      def wrap(argv)
        wrapped = (launch(File.realpath(@cwd), argv) if available?)
        wrapped or raise Unavailable, "The sandbox is unavailable on this system"
      end

      private

      def launch(root, argv)
        case RUBY_PLATFORM
        when /linux/ then [RbConfig.ruby, "--disable=gems,rubyopt", LAUNCHER, root, *argv]
        when /darwin/ then ["/usr/bin/sandbox-exec", "-D", "PROJECT=#{root}", "-p", PROFILE, *argv]
        end
      end

      def proven?
        Dir.mktmpdir("tlruby-probe") do |base|
          inside, outside = %w[inside outside].map { |name| File.join(File.realpath(base), name) }
          Dir.mkdir(inside.to_s)
          Dir.mkdir(outside.to_s)
          command = launch(inside.to_s, ["/bin/sh", "-c", PROBE])
          next false unless command

          system(*command, chdir: inside.to_s, in: File::NULL, out: File::NULL, err: File::NULL)
          File.exist?("#{inside}/probe") && !File.exist?("#{outside}/probe")
        end
      rescue SystemCallError
        false
      end
    end
  end
end
