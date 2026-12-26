# frozen_string_literal: true

require_relative "glob"
require_relative "tree"

module TLRuby
  module Tools
    # What grep does when rg is not installed, with rg's choice of files. The
    # pattern is a Ruby regular expression, which agrees with rg on the common
    # syntax.
    class RubyGrep
      UTF16 = { "\xFF\xFE".b => Encoding::UTF_16LE, "\xFE\xFF".b => Encoding::UTF_16BE }.freeze

      # A pattern that, where it matches in a line, matches in the whole text too,
      # and reads that through no slower than line by line: characters, ".",
      # classes such as \d used once, "|", "^", "$" and \b. Nothing is grouped,
      # and only "." is repeated, which stops at the end of a line.
      WHOLE_TEXT = /\A(?:\.[*+?]?|\\[bBdDsSwW](?![*+?{])|\\[^A-Za-z0-9]|[\^$|]|[^.*+?()\[\]{}\\^$|])*+\z/

      def initialize(pattern:, glob:, context:, ignore_case:, literal:, signal:)
        source = literal ? Regexp.escape(pattern) : pattern
        begin
          @pattern = Regexp.new(source, ignore_case ? Regexp::IGNORECASE : 0)
        rescue RegexpError => error
          raise "regex parse error: #{error.message}"
        end
        # Whether a file whose text does not match has no line that does, so
        # that it need not be taken apart.
        @whole_first = WHOLE_TEXT.match?(source)
        @override = glob && override(glob)
        @context = context
        @signal = signal
      end

      # Yields the file, line number, line and whether it matched, until the
      # block answers true. +path+ is a directory or a single file.
      def search(path, directory, &block)
        return lines(File.binread(path), File.basename(path), &block) unless directory

        tree = Tree.new(path, need_repository: true)
        catch(:enough) do
          tree.each(@override) do |entry|
            raise "Operation aborted" if @signal&.aborted?
            next unless entry.stat.file?

            data = read(entry, tree.errors)
            # A NUL byte marks a binary file, which a directory search skips.
            next if !data || (!data.start_with?(*UTF16.keys) && data.include?("\0"))

            throw :enough if lines(data, entry.relative, &block)
          end
        end
        raise tree.errors.join("\n") unless tree.errors.empty?
      end

      private

      def read(entry, errors)
        File.binread(entry.path)
      rescue SystemCallError => error
        errors << "#{entry.relative}: #{SystemCallError.new(nil, error.errno).message} (os error #{error.errno})"
        nil
      end

      def text(data)
        encoding = UTF16[data.byteslice(0, 2)]
        if encoding
          return data.byteslice(2, data.bytesize).to_s.force_encoding(encoding)
                     .encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        end

        # Almost every file is text as it stands, and is not copied to say so.
        data.force_encoding(Encoding::UTF_8)
        data = data.scrub("\uFFFD") unless data.valid_encoding?
        data.start_with?("\uFEFF") ? data.delete_prefix("\uFEFF") : data
      end

      # Returns true as soon as the block does.
      def lines(data, file)
        whole = text(data)
        return false if @whole_first && !@pattern.match?(whole)

        lines = whole.lines
        matched = {} #: Hash[Integer, true]
        lines.each_with_index { |line, index| matched[index] = true if @pattern.match?(line.delete_suffix("\n")) }
        shown = -1
        matched.each_key do |index|
          first = [index - @context, shown + 1, 0].max.to_i
          shown = [index + @context, lines.size - 1].min.to_i
          (first..shown).each do |number|
            return true if yield(file, number + 1, lines.fetch(number), matched.key?(number))
          end
        end
        false
      end

      # rg's --glob: it overrides what git ignores, and with a glob that is not
      # negated every file has to match it.
      def override(glob)
        negated = glob.start_with?("!")
        # An ignore file would read a leading "#" as a comment.
        rule = Tree::Rule.parse(negated ? glob.delete_prefix("!") : glob.sub(/\A#/, "\\#"))
        # Parsed once more to report what is wrong with it.
        Glob.regexp(glob) unless rule

        lambda do |relative, directory|
          if rule&.match?(relative, directory)
            negated ? :exclude : :include
          elsif !negated && !directory
            :exclude
          end
        end
      end
    end
  end
end
