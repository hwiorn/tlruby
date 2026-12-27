# frozen_string_literal: true

# The two forms, their choice by the ending, the new header over a chain of
# parents and the look for `~` follow Pi (packages/coding-agent/src/core/
# session-export.ts, core/export-html/index.ts and utils/paths.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "fileutils"
require "securerandom"
require_relative "../key_mask"
require_relative "../modes/print"
require_relative "entry"
require_relative "journal"
require_relative "export/page"
require_relative "migrate"

module TLRuby
  module Session
    # The current branch of a session in a file of the user's: a page to read,
    # or a session file that opens again. The keys tlruby knows are taken out,
    # only the owner can read the file, and no file that is there is replaced.
    module Export
      NOTHING = "Nothing to export yet: nothing has been said in this session"
      ADVICE = "The API keys tlruby knows were taken out; other secrets stay. " \
               "Look at the file before you give it to someone."

      # What keeps the file from being written, said in one line.
      class Error < TLRuby::Session::Error
      end

      # What a session holds when it is asked to be written: its header, all
      # its entries and the current branch. What is said later is not in it.
      Source = Data.define(:header, :entries, :branch)

      def self.snapshot(session) = Source.new(header: session.header, entries: session.entries.dup,
                                              branch: session.branch)

      # A session file, read without writing or locking it.
      def self.read(path, warnings:)
        unreadable = [] #: Array[Integer]
        records = File.binread(path).each_line.with_index(1).filter_map do |line, number|
          next if line.match?(/\A\s*\z/n)

          record = Entry.parse(line.force_encoding(Encoding::UTF_8).scrub)
          unreadable << number unless record
          record
        end
        header = records.first
        unless header && header["type"] == "session" && header["id"].is_a?(String)
          raise Error, "Session file is not a valid tlruby session: #{shown(path)}"
        end

        warnings.puts skipped(path, unreadable) unless unreadable.empty?
        Migrate.call(records)
        entries = records.drop(1).select { |one| one["type"] != "session" && one["id"].is_a?(String) }
        Journal.memory(entries).restore(entries, warnings)
        Source.new(header: header, entries: entries, branch: Entry.branch(entries, entries.last&.fetch("id")))
      rescue SystemCallError => error
        raise Error, "Cannot read #{shown(path)}: #{reason(error)}"
      end

      def self.skipped(path, lines)
        several = "s" if lines.size > 1
        "warning: skipped #{lines.size} unreadable line#{several} in #{shown(path)} " \
          "(line#{several} #{lines.first(10).join(", ")}#{", ..." if lines.size > 10})"
      end

      # Where to write: the path that was given, or a name made of the date, the
      # time and the start of the session's id, in +cwd+.
      def self.target(given, cwd:, home:, id:, at: Time.now)
        if given.nil? || given.empty?
          short = id.scan(/[A-Za-z0-9]/).first(8).join
          return File.join(cwd, "tlruby-session-#{at.strftime("%Y-%m-%d-%H%M%S")}-#{short}.html")
        end

        unless given.end_with?(".html", ".jsonl")
          raise Error, "Cannot export to #{shown(given)}: give a name that ends in .html or .jsonl"
        end

        File.absolute_path(given.sub(%r{\A~(?=/|\z)}) { home }, cwd)
      end

      # What is said of a file that was written.
      def self.advice(path) = "Session exported to: #{shown(path)}\n#{ADVICE}"

      # Writes +source+ to +path+ as its ending says. +pause+ is called now and
      # then while the text is made, so that others can have a turn.
      def self.write(source, path, pause: -> {})
        free!(path)
        raise Error, NOTHING unless said?(source.branch)

        hide = mask
        content = if path.end_with?(".jsonl")
                    jsonl(source, hide, pause)
                  else
                    name = source.entries.reverse_each.find { |one| one["type"] == "session_info" }
                    entries = source.branch.map do |entry|
                      pause.call
                      hide.call(entry)
                    end
                    Page.render(hide.call(source.header), hide.call(name && name["name"]), entries, pause: pause)
                  end
        apart { place(path, content) }
      end

      def self.free!(path)
        if File.symlink?(path) then raise taken(path, "is a symbolic link")
        elsif File.directory?(path) then raise taken(path, "is a folder")
        elsif File.exist?(path) then raise taken(path, "already exists")
        end
      end

      def self.said?(branch)
        branch.any? do |entry|
          case entry["type"]
          when "message" then entry.dig("message", "role") != "system"
          when "custom_message", "compaction", "branch_summary" then true
          else false
          end
        end
      end

      # A session file of one branch: a new header without the source of a fork,
      # and each entry the child of the one before it.
      def self.jsonl(source, mask, pause)
        header = { "type" => "session", "version" => Entry::VERSION, "id" => source.header["id"],
                   "timestamp" => Entry.timestamp, "cwd" => source.header["cwd"],
                   "gitBranch" => source.header["gitBranch"] }.compact
        parent = nil #: String?
        # Rebuild links only from records that survive selection and masking.
        entries = [*source.branch, *from_elsewhere(source)].map do |entry|
          pause.call
          shown = mask.call(entry).merge("parentId" => parent)
          parent = shown["id"]
          shown
        end
        journal = Journal.memory(entries)
        lines = entries.map.with_index { |entry, i| Entry.line(journal.pack(entry, i)) }
        [Entry.line(mask.call(header)), *lines].join
      end

      # The name and the labels belong to the conversation also when they were
      # given on another branch.
      def self.from_elsewhere(source)
        on = source.branch.to_h { |entry| [entry["id"], true] }
        named = source.entries.reverse_each.find { |entry| entry["type"] == "session_info" }
        source.entries.select do |entry|
          !on[entry["id"]] && (entry.equal?(named) || (entry["type"] == "label" && on[entry["targetId"]]))
        end
      end

      # What takes the known keys out of every text of an entry.
      def self.mask
        keys = KeyMask::SHARED.values
        return ->(value) { value } if keys.empty?

        found = Regexp.union(keys)
        ->(value) { masked(value, found) }
      end

      def self.masked(value, found)
        case value
        when String then hidden(value, found)
        when Array then value.map { |one| masked(one, found) }
        when Hash then value.to_h { |key, one| [masked(key, found), masked(one, found)] }
        else value
        end
      end

      # A key that terminal sequences cut in two is a key all the same.
      def self.hidden(text, found)
        kept = text.b.gsub(found, KeyMask::HIDDEN).force_encoding(text.encoding)
        bare = Modes::Print.clean(kept).b
        bare.match?(found) ? bare.gsub(found, KeyMask::HIDDEN).force_encoding(Encoding::UTF_8) : kept
      end

      # In a thread of its own, so that a slow disk holds up nothing else. Who
      # is stopped meanwhile still waits for the file to be whole or gone.
      def self.apart
        writer = Thread.new do
          yield
          nil
        rescue StandardError => error
          error
        end
        begin
          failed = writer.value
          raise failed if failed
        ensure
          writer.join
        end
      end

      # Whole or not at all: written beside +path+, then given its name in a way
      # that never takes the place of another file.
      def self.place(path, content)
        partial = File.join(File.dirname(path), ".tlruby-export-#{SecureRandom.hex(8)}")
        begin
          File.open(partial, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |file|
            file.write(content)
            file.fsync
          end
          claim(partial, path)
        ensure
          FileUtils.rm_f(partial)
        end
      rescue SystemCallError => error
        raise Error, "Cannot write #{shown(path)}: #{reason(error)}"
      end

      def self.claim(partial, path)
        File.link(partial, path)
      rescue Errno::EEXIST
        raise taken(path, "already exists")
      rescue Errno::EPERM, Errno::ENOTSUP, Errno::EOPNOTSUPP, Errno::ENOSYS
        # A file system without hard links: the name is taken first by an empty
        # file of our own, which the whole one then replaces.
        File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600).close
        begin
          File.rename(partial, path)
        rescue SystemCallError
          FileUtils.rm_f(path)
          raise
        end
      end

      def self.taken(path, kind) = Error.new("#{shown(path)} #{kind}; export writes only new files. Give another name.")

      def self.shown(path) = Modes::Print.clean(path.dup.force_encoding(Encoding::UTF_8)).tr("\n\t", "  ")

      def self.reason(error) = SystemCallError.new(nil, error.errno).message

      private_class_method :skipped, :free!, :said?, :jsonl, :from_elsewhere, :masked, :hidden, :apart,
                           :place, :claim, :taken, :shown, :reason
    end
  end
end
