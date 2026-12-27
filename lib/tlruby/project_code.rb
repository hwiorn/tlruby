# frozen_string_literal: true

require "tmpdir"
require_relative "command_hooks"
require_relative "executable_trust"

module TLRuby
  # Inert discovery precedes all Ruby evaluation and command execution.
  class ProjectCode
    Snapshot = Data.define(:sources, :entries, :hooks, :digest, :kinds)
    class Invalid < StandardError; end

    def initialize(cwd:, home:, folder:, files:, kernel:, hooks:, notice:)
      @root = File.realpath(cwd)
      @base = File.join(@root, ".tlruby")
      @files = files
      @kernel = kernel
      @hooks = hooks
      @notice = notice
      @trust = ExecutableTrust.new(home: home, agent_dir: folder)
      @names = [] #: Array[String]
      @remove = [] #: Array[^() -> void]
      @revision = 0
    end

    # @dynamic revision
    attr_reader :revision

    def question
      @waiting = nil
      current = snapshot
      return if current && current.digest == @failed

      @failed = nil
      if current && granted?(current, false)
        activate(current) unless current.digest == @active
        return
      end

      retire
      return if !current || current.digest == @dismissed || @blocked

      @waiting = current
      description = ["Run project code with your account permissions?", @root]
      description << "Ruby plugins (tools and hooks): #{current.sources.keys.join(", ")}" unless current.entries.empty?
      unless current.hooks.empty?
        description << "settings.json commands: #{current.hooks.map(&:description).join("; ")}"
      end
      description << "Yes saves approval for this profile and these exact files and commands."
      description.map { |line| Profile.printable(Hooks.masked(line)) }.join("\n")
    rescue Invalid, CommandHooks::Invalid, JSON::ParserError, SystemCallError, EncodingError
      retire
      @notice.call("Project code is not used: unreadable or unsafe project files.")
      nil
    end

    def answer(yes)
      pending = @waiting or return
      @waiting = nil
      @dismissed = pending.digest
      return unless yes == true
      unless snapshot&.digest == pending.digest
        @notice.call("Project code changed while approval was open; nothing was run.")
        return
      end
      activate(pending) if granted?(pending, true)
    rescue Invalid, CommandHooks::Invalid, JSON::ParserError, SystemCallError, EncodingError
      @notice.call("Project code was not approved: its files could not be checked.")
    end

    private

    def granted?(current, accept)
      @blocked = false
      current.kinds.all? do |kind|
        result = @trust.resolve(@root, kind: kind, identity: ".tlruby", digest: current.digest) { accept }
        @blocked = !result.notices.empty?
        result.notices.each { |message| @notice.call(message) }
        result.trusted?
      end
    end

    def retire
      return if @names.empty? && @remove.empty? && !@active

      @remove.reverse_each(&:call)
      @remove.clear
      @names.reverse_each { |name| @kernel.unload(name) }
      @names.clear
      @revision += 1 if @active
      @active = nil
      @files.offer
    end

    def activate(current)
      retire
      @dismissed = current.digest
      # require_relative resolves inside the captured tree, never the original.
      Dir.mktmpdir("tlruby-code") do |stage|
        current.sources.each do |relative, source|
          path = File.join(stage, relative)
          FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
          File.binwrite(path, source)
        end
        current.entries.each do |relative|
          @names << @files.project(File.join(stage, relative), current.sources.fetch(relative))
        end
      end
      @files.offer
      registry = @kernel.registry
      current.hooks.each_with_index do |hook, i|
        @remove << hook.install(registry.hooks, i + 1, startup: "project_start")
      end
      registry.pi.command("project_start", "SessionStart", fields: { cwd: @root })
      @active = current.digest
      @revision += 1
    rescue StandardError, ScriptError => error
      @failed = current.digest
      retire
      @notice.call("Project code is not used: #{Profile.printable(Hooks.masked(error.message))}")
    end

    def snapshot
      return unless present?(@base)
      raise Invalid unless File.directory?(@base) && File.realpath(@base) == @base

      sources = {} #: Hash[String, String]
      capture("plugins", sources)
      capture("mods", sources)
      entries = sources.keys.grep(%r{\A(?:plugins/[^/]+\.rb|mods/[^/]+/mod\.rb)\z})
      entries -= helpers(sources)
      origin = File.join(@base, "settings.json")
      configuration = {} #: Hash[String, LLM::json]
      if @hooks && present?(origin)
        settings = JSON.parse(read(origin))
        raise Invalid unless settings.is_a?(Hash)

        configuration = settings.fetch("hooks", configuration)
      end
      hooks = CommandHooks.parse(configuration, origin: origin, cwd: @root)
      kinds = [] #: Array[Symbol]
      kinds << :plugin unless entries.empty?
      kinds << :hook unless hooks.empty?
      return if kinds.empty?

      targets = hooks.map { |hook| hook.capture { |path| read(path) } }
      digest = Digest::SHA256.hexdigest(JSON.generate([sources, configuration, targets]))
      Snapshot.new(sources, entries, hooks, digest, kinds)
    end

    def present?(path) = File.exist?(path) || File.symlink?(path)

    def capture(relative, sources)
      path = File.join(@base, relative)
      return unless present?(path)
      raise Invalid if File.symlink?(path) || relative.count("/") > 16

      if File.directory?(path)
        Dir.children(path).sort.each { |name| capture(File.join(relative, name), sources) }
      elsif relative.end_with?(".rb")
        raise Invalid if sources.size >= 128

        sources[relative] = read(path)
      end
    end

    def read(path)
      raise Invalid unless File.realpath(path) == path && File.file?(path)

      File.open(path, File::RDONLY | File::NONBLOCK | File::NOFOLLOW) do |io|
        raise Invalid unless io.stat.file?

        source = io.read(1_048_577).to_s.force_encoding("UTF-8")
        raise Invalid if source.bytesize > 1_048_576 || !source.valid_encoding?

        source.freeze
      end
    end

    def helpers(sources)
      found = [] #: Array[String]
      sources.each do |relative, source|
        source.each_line do |line|
          next unless line.match?(/^\s*require_relative\b/)

          match = line.match(/^\s*require_relative\s*\(?\s*["']([^"']+)["']/) or raise Invalid
          name = match[1].to_s.delete_suffix(".rb") + ".rb"
          path = File.expand_path(name, File.join(@base, File.dirname(relative)))
          target = path.delete_prefix("#{@base}/")
          raise Invalid unless sources.key?(target)

          found << target
        end
      end
      found
    end
  end
end
