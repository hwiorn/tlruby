# frozen_string_literal: true

require "digest/sha2"

module TLRuby
  module Tools
    # Only pages actually delivered to this conversation count towards a whole read.
    class FileHistory
      REFUSED = "The file may have changed. Read the whole file before replacing it."
      Revision = Data.define(:device, :inode, :digest)
      Page = Data.define(:path, :revision, :first, :last, :total, :text)

      def initialize
        @pages = {} #: Hash[String, Array[Page]]
        @lock = Mutex.new
      end

      def self.revision(file, digest)
        stat = file.stat
        Revision.new(stat.dev, stat.ino, digest)
      end

      def self.current(path)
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
          pages = @pages[page.path] ||= []
          pages.clear unless pages.first&.revision == page.revision
          pages.reject! { |old| old.first >= page.first && old.last <= page.last }
          pages << page
        end
      end

      def known?(path, revision)
        @lock.synchronize do
          pages = @pages[path]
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
        @lock.synchronize { @pages.key?(path) && @pages.fetch(path).first&.revision != revision }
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

      def wrote(path, content)
        current = FileHistory.current(path)
        return unless current && current.digest == Digest::SHA256.hexdigest(content)

        record(Page.new(path, current, 0, 1, 1, ""))
      end
    end
  end
end
