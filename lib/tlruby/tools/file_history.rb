# frozen_string_literal: true

require "digest/sha2"

module TLRuby
  module Tools
    # Only pages actually delivered to this conversation count towards a whole read.
    class FileHistory
      REFUSED = "The file may have changed. Read the whole file before replacing it."
      Revision = Data.define(:device, :inode, :digest)
      Page = Data.define(:path, :revision, :first, :last, :total, :text, :target) do
        # @implements Page
        def initialize(path:, revision:, first:, last:, total:, text:, target: path)
          super
        end
      end

      def initialize
        @pages = {} #: Hash[[Integer, Integer], Array[Page]]
        @seen = {} #: Hash[String, bool]
        @lock = Mutex.new
      end

      def self.revision(file, digest)
        stat = file.stat
        Revision.new(stat.dev, stat.ino, digest)
      end

      def self.current(path)
        return nil if File.pipe?(path)

        File.open(path, File::RDONLY | File::NONBLOCK) do |file|
          raise REFUSED unless file.stat.file?

          file.binmode
          digest = Digest::SHA256.new
          while (part = file.read(65_536))
            digest.update(part)
          end
          revision(file, digest.hexdigest)
        end
      rescue Errno::ENOENT
        nil
      end

      def record(page)
        @lock.synchronize do
          @seen[page.path] = @seen[page.target] = true
          revision = page.revision
          pages = @pages[[revision.device, revision.inode]] ||= []
          pages.clear unless pages.first&.revision == revision
          # A later partial read cannot undo a whole read or our own write.
          next if pages.any? { |old| old.first.zero? && old.last >= old.total }
          pages.reject! { |old| old.first >= page.first && old.last <= page.last }
          pages << page
        end
      end

      # An opened file may have many names. Only its identity and bytes
      # authorize replacement; a spelling is useful only for stale warnings.
      def known?(_path, revision)
        @lock.synchronize do
          pages = @pages[[revision.device, revision.inode]]
          next false unless pages && pages.first&.revision == revision

          covered = 0
          pages.sort_by(&:first).each do |page|
            break if page.first > covered

            covered = page.last if page.last > covered
          end
          covered >= pages.fetch(0).total
        end
      end

      def stale?(path, revision)
        target = File.realpath(path)
        @lock.synchronize do
          pages = @pages[[revision.device, revision.inode]]
          pages ? pages.first&.revision != revision : @seen.key?(path) || @seen.key?(target)
        end
      end

      def writing(path, revision)
        raise REFUSED if revision && !known?(path, revision)

        confirm(path, revision)
      end

      def confirm(path, revision)
        lambda do |held|
          raise REFUSED unless FileHistory.current(path) == revision
          if held && revision
            stat = held.stat
            raise REFUSED unless stat.dev == revision.device && stat.ino == revision.inode
          end
        end
      end

      # As with a read, only delivery can promote a successful change. A hook
      # may still replace its result, fail the call or remove the acknowledgement.
      def written(path, content, published, message)
        current = FileHistory.current(path)
        return unless current && current.device == published.stat.dev && current.inode == published.stat.ino
        return unless current.digest == Digest::SHA256.hexdigest(content)

        Page.new(path, current, 0, 1, 1, Digest::SHA256.hexdigest(message), published.path)
      end
    end
  end
end
