# frozen_string_literal: true

module TLRuby
  module Session
    # The git branch a directory is on, read from the repository's own files so
    # that no program has to be started. Pi does not record it in a session.
    module GitBranch
      # A HEAD or a .git file is one short line.
      LIMIT = 4096
      HEAD = %r{\Aref: refs/heads/(\S+)}

      # The branch of the repository +directory+ is in, or nil outside one, on a
      # detached HEAD and where the files cannot be read.
      def self.of(directory)
        dot = find(File.expand_path(directory)) or return
        git = File.directory?(dot) ? dot : linked(dot)
        name = git && read(File.join(git, "HEAD"))&.[](HEAD, 1)
        name&.scrub
      end

      # The .git of +directory+ or of the nearest one above it.
      def self.find(directory)
        loop do
          dot = File.join(directory, ".git")
          return dot if File.exist?(dot)

          above = File.dirname(directory)
          return if above == directory

          directory = above
        end
      end

      # Where the .git file of a worktree or a submodule points.
      def self.linked(dot)
        target = read(dot)&.[](/\Agitdir: (.+?)\r?$/, 1)
        target && File.expand_path(target, File.dirname(dot))
      end

      # A branch is only said of a session, so one that cannot be read is none.
      def self.read(path)
        File.binread(path, LIMIT).to_s.force_encoding(Encoding::UTF_8).scrub if File.file?(path)
      rescue SystemCallError
        nil
      end

      private_class_method :find, :linked, :read
    end
  end
end
