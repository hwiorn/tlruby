# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "strscan"
require_relative "file_lock"

module TLRuby
  # Sets one name in one object of a settings file and leaves every other byte
  # as it was: the other keys, their order and their layout. The file is put in
  # place in one step.
  module SettingsEdit
    # JSON as the project's parser takes it: no comments, no trailing commas.
    SPACE = /\s*/
    STRING = /"(?:[^"\\]|\\.)*"/m
    SCALAR = /[^\s,:{}\[\]"]+/

    # The message says what the matter is, without the file's content.
    class Failed < StandardError
    end

    class Member
      # @dynamic name, start, from, to
      attr_reader :name, :start, :from, :to

      def initialize(name:, start:, from:, to:)
        @name = name
        @start = start
        @from = from
        @to = to
      end
    end

    # A link stays a link, and the file it leads to is changed.
    def self.set(path, key, name, value)
      rewrite(path) { |old| changed(old, key, name, value) }
    end

    # The same for +name+ of the file's own object.
    def self.set_top(path, name, value)
      rewrite(path) { |old| topped(old, name, value) }
    end

    # Puts in place what the block makes of the file's text, nil with no file.
    # No other tlruby writes the file between the reading and the writing.
    def self.rewrite(path)
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      FileLock.hold(path) do
        target = File.symlink?(path) ? File.realpath(path) : path
        found = File.exist?(target)
        raise Failed, "cannot be written (it is not a regular file)" if found && !File.file?(target)
        raise Failed, "cannot be written (it is read-only)" if found && !File.writable?(target)

        old = File.binread(target).force_encoding(Encoding::UTF_8) if found
        write(target, yield(old), old ? File.stat(target).mode & 0o777 : 0o600)
      end
    rescue FileLock::Busy => error
      raise Failed, "cannot be written (#{error.message})"
    rescue SystemCallError => error
      raise Failed, "cannot be written (#{error.class})"
    rescue JSON::ParserError, EncodingError, ArgumentError
      raise Failed, "cannot be written (it is not valid JSON)"
    end
    private_class_method :rewrite

    def self.changed(old, key, name, value)
      return "#{JSON.pretty_generate({ key => { name => value } })}\n" unless old

      before = object(old)
      inner = before[key]
      members = {} #: Hash[untyped, untyped] # untyped: what the file holds
      members = inner if inner.is_a?(Hash)
      checked(edit(old, key, name, value), before.merge(key => members.merge(name => value)))
    end
    private_class_method :changed

    def self.topped(old, name, value)
      return "#{JSON.pretty_generate({ name => value })}\n" unless old

      before = object(old)
      open = old.byteindex("{").to_i
      top, close = members(old, open)
      member = top.reverse.find { |one| one.name == name }
      text = if member
               splice(old, member.from, member.to, JSON.generate(value))
             else
               put(old, open, close, top, name) { JSON.generate(value) }
             end
      checked(text, before.merge(name => value))
    end
    private_class_method :topped

    def self.object(text)
      found = JSON.parse(text)
      raise Failed, "cannot be written (it does not hold a JSON object)" unless found.is_a?(Hash)

      found
    end
    private_class_method :object

    # What is written must say what was asked and nothing else that is new.
    def self.checked(text, wanted)
      raise Failed, "cannot be written (other settings would change)" unless JSON.parse(text) == wanted

      text
    end
    private_class_method :checked

    def self.edit(text, key, name, value)
      scanner = StringScanner.new(text)
      scanner.skip(SPACE)
      open = scanner.pos
      top, close = members(text, open)
      outer = top.reverse.find { |member| member.name == key }
      if !outer
        pair = "#{JSON.generate(name)}: #{JSON.generate(value)}"
        put(text, open, close, top, key) { |indent| indent ? "{\n#{indent}  #{pair}\n#{indent}}" : "{#{pair}}" }
      elsif text.byteslice(outer.from, 1) == "{"
        inner, inner_close = members(text, outer.from)
        member = inner.reverse.find { |one| one.name == name }
        return splice(text, member.from, member.to, JSON.generate(value)) if member

        put(text, outer.from, inner_close, inner, name) { JSON.generate(value) }
      else
        splice(text, outer.from, outer.to, "{#{JSON.generate(name)}: #{JSON.generate(value)}}")
      end
    end
    private_class_method :edit

    # The members of the object that opens at +at+, and the place of its "}".
    def self.members(text, at)
      scanner = StringScanner.new(text)
      scanner.pos = at + 1
      found = [] #: Array[Member]
      loop do
        scanner.skip(SPACE)
        return [found, scanner.pos] if scanner.peek(1) == "}"

        start = scanner.pos
        name = JSON.parse(scanner.scan(STRING).to_s)
        scanner.skip(SPACE)
        scanner.skip(/:/)
        scanner.skip(SPACE)
        from = scanner.pos
        skip_value(scanner)
        found << Member.new(name: name, start: start, from: from, to: scanner.pos)
        scanner.skip(SPACE)
        scanner.skip(/,/)
      end
    end
    private_class_method :members

    def self.skip_value(scanner)
      depth = 0
      loop do
        scanner.skip(SPACE)
        if scanner.skip(/[{\[]/)
          depth += 1
        elsif scanner.skip(/[}\]]/)
          depth -= 1
        elsif !(scanner.skip(STRING) || scanner.skip(SCALAR) || scanner.skip(/[,:]/))
          raise Failed, "cannot be written (it is not valid JSON)"
        end
        return if depth.zero?
      end
    end
    private_class_method :skip_value

    # A new member at the end of an object, laid out as the last one is. The
    # block gives the value's text, with the indent, or nil on one line.
    def self.put(text, open, close, members, name)
      last = members.last
      unless last
        base = indent(text, open)
        inner = "#{base}  "
        pair = "#{JSON.generate(name)}: #{yield inner}"
        blank = text.byteslice(open + 1, close - open - 1).to_s.strip.empty?
        return splice(text, open + 1, blank ? close : open + 1, "\n#{inner}#{pair}#{"\n#{base}" if blank}")
      end

      lines = text.byteslice(open, last.start - open).to_s.include?("\n")
      inner = indent(text, last.start) if lines
      separator = lines ? ",\n#{inner}" : ", "
      splice(text, last.to, last.to, "#{separator}#{JSON.generate(name)}: #{yield inner}")
    end
    private_class_method :put

    # The blanks at the start of the line that holds the byte +at+.
    def self.indent(text, at)
      line = text.byterindex("\n", at)
      start = line ? line + 1 : 0
      text.byteslice(start, at - start).to_s[/\A[ \t]*/].to_s
    end
    private_class_method :indent

    def self.splice(text, from, to, put) = "#{text.byteslice(0, from)}#{put}#{text.byteslice(to..)}"
    private_class_method :splice

    def self.write(path, text, mode)
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      staged = "#{path}.#{Process.pid}-#{SecureRandom.hex(4)}.tmp"
      begin
        File.open(staged, File::WRONLY | File::CREAT | File::EXCL, mode) do |file|
          file.chmod(mode)
          file.write(text)
          file.fsync
        end
        File.rename(staged, path)
      ensure
        FileUtils.rm_f(staged)
      end
    end
    private_class_method :write
  end
end
