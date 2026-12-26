# frozen_string_literal: true

# Which sessions are listed and what is told of each follows Pi's session
# manager and selector (packages/coding-agent/src/core/session-manager.ts and
# modes/interactive/components/session-selector.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "shellwords"
require "time"
require_relative "../key_mask"
require_relative "../skill_call"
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
        # @dynamic path, id, cwd, name, first_message, modified, messages, created
        attr_reader :path, :id, :cwd, :name, :first_message, :modified, :messages, :created

        def initialize(path:, id:, cwd:, name:, first_message:, modified:, messages:, created:)
          @path = path
          @id = id
          @cwd = cwd
          @name = name
          @first_message = first_message
          @modified = modified
          @messages = messages
          @created = created
        end

        def title = @name || @first_message || "(no messages)"
      end

      # How a line starts that tlruby and Pi write for an entry of that type.
      # A newline in a text is written escaped, so a match is a line's start.
      MESSAGE = "\n{\"type\":\"message\","
      NAME = "\n{\"type\":\"session_info\","
      SHELL = "\"role\":\"bashExecution\""
      # The characters of a first message or a name that are kept.
      TITLE_LIMIT = 200
      # How much of an id is shown when that is enough.
      SHORT_ID = 8
      # An id that reads as one word after --resume.
      TYPED_ID = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/
      # How the name of a session file starts: when the session was made.
      MADE = /\A\d{4}-\d\d-\d\dT\d\d-\d\d-\d\d-\d{3}Z/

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

      # With +cwd+, only the sessions of that folder's work are listed. With
      # +nested+, +folder+ holds the folders of the sessions. +order+ is :used,
      # the last used first, or :created, the last made first. A first message
      # that called a skill is told as the line that was typed, which +taken+,
      # whether "/name" is not the skill's, is needed for.
      def initialize(folder, cwd: nil, nested: false, order: :used, taken: CommandNames::CORE)
        @cwd = cwd
        @taken = taken
        @broken = 0
        found = nested ? subfolders(folder).flat_map { |one| readable(one) } : files(folder)
        @waiting = sorted(found, order)
        @total = @waiting.size + @broken
      end

      # The sessions to choose from: those of +cwd+'s work, or of every folder.
      # +folder+ holds this folder's or, when the user +chosen+ it, everyone's.
      def self.browse(folder, cwd:, chosen:, everywhere: false, order: :used, taken: CommandNames::CORE)
        nested = everywhere && !chosen
        new(nested ? File.dirname(folder) : folder, cwd: (cwd unless everywhere), nested: nested, order: order,
                                                    taken: taken)
      end

      # The file of the session +argument+ names: a file path, a full or partial
      # id, or the exact name of a session of this folder. An id is looked up as
      # --session looks it up, but one that several sessions fit is refused.
      def self.find(argument, home:, cwd:, folder: nil, agent: nil)
        return file_at(argument, cwd) if argument.b.match?(Store::PATH)

        # As in Store.find, a folder the user chose holds the sessions of every
        # directory, and only those of this one count.
        sessions = new(folder || Store.folder(home, cwd, agent: agent), cwd: (cwd if folder)).all
        matches = matching(sessions, argument)
        return elsewhere(argument, home: home, cwd: cwd, folder: folder, agent: agent) if matches.empty?
        raise Error, several(argument, matches) if matches.size > 1

        matches.fetch(0).path
      end

      # The command that opens +session+ again, or nil for one with nothing said
      # in it or no file. +folder+ is where --resume looks from the directory
      # tlruby was started in; a session elsewhere is named by its path.
      # +profile+ is Profile#reopen_arguments.
      def self.command_to_reopen(session, folder:, profile: nil)
        path = session.path
        return unless path && spoken?(session.entries) && File.file?(path)

        name = short_id(session.id, path, folder) || Shellwords.escape(path)
        printable(["tlruby", profile, "--resume", name].compact.join(" "))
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
      def self.elsewhere(argument, home:, cwd:, folder:, agent:)
        Store.find(argument, home: home, cwd: cwd, folder: folder, agent: agent)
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

      # The sessions of the next +count+ files. A file that is +known+ and has
      # not changed since is not read again.
      def read(count, known: {})
        @waiting.shift(count).filter_map do |path, modified|
          seen = known[path]
          next info(path, modified) unless seen && seen.modified == modified

          seen if !@cwd || seen.cwd == @cwd
        end
      end

      def all = read(@waiting.size)

      private

      # [path, time of the last change] of every session file in +folder+.
      def files(folder)
        names = children(folder).select { |name| name.end_with?(".jsonl") }
        names.filter_map { |name| file(File.join(folder, name)) }
      end

      def subfolders(folder)
        children(folder).map { |name| File.join(folder, name) }.select { |path| File.directory?(path) }
      end

      # The files of one of everyone's folders, none when it cannot be read.
      def readable(folder)
        files(folder)
      rescue Error
        []
      end

      def children(folder)
        Dir.children(folder)
      rescue Errno::ENOENT
        []
      rescue SystemCallError => error
        raise Error, "Cannot read the session folder #{folder}: #{error.message}"
      end

      def sorted(found, order)
        return found.sort_by { |path, modified| [-modified.to_r, path] } if order == :used

        found.sort_by { |path, modified| [made(path, modified), path] }.reverse
      end

      # When the session of +path+ was made, as Pi names its files: from the
      # name, else from the header, else the time of the last change.
      def made(path, modified)
        # A name need not be UTF-8, so it is matched as bytes.
        named = File.basename(path).b[MADE]
        return named if named

        stamp = header(File.binread(path, Store::HEADER_LIMIT).to_s)&.fetch("timestamp", nil)
        stamp.is_a?(String) ? stamp.tr(":.", "-") : modified.utc.strftime("%Y-%m-%dT%H-%M-%S-%LZ")
      rescue SystemCallError
        modified.utc.strftime("%Y-%m-%dT%H-%M-%S-%LZ")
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
                 first_message: first_message(data), modified: modified, messages: count(data),
                 created: created(header["timestamp"]) || modified)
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

      def created(stamp)
        Time.iso8601(stamp.to_s)
      rescue ArgumentError
        nil
      end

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
        found - shell_lines(data)
      end

      # A shell line is no message of the talk, as in the details of a session.
      # Only the lines that carry its words are read.
      def shell_lines(data)
        found = 0
        at = 0
        while (at = data.index(SHELL, at))
          start = data.rindex("\n", at)
          stop = data.index("\n", at) || data.bytesize
          entry = start && parse(data.byteslice(start + 1, stop - start - 1).to_s)
          message = entry && entry["type"] == "message" && entry["message"]
          found += 1 if message.is_a?(Hash) && message["role"] == "bashExecution"
          at = stop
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
        if content.is_a?(Array)
          content = content.filter_map { |block| block["text"] if block.is_a?(Hash) && block["type"] == "text" }.join(" ")
        end
        call = SkillCall.read(content) if content.is_a?(String)
        titled(call ? call.typed(@taken) : content)
      end

      # The start of +text+ on one line, or nil when there is nothing in it.
      def titled(text)
        return unless text.is_a?(String)

        line = KeyMask::SHARED.excerpt(text.scrub(""), TITLE_LIMIT * 4).split.join(" ")[0, TITLE_LIMIT].to_s
        line unless line.empty?
      end
    end
  end
end
