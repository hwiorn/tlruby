# frozen_string_literal: true

require "digest"
require_relative "hot_reload"

module TLRuby
  # A DSL file evaluates to a plugin. No global registration survives a session.
  module PluginDefinition
    def plugin(name, &body)
      raise ArgumentError, "expected a plugin block" unless body

      FilePlugins::Block.new(name, body)
    end
  end
  extend PluginDefinition

  # Only paths selected by the user. Project files require independent consent.
  class FilePlugins
    Block = Data.define(:name, :body)

    class Block
      # @dynamic name, body
      def apply(context) = body.call(context)
    end

    def initialize(kernel, choice, names, folder, paths, shared)
      @kernel = kernel
      @choice = choice
      @names = names
      @folder = folder
      @paths = paths
      @shared = shared
      @loaded = {} #: Hash[String, [String, String]]
      @failed = {} #: Hash[String, [String, String?]]
      @warned = {} #: Hash[String, String]
      @reloader = HotReload.new(on_notify: ->(msg) { @choice.say("Warning: #{msg}") })
      # Plugins supplied by the caller have already registered their tools.
      # Only built-ins belong to the fixed table in CLI::Choice#tools.
      @existing = Config::TOOLS
    end

    def refresh
      @reloader.guard("file_plugins") do
        before = @loaded.dup
        files = discover
        (@failed.keys - files).each { |path| @failed.delete(path) }
        (@loaded.keys - files).reverse_each { |path| retire(path) }
        files.each { |path| update(path) }
        offer
        before != @loaded
      end
    end

    def offer
      @names.replace(@choice.tools(@kernel.tools.map(&:name) - @existing))
    end

    # The caller already captured and approved this project source.
    def project(path, source)
      plugin = evaluate(path, source)
      name = plugin.name
      raise ArgumentError, "invalid plugin name" unless name.is_a?(String) && !name.strip.empty?

      @kernel.load(plugin)
      name
    end

    private

    def discover
      folder = @folder
      return [] unless folder

      roots = [File.join(folder, "plugins")]
      if @shared
        roots << File.join(File.dirname(folder), "plugins")
      end
      files = roots.flat_map { |root| entries(root).grep(/\.rb\z/) }
      entries(File.join(folder, "mods")).each do |dir|
        files << File.join(dir, "mod.rb") if File.directory?(dir)
      end
      (files + @paths.map { |path| File.expand_path(path, folder) }).uniq
    end

    def entries(root)
      Dir.children(root).sort.map { |name| File.join(root, name) }
    rescue Errno::ENOENT
      []
    rescue SystemCallError => error
      warn_once(root, error.message)
      []
    end

    def retire(path)
      existing = @loaded[path]
      return true unless existing

      @kernel.dependents(existing.first).reverse_each do |name|
        dependent = @loaded.keys.find { |file| @loaded.fetch(file).first == name }
        return false if dependent && !retire(dependent)
      end
      @kernel.unload(existing.first)
      @loaded.delete(path)
      true
    rescue Kernel::PluginError => error
      warn_once(path, error.message)
      false
    end

    def update(path)
      raise ArgumentError, "expected a regular, non-linked file" unless File.realpath(path) == path && File.file?(path)

      source = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        raise ArgumentError, "expected a regular file" unless file.stat.file?

        file.read
      end
      digest = Digest::SHA256.hexdigest(source)
      return if @loaded[path]&.last == digest

      failed = @failed[path]
      if failed && failed.first == digest
        service = failed.last
        return unless service && @kernel.service?(service)
      end
      return unless retire(path)

      @loaded[path] = [project(path, source), digest]
      @failed.delete(path)
      @warned.delete(path)
    rescue Errno::ENOENT, Errno::EACCES => error
      retire(path)
      warn_once(path, error.is_a?(Errno::ENOENT) ? "file not found" : "permission denied")
    rescue StandardError, ScriptError => error
      retire(path)
      # A service missing now can be available again without a consumer edit.
      cause = error.cause
      missing = cause.name if cause.is_a?(Plugin::MissingService)
      @failed[path] = [digest, missing] if digest
      warn_once(path, error.message)
    end

    def evaluate(path, source)
      scope = Module.new
      result = scope.module_eval(source, path, 1)
      return result if result.is_a?(Block)

      stem = File.basename(path, ".rb")
      stem = File.basename(File.dirname(path)) if stem == "mod"
      name = stem.split("_").map(&:capitalize).join
      scope.const_get(name, false).new
    end

    def warn_once(path, message)
      return if @warned[path] == message

      @warned[path] = message
      @choice.say("Warning: plugin #{Profile.printable(path)}: #{Profile.printable(message)}")
    end
  end
end
