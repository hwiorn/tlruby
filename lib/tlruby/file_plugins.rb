# frozen_string_literal: true

require "digest"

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
      @warned = {} #: Hash[String, String]
      # Plugins supplied by the caller have already registered their tools.
      # Only built-ins belong to the fixed table in CLI::Choice#tools.
      @existing = Config::TOOLS
    end

    def refresh
      files = discover
      (@loaded.keys - files).reverse_each { |path| retire(path) }
      files.each { |path| update(path) }
      @names.replace(@choice.tools(@kernel.tools.map(&:name) - @existing))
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
      return unless retire(path)

      plugin = evaluate(path, source)
      name = plugin.name
      raise ArgumentError, "invalid plugin name" unless name.is_a?(String) && !name.strip.empty?

      @kernel.load(plugin)
      @loaded[path] = [name, digest]
      @warned.delete(path)
    rescue Errno::ENOENT, Errno::EACCES => error
      retire(path)
      warn_once(path, error.is_a?(Errno::ENOENT) ? "file not found" : "permission denied")
    rescue StandardError, ScriptError => error
      retire(path)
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
