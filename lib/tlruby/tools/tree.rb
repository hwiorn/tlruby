# frozen_string_literal: true

require_relative "glob"

module TLRuby
  module Tools
    # Walks a directory the way rg and fd do, for when they are not installed:
    # hidden files included, links not followed, and what git ignores left out.
    #
    # Ignore rules come from .gitignore files and .git/info/exclude. A global
    # excludes file, .ignore, .rgignore and .fdignore are not read.
    class Tree
      # One line of an ignore file.
      class Rule
        # @dynamic negated
        attr_reader :negated

        # Returns nil for a comment, a blank line or a glob that does not parse,
        # which git passes over too.
        def self.parse(line)
          line = line.delete_suffix("\n").delete_suffix("\r").sub(/(?<!\\) +\z/, "")
          return if line.empty? || line.start_with?("#")

          negated = line.start_with?("!")
          line = line.delete_prefix("!")
          directories = line.end_with?("/")
          line = line.delete_suffix("/")
          # A slash anywhere but at the end ties the rule to its own folder.
          pattern = line.include?("/") ? line.delete_prefix("/") : "**/#{line}"
          new(Glob.regexp(pattern), negated: negated, directories: directories)
        rescue Glob::Invalid
          nil
        end

        def initialize(pattern, negated:, directories:)
          @pattern = pattern
          @negated = negated
          @directories = directories
        end

        def match?(path, directory) = (directory || !@directories) && @pattern.match?(path)
      end

      # One entry found: its path on disk, the path under the root as text, and
      # what it is.
      class Entry
        # @dynamic path, relative, stat
        attr_reader :path, :relative, :stat

        def initialize(path, relative, stat)
          @path = path
          @relative = relative
          @stat = stat
        end
      end

      # The rules that hold in one folder: those of each folder above it, and
      # whether it is inside a repository.
      class Scope
        # @dynamic layers, repository
        attr_reader :layers, :repository

        def initialize(layers, repository)
          @layers = layers
          @repository = repository
        end
      end

      # What could not be read, in rg's words.
      # @dynamic errors
      attr_reader :errors

      # With +need_repository+, .gitignore counts only inside a git repository,
      # as rg has it; without, everywhere, as Pi runs fd.
      def initialize(root, need_repository:)
        @root = root
        @need_repository = need_repository
        @errors = [] #: Array[String]
      end

      # Yields every entry below the root that git does not ignore, a folder
      # before what is in it, names in order. +override+ is asked first and may
      # answer :include or :exclude.
      def each(override = nil, &block)
        walk(@root, "", outer_scope, override, &block)
      end

      private

      # What the folders above the root say.
      def outer_scope
        above = [] #: Array[String]
        folder = @root
        above.unshift(folder = File.dirname(folder)) until File.dirname(folder) == folder
        scope = above.reduce(Scope.new([], false)) { |outer, path| enter(outer, path) }
        enter(scope, @root)
      end

      def enter(scope, folder)
        repository = scope.repository
        layers = scope.layers
        if File.exist?(File.join(folder, ".git"))
          # The rules of an outer repository stop at an inner one.
          repository = true
          layers = [] #: Array[[String, Array[Rule]]]
          layers = add(layers, folder, File.join(folder, ".git/info/exclude"))
        end
        layers = add(layers, folder, File.join(folder, ".gitignore")) if repository || !@need_repository
        Scope.new(layers, repository)
      end

      def add(layers, folder, file)
        return layers unless File.file?(file) && File.readable?(file)

        rules = File.binread(file).force_encoding(Encoding::UTF_8).scrub.each_line.filter_map { |line| Rule.parse(line) }
        rules.empty? ? layers : [*layers, [folder, rules]]
      end

      # The last rule that names the path decides, those of inner folders last.
      def ignored?(scope, path, directory)
        scope.layers.reverse_each do |folder, rules|
          inside = path.byteslice(folder.chomp("/").bytesize + 1, path.bytesize).to_s.scrub
          rule = rules.reverse_each.find { |candidate| candidate.match?(inside, directory) }
          return !rule.negated if rule
        end
        false
      end

      def walk(folder, prefix, scope, override, &block)
        names(folder).each do |name|
          path = File.join(folder, name)
          stat = File.lstat(path)
          relative = "#{prefix}#{name.scrub}"
          verdict = override&.call(relative, stat.directory?)
          next if verdict == :exclude || (verdict != :include && ignored?(scope, path, stat.directory?))

          block.call(Entry.new(path, relative, stat))
          walk(path, "#{relative}/", enter(scope, path), override, &block) if stat.directory?
        rescue Errno::ENOENT
          # Removed while the walk was under way.
          next
        end
      end

      def names(folder)
        Dir.children(folder).sort
      rescue SystemCallError => error
        @errors << "#{folder.scrub}: #{SystemCallError.new(nil, error.errno).message} (os error #{error.errno})"
        []
      end
    end
  end
end
