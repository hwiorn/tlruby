# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"

module TLRuby
  module Mods
    # Opt-in workspace snapshot mod using an isolated GIT_INDEX_FILE so the
    # user's own git index and HEAD are never modified. Exposes /undo and /redo.
    class Snapshot
      NAME = "snapshot"
      DEFAULT_MAX = 50

      class Point
        # @dynamic id, tree, label
        attr_reader :id, :tree, :label

        def initialize(id:, tree:, label:)
          @id = id
          @tree = tree
          @label = label
        end
      end

      # @dynamic cwd, undo_stack, redo_stack
      attr_reader :cwd, :undo_stack, :redo_stack

      def initialize(cwd: Dir.pwd, enabled: false, max_snapshots: DEFAULT_MAX)
        @cwd = File.expand_path(cwd)
        @enabled = enabled
        @max_snapshots = max_snapshots
        @undo_stack = [] #: Array[Point]
        @redo_stack = [] #: Array[Point]
        @seq = 0
        @index_dir = nil #: String?
      end

      def name = NAME

      def enabled? = @enabled

      def git_workspace?
        @git_workspace = File.directory?(File.join(@cwd, ".git")) || File.file?(File.join(@cwd, ".git")) if @git_workspace.nil?
        @git_workspace == true
      end

      def apply(context)
        return unless @enabled

        context.service("snapshot", self)
        context.command("undo", description: "Restore workspace to previous turn snapshot") { undo }
        context.command("redo", description: "Reapply undone workspace snapshot") { redo_last }
        context.on_dispose { cleanup! }
      end

      # Captures the current workspace state into git's object store without
      # modifying the user's real .git/index.
      def capture(label: "turn")
        return nil unless git_workspace?

        tree = write_tree
        return nil unless tree

        @seq += 1
        point = Point.new(id: "snap-#{@seq}", tree: tree, label: label)
        @undo_stack << point
        @undo_stack.shift while @undo_stack.size > @max_snapshots
        @redo_stack.clear
        point
      end

      def undo
        return "Snapshot unavailable: not a git workspace." unless git_workspace?
        return "Nothing to undo." if @undo_stack.empty?

        current_tree = write_tree
        target = @undo_stack.pop
        return "Nothing to undo." unless target

        ok = restore_tree(target.tree)
        unless ok
          @undo_stack << target
          return "Failed to restore snapshot #{target.id}."
        end

        if current_tree
          @seq += 1
          @redo_stack << Point.new(id: "snap-#{@seq}", tree: current_tree, label: "redo")
        end
        "Restored snapshot #{target.id} (#{target.label})."
      end

      def redo_last
        return "Snapshot unavailable: not a git workspace." unless git_workspace?
        return "Nothing to redo." if @redo_stack.empty?

        current_tree = write_tree
        target = @redo_stack.pop
        return "Nothing to redo." unless target

        ok = restore_tree(target.tree)
        unless ok
          @redo_stack << target
          return "Failed to reapply snapshot #{target.id}."
        end

        if current_tree
          @seq += 1
          @undo_stack << Point.new(id: "snap-#{@seq}", tree: current_tree, label: "undo")
        end
        "Reapplied snapshot #{target.id}."
      end

      def cleanup!
        dir = @index_dir
        return unless dir

        FileUtils.rm_rf(dir)
        @index_dir = nil
      end

      private

      def isolated_env
        dir = @index_dir ||= Dir.mktmpdir("tlruby-snap")
        { "GIT_INDEX_FILE" => File.join(dir, "index") }
      end

      def write_tree
        env = isolated_env
        _o, _e, add_st = Open3.capture3(env, "git", "-C", @cwd, "add", "-A")
        return nil unless add_st.success?

        out, _err, tree_st = Open3.capture3(env, "git", "-C", @cwd, "write-tree")
        return nil unless tree_st.success?

        out.strip
      rescue SystemCallError
        nil
      end

      def restore_tree(tree_hash)
        env = isolated_env
        current_files = tracked_files(env)
        _o1, _e1, st1 = Open3.capture3(env, "git", "-C", @cwd, "read-tree", tree_hash)
        return false unless st1.success?

        target_files = tracked_files(env)
        (current_files - target_files).each do |rel|
          full = File.expand_path(rel, @cwd)
          File.delete(full) if full.start_with?("#{@cwd}/") && (File.file?(full) || File.symlink?(full))
        end

        _o2, _e2, st2 = Open3.capture3(env, "git", "-C", @cwd, "checkout-index", "-a", "-f")
        st2.success? == true
      rescue SystemCallError
        false
      end

      def tracked_files(env)
        out, _err, st = Open3.capture3(env, "git", "-C", @cwd, "ls-files", "-z")
        return [] unless st.success?

        out.split("\0")
      end
    end
  end
end
