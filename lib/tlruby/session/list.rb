# frozen_string_literal: true

# Which sessions are listed and what is told of each follows Pi's session
# manager and selector (packages/coding-agent/src/core/session-manager.ts and
# modes/interactive/components/session-selector.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "shellwords"
require_relative "store"

module TLRuby
  module Session
    # The sessions of a folder, newest first, read a few at a time. Only what a
    # list shows is taken from each file: its header, its name, its first
    # message and how many messages it has, which are counted without being
    # parsed.
    class List
      # What a list shows of one session.
      class Info
        # @dynamic path, id, cwd, name, first_message, modified, messages
        attr_reader :path, :id, :cwd, :name, :first_message, :modified, :messages

        def initialize(path:, id:, cwd:, name:, first_message:, modified:, messages:)
          @path = path
          @id = id
          @cwd = cwd
          @name = name
          @first_message = first_message
          @modified = modified
          @messages = messages
        end

        def title = @name || @first_message || "(no messages)"
      end

      # How a line starts that tlruby and Pi write for an entry of that type.
      # A newline in a text is written escaped, so a match is a line's start.
      MESSAGE = "\n{\"type\":\"message\","
      NAME = "\n{\"type\":\"session_info\","
      # The characters of a first message or a name that are kept.
      TITLE_LIMIT = 200
      # How much of an id is shown when that is enough.
      SHORT_ID = 8
      # An id that reads as one word after --resume.
      TYPED_ID = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

      # +time+ as Pi shows how long ago it was.
      def self.age(time, now)
        minutes = ((now - time) / 60).floor
        return "now" if minutes < 1
        return "#{minutes}m" if minutes < 60
        return "#{minutes / 60}h" if minutes < 1440

        days = minutes / 1440
        return "#{days}d" if days < 7
        return "#{days / 7}w" if days < 30

        days < 365 ? "#{days / 30}mo" : "#{days / 365}y"
      end

      # The number of files in the folder, and of those that are no session.
      # @dynamic total, broken
      attr_reader :total, :broken

      # With +cwd+, only the sessions of that folder's work are listed.
      def initialize(folder, cwd: nil)
        @cwd = cwd
        @broken = 0
        @waiting = files(folder)
        @total = @waiting.size + @broken
      end

      # The file of the session +argument+ names: a file path, a full or partial
      # id, or the exact name of a session of this folder. An id is looked up as
      # --session looks it up, but one that several sessions fit is refused.
      def self.find(argument, home:, cwd:, folder: nil)
        return file_at(argument, cwd) if argument.match?(Store::PATH)

        # As in Store.find, a folder the user chose holds the sessions of every
        # directory, and only those of this one count.
        sessions = new(folder || Store.folder(home, cwd), cwd: (cwd if folder)).all
        matches = matching(sessions, argument)
        return elsewhere(argument, home, cwd, folder) if matches.empty?
        raise Error, several(argument, matches) if matches.size > 1

        matches.fetch(0).path
      end

      # The command that opens +session+ again, or nil for one with nothing said
      # in it or no file. +folder+ is where --resume looks from the directory
      # tlruby was started in; a session elsewhere is named by its path.
      def self.command_to_reopen(session, folder:)
        path = session.path
        return unless path && spoken?(session.entries) && File.file?(path)

        name = short_id(session.id, path, folder) || Shellwords.escape(path)
        printable("tlruby --resume #{name}")
      end

      def self.file_at(argument, cwd)
        path = File.expand_path(argument, cwd)
        raise Error, "No session file at #{printable(path)}" unless File.file?(path)

        path
      end

      def self.matching(sessions, argument)
        [->(one) { one.id == argument }, ->(one) { one.id.start_with?(argument) },
         ->(one) { one.name == argument }].each do |fits|
          found = sessions.select(&fits)
          return found unless found.empty?
        end
        []
      end

      # No session of this folder fits: what --session says of that is said.
      def self.elsewhere(argument, home, cwd, folder)
        Store.find(argument, home: home, cwd: cwd, folder: folder)
      rescue Error => error
        raise Error, error.message.lines.map { |line| printable(line.chomp) }.join("\n")
      end

      def self.several(argument, matches)
        listed = matches.map { |one| "  #{printable(one.id)}  #{printable(one.title.to_s)}" }
        ["Several sessions match '#{printable(argument)}'. Give more of the id:", *listed].join("\n")
      end

      def self.spoken?(entries)
        entries.any? do |entry|
          said = entry["message"]
          said.is_a?(Hash) && %w[user assistant].include?(said["role"])
        end
      end

      # The start of +id+ when it means this session alone, else all of it; nil
      # when the id would not be found from +folder+ or cannot be typed.
      def self.short_id(id, path, folder)
        return unless folder && File.directory?(folder) && File.dirname(path) == File.realpath(folder)
        return unless id.match?(TYPED_ID) && !id.match?(Store::PATH)

        short = id[0, SHORT_ID].to_s
        new(folder).all.count { |one| one.id.start_with?(short) } == 1 ? short : id
      end

      # Text from a file or the command line, with nothing that moves a terminal.
      def self.printable(text) = text.scrub.gsub(/[[:cntrl:]]/, " ")

      private_class_method :file_at, :matching, :elsewhere, :several, :spoken?, :short_id, :printable

      def done? = @waiting.empty?

      # The sessions of the next +count+ files.
      def read(count)
        @waiting.shift(count).filter_map { |path, modified| info(path, modified) }
      end

      def all = read(@waiting.size)

      private

      # [path, time of the last change] of every session file, newest first.
      def files(folder)
        names = Dir.children(folder).select { |name| name.end_with?(".jsonl") }
        found = names.filter_map { |name| file(File.join(folder, name)) }
        found.sort_by { |path, modified| [-modified.to_r, path] }
      rescue Errno::ENOENT
        []
      rescue SystemCallError => error
        raise Error, "Cannot read the session folder #{folder}: #{error.message}"
      end

      def file(path)
        stat = File.stat(path)
        return [path, stat.mtime] if stat.file?

        @broken += 1
        nil
      rescue SystemCallError
        @broken += 1
        nil
      end

      def info(path, modified)
        data = File.binread(path)
        header = header(data)
        unless header
          @broken += 1
          return
        end
        cwd = header["cwd"]
        return if @cwd && cwd != @cwd

        Info.new(path: path, id: header.fetch("id").to_s, cwd: cwd.to_s, name: name(data),
                 first_message: first_message(data), modified: modified, messages: count(data))
      rescue SystemCallError
        @broken += 1
        nil
      end

      # The header, which is the first line that can be read, as Store takes it.
      def header(data)
        data.each_line do |line|
          entry = parse(line)
          next unless entry

          return entry["type"] == "session" && entry["id"].is_a?(String) ? entry : nil
        end
        nil
      end

      def parse(line) = Entry.parse(line.dup.force_encoding(Encoding::UTF_8).scrub)

      # The line that starts after the newline at +at+.
      def line_after(data, at)
        stop = data.index("\n", at + 1) || data.bytesize
        data.byteslice(at + 1, stop - at - 1).to_s
      end

      def count(data)
        found = 0
        at = 0
        while (at = data.index(MESSAGE, at))
          found += 1
          at += 1
        end
        found
      end

      # The newest name, which may take one away.
      def name(data)
        at = data.bytesize
        while (at = data.rindex(NAME, at))
          entry = parse(line_after(data, at))
          return titled(entry["name"]) if entry

          break if at.zero?

          at -= 1
        end
        nil
      end

      def first_message(data)
        at = 0
        while (at = data.index(MESSAGE, at))
          line = line_after(data, at)
          at += 1
          next unless line.include?("\"role\":\"user\"")

          said = said(parse(line))
          return said if said
        end
        nil
      end

      # What the user said in +entry+, or nil when it is someone else's or empty.
      def said(entry)
        message = entry && entry["message"]
        return unless message.is_a?(Hash) && message["role"] == "user"

        content = message["content"]
        return titled(content) unless content.is_a?(Array)

        titled(content.filter_map { |block| block["text"] if block.is_a?(Hash) && block["type"] == "text" }.join(" "))
      end

      # The start of +text+ on one line, or nil when there is nothing in it.
      def titled(text)
        return unless text.is_a?(String)

        line = text.scrub("")[0, TITLE_LIMIT * 4].to_s.split.join(" ")[0, TITLE_LIMIT].to_s
        line unless line.empty?
      end
    end
  end
end
