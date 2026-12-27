# frozen_string_literal: true

require "digest"
require_relative "settings"
require_relative "stdio"

module TLRuby
  module MCP
    # The exact data bound to consent. Only the digest is stored. Do not
    # interpolate settings, shell words, or the environment of the editor.
    class Launch
      MAX_BYTES = 64 * 1024 * 1024
      # @dynamic name, source, definition, digest
      attr_reader :name, :source, :definition, :digest

      def initialize(name, source, entry, cwd)
        Settings.validate(name, entry)
        @name = name
        @source = source
        @cwd = File.realpath(cwd)
        @definition = JSON.parse(JSON.generate(entry), freeze: true)
        @argv = [] #: Array[String]
        @env = {} #: Hash[String, String]
        @labels = [] #: Array[String]
        unless http?
          @argv << executable(@definition["command"].to_s)
          @argv.concat(Array(@definition["args"]).map(&:to_s))
          @env["PATH"] = ENV.fetch("PATH", "/usr/bin:/bin")
          values = @definition["env"]
          values.each { |key, value| @env[key.to_s] = value.to_s } if values.is_a?(Hash)
        end
        files = stamps if source == "project"
        @digest = Digest::SHA256.hexdigest(JSON.generate([@cwd, @name, @definition, @argv, @env, files]))
      rescue SystemCallError, ArgumentError
        raise Failure, "Cannot resolve the MCP launch inputs"
      end

      def http? = @definition.key?("url")

      def shown
        if http?
          uri = URI.parse(@definition["url"].to_s)
          return "#{@name}: #{uri.scheme}://#{uri.host}:#{uri.port}"
        end

        "#{@name}: #{@labels.join(" ")} (#{@argv.size - 1} arguments)"
      end

      def connect(folder)
        return Stdio.new(@argv, cwd: @cwd, env: @env) unless http?

        require_relative "http"
        HTTP.new(name: @name, definition: @definition, folder: folder, project: @source == "project" ? @cwd : false)
      end

      private

      def executable(command)
        return File.expand_path(command, @cwd) if command.include?(File::SEPARATOR)

        ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |path|
          next unless File.absolute_path?(path)

          program = File.join(path, command)
          return program if File.executable?(program) && File.file?(program)
        end
        raise Failure, "MCP command not found"
      end

      def stamps
        bytes = 0
        @argv.filter_map.with_index do |arg, index|
          next if arg.empty? || arg.start_with?("-") || arg.bytesize > 4096

          path = File.expand_path(arg, @cwd)
          next if index.positive? && !File.file?(path)

          real = File.realpath(path)
          if path.start_with?("#{@cwd}/") && !real.start_with?("#{@cwd}/")
            raise Failure, "Symlink outside the project not used"
          end
          raise Failure, "Not a regular MCP launch input" unless File.file?(real)

          bytes += File.size(real)
          raise Failure, "MCP launch inputs too large" if bytes > MAX_BYTES

          @labels << File.basename(path).gsub(/[[:cntrl:]\p{Cf}]/, "?") if index.zero? || index == 1
          [path, real, Digest::SHA256.file(real).hexdigest]
        end
      end
    end
  end
end
