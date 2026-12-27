# frozen_string_literal: true

# Adapted from Pi's read tool and image sniffing
# (packages/coding-agent/src/core/tools/read.ts and utils/mime.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../on_demand"
require_relative "../output_files"
require_relative "files"
require_relative "path"
require_relative "pipeline"
require_relative "truncate"

module TLRuby
  module Tools
    class Read
      include Spill::Source

      DESCRIPTION = "Read the contents of a file. Supports text files and images (jpg, png, gif, webp, bmp). " \
                    "Images are sent as attachments. For text files, output is truncated to " \
                    "#{Truncate::MAX_LINES} lines or #{Truncate::MAX_BYTES / 1024}KB (whichever is hit first). " \
                    "Use offset/limit for large files. When you need the full file, continue with offset " \
                    "until complete.".freeze
      PARAMETERS = {
        "type" => "object",
        "properties" => {
          "path" => { "type" => "string", "description" => "Path to the file to read (relative or absolute)" },
          "offset" => { "type" => "number", "description" => "Line number to start reading from (1-indexed)" },
          "byteOffset" => { "type" => "integer", "description" => "Byte continuation from a saved output" },
          "limit" => { "type" => "number", "description" => "Maximum number of lines to read" }
        },
        "required" => ["path"]
      }.freeze
      CHUNK_BYTES = 64 * 1024
      SNIFF_BYTES = 4100
      PNG_SIGNATURE = "\x89PNG\r\n\x1A\n".b

      class Lines
        # @dynamic kept, index, count, bytes, first_bytes, last_empty, lossy
        attr_reader :kept, :index, :count, :bytes, :first_bytes, :last_empty, :lossy

        # Chooses lines +start+ up to but not including +stop+, counted from 0.
        def initialize(start, stop, capture = nil)
          @capture = capture
          @start = start
          @stop = stop
          @kept = []
          @kept_bytes = 0
          @index = @count = @bytes = @first_bytes = @size = 0
          @line = "".b
          @last_empty = @lossy = false
        end

        def feed(chunk)
          newlines = chunk.count("\n")
          stop = @stop
          # A chunk with nothing to choose is only counted.
          return @index += newlines if (stop && @index >= stop) || @index + newlines < @start

          held = @capture
          capture(held, chunk, newlines) if held
          position = 0
          while (newline = chunk.byteindex("\n", position))
            take(chunk, position, newline - position)
            finish
            position = newline + 1
            position = count_rest(chunk, position) if full?
          end
          take(chunk, position, chunk.bytesize - position)
        end

        # Ends the current line. The text after the last newline is a line too.
        def finish
          keep if chosen?
          @line.clear
          @size = 0
          @index += 1
        end

        private

        # The two boundary chunks may include lines outside the request.
        # Interior chunks go straight to the streaming mask before display cuts.
        def capture(output, chunk, newlines)
          stop = @stop
          return if stop && stop <= @start

          first = 0
          (@start - @index).times { first = chunk.byteindex("\n", first).to_i + 1 }
          last = chunk.bytesize
          if stop && @index + newlines >= stop
            last = 0
            (stop - @index).times { last = chunk.byteindex("\n", last).to_i + 1 }
            last -= 1
          end
          output.append(chunk.byteslice(first, last - first).to_s)
        end

        def chosen?
          stop = @stop
          @index >= @start && (!stop || @index < stop)
        end

        # Whether nothing more is kept, only counted.
        def full? = @kept.size > (@capture ? Spill::LIMIT : Truncate::MAX_LINES) + 1 || @kept_bytes > Truncate::MAX_BYTES

        # Counts at once the lines of +chunk+ that are whole from +position+ on,
        # and returns where the rest starts. Lines that have to be looked at one
        # by one are left: those with bytes that are no text, whose size changes
        # when they are read, and those past the last one chosen.
        def count_rest(chunk, position)
          last = chunk.byterindex("\n")
          return position unless last && last >= position

          whole = chunk.byteslice(position, last + 1 - position).to_s.force_encoding(Encoding::UTF_8)
          return position unless whole.valid_encoding?

          lines = whole.count("\n")
          stop = @stop
          return position if stop && @index + lines > stop

          @index += lines
          @count += lines
          @bytes += whole.bytesize
          @last_empty = whole == "\n" || whole.end_with?("\n\n")
          last + 1
        end

        # A line over the size limit is held only far enough to show that it is.
        def take(chunk, position, length)
          return unless chosen?

          @size += length
          room = Truncate::MAX_BYTES + 1 - @line.bytesize
          @line << chunk.byteslice(position, length < room ? length : room).to_s if room.positive?
        end

        def keep
          text = @line.dup.force_encoding(Encoding::UTF_8)
          unless text.valid_encoding?
            @lossy = true
            text.scrub!("\uFFFD")
          end
          size = @size > @line.bytesize ? @size : text.bytesize
          @bytes += size + (@count.zero? ? 0 : 1)
          @first_bytes = size if @count.zero?
          @count += 1
          @last_empty = size.zero?
          return if full?

          @kept << text
          @kept_bytes += size + 1
        end
      end

      class Plugin
        def initialize(cwd: Dir.pwd)
          @cwd = cwd
        end

        def name = "read"

        def apply(context)
          context.tool(Read.new(cwd: @cwd))
        end
      end

      def initialize(cwd: Dir.pwd)
        @cwd = cwd
      end

      def name = "read"

      # @dynamic history=
      attr_writer :history

      def description = DESCRIPTION

      def parameters = PARAMETERS

      def changed_path(_arguments) = nil

      def execute(arguments, signal:)
        raise "Operation aborted" if signal&.aborted?

        path = arguments.fetch("path") #: String
        offset = arguments["offset"]
        limit = arguments["limit"]
        # A fraction is cut off; the schema has already made both of them numbers.
        first = offset.to_int if offset.is_a?(Numeric)
        most = limit.to_int if limit.is_a?(Numeric)
        byte = arguments["byteOffset"]
        Files.droppable(signal) { read(path, first, most, signal, byte.is_a?(Integer) ? byte : nil) }
      end

      # The image type a file's first bytes show, whatever its name says.
      def self.image_type(head)
        if head.start_with?("\xFF\xD8\xFF".b)
          head.getbyte(3) == 0xF7 ? nil : "image/jpeg"
        elsif head.start_with?(PNG_SIGNATURE)
          png?(head) ? "image/png" : nil
        elsif head.start_with?("GIF87a", "GIF89a") then "image/gif"
        elsif head.start_with?("RIFF") && head.byteslice(8, 4) == "WEBP" then "image/webp"
        elsif head.start_with?("BM") && bmp?(head) then "image/bmp"
        end
      end

      # A still PNG: an animation says so before its first image data.
      def self.png?(head)
        return false unless head.bytesize >= 16 && head.unpack1("N", offset: 8) == 13 && head.byteslice(12, 4) == "IHDR"

        position = PNG_SIGNATURE.bytesize
        while position + 8 <= head.bytesize
          case head.byteslice(position + 4, 4)
          when "acTL" then return false
          when "IDAT" then break
          end
          length = head.unpack1("N", offset: position) #: Integer
          position += 12 + length
        end
        true
      end

      def self.bmp?(head)
        return false if head.bytesize < 26

        size, pixels, header = head.unpack("Vx4VV", offset: 2) #: [Integer, Integer, Integer]
        return false if size != 0 && (size < 26 || pixels >= size)
        return false if pixels < 14 + header

        at = if header == 12 then 22
             elsif header.between?(40, 124) && head.bytesize >= 30 then 26
             end
        return false unless at

        planes, bits = head.unpack("vv", offset: at) #: [Integer, Integer]
        planes == 1 && [1, 4, 8, 16, 24, 32].include?(bits)
      end

      private

      def read(path, offset, limit, signal, byte)
        spelling, found = Path.find(path, @cwd)
        if File.basename(found).match?(OutputFiles::NAME) && File.realpath(File.dirname(found)) == File.realpath(Dir.tmpdir)
          return saved(found, offset, limit, signal, byte)
        end
        raise "byteOffset is only for saved output" if byte

        type = Read.image_type(File.binread(found, SNIFF_BYTES).to_s)
        return image(found, spelling, type, signal) if type

        capturing(signal) { |capture| page(found, spelling, offset, limit, signal, capture) }
      rescue SystemCallError => error
        missing = Path.resolve(path, @cwd)
        said = Files.failure(error, "access", missing)
        gone = OutputFiles.gone(missing) if error.is_a?(Errno::ENOENT)
        raise [said, gone].compact.join("\n")
      end

      def image(path, spelling, type, signal)
        target = File.realpath(path)
        prepared = Image.prepare_file(target, type, signal: signal)
        picture = prepared.image
        note = ["Read image file #{spelling} [#{picture&.mime_type || type}]", prepared.note].compact.join("\n")
        result = Result.new([LLM::Text.new(note), picture].compact)
        result.touched = target if picture
        result
      end

      # Page the original private file, never another spool of its contents.
      def saved(path, offset, limit, signal, byte)
        raise "Invalid byteOffset" if byte && (byte.negative? || offset)

        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          stat = file.stat
          raise "Not a private output file" unless stat.file? && stat.uid == Process.euid && (stat.mode & 0o777) == 0o600

          file.binmode
          file.seek(byte) if byte
          skip = offset.to_i - 1
          while skip.positive?
            raise "Operation aborted" if signal&.aborted?

            part = file.gets("\n", Spill::PAGE)
            raise "Offset beyond end of output" unless part

            skip -= 1 if part.end_with?("\n")
          end
          start = file.pos
          raise "Offset beyond end of output" if start > stat.size

          raw = file.read(Spill::PAGE + 1).to_s
          raw = raw.lines.take(limit.clamp(0, Spill::PAGE)).join if limit
          raw.force_encoding(Encoding::UTF_8)
          size = [raw.bytesize, Spill::PAGE].min.to_i
          size -= 1 while size.positive? && raw.getbyte(size).to_i & 0xc0 == 0x80
          text = raw.byteslice(0, size).to_s.scrub
          while text.bytesize > Spill::PAGE
            size /= 2
            text = raw.byteslice(0, size).to_s.scrub
          end
          if size.positive? && start + size < stat.size
            text += "\n\n[Use read with byteOffset=#{start + size} to continue.]"
          end
          Result.text(text)
        end
      end

      def page(path, spelling, offset, limit, signal, capture)
        start = offset && offset > 1 ? offset - 1 : 0
        limit = 0 if limit && limit.negative?
        lines = Lines.new(start, limit && start + limit, capture)
        revision, target = scan(path, lines, signal)
        raise "Offset #{offset} is beyond end of file (#{lines.index} lines total)" if start >= lines.index

        total = lines.bytes.zero? ? 0 : lines.count - (lines.last_empty ? 1 : 0)
        max_lines = capture ? Spill::LIMIT : Truncate::MAX_LINES
        cut = Truncate.head(lines.kept.join("\n"), max_lines: max_lines, total_lines: total, total_bytes: lines.bytes)
        details = {} #: Hash[Symbol, untyped] # untyped: see Result#details
        details[:truncation] = cut.to_h if cut.truncated
        text = note(spelling, start, limit, lines, cut)
        result = Result.text(text, details: details)
        result.touched = target
        if revision && target && !lines.lossy && !cut.first_line_exceeds_limit && lines.count.positive?
          last = start + (cut.truncated ? cut.output_lines : lines.count)
          shown = Digest::SHA256.hexdigest(text)
          result.page = FileHistory::Page.new(path, revision, start, last, lines.index, shown, target)
        end
        raise "Operation aborted" if signal&.aborted?

        result
      end

      # Reads a regular file up to its size when opened, so a growing one ends.
      # A file that reports no size is read to its end.
      def scan(path, lines, signal)
        File.open(path, "rb") do |file|
          target = Files.location(file, path) if file.stat.file?
          digest = Digest::SHA256.new if @history && target
          left = file.stat.file? && file.size.positive? ? file.size : nil
          loop do
            raise "Operation aborted" if signal&.aborted?

            chunk = file.read(left ? [left, CHUNK_BYTES].min : CHUNK_BYTES)
            break if chunk.nil? || chunk.empty?

            digest&.update(chunk)
            lines.feed(chunk)
            left -= chunk.bytesize if left
            # Lets the event loop's thread run between chunks.
            Thread.pass
          end
          lines.finish
          revision = FileHistory.revision(file, digest.hexdigest) if digest
          [revision, target]
        end
      end

      # The text the model sees, with how to go on when the file has more.
      def note(spelling, start, limit, lines, cut)
        first = start + 1
        if cut.first_line_exceeds_limit
          return "[Line #{first} is #{Truncate.format_size(lines.first_bytes)}, exceeds " \
                 "#{Truncate.format_size(Truncate::MAX_BYTES)} limit. Use bash: sed -n '#{first}p' #{spelling} " \
                 "| head -c #{Truncate::MAX_BYTES}]"
        end
        if cut.truncated
          last = start + cut.output_lines
          size = " (#{Truncate.format_size(Truncate::MAX_BYTES)} limit)" if cut.truncated_by == "bytes"
          return "#{cut.content}\n\n[Showing lines #{first}-#{last} of #{lines.index}#{size}. " \
                 "Use offset=#{last + 1} to continue.]"
        end
        return cut.content unless limit && start + lines.count < lines.index

        "#{cut.content}\n\n[#{lines.index - start - lines.count} more lines in file. " \
          "Use offset=#{start + lines.count + 1} to continue.]"
      end
    end
  end
end
