# frozen_string_literal: true

require_relative "files"
require_relative "path"
require_relative "pipeline"
require_relative "truncate"

module TLRuby
  module Tools
    # What grep, find and ls share.
    module Search
      # The lines of a result: kept up to the size limit, all of them counted.
      class Listing
        # @dynamic count
        attr_reader :count

        def initialize(capture = nil)
          @capture = capture
          @lines = [] #: Array[String]
          @bytes = @count = 0
        end

        def <<(line) = add(line, line)

        def add(line, original)
          @capture&.append("\n".b) unless @count.zero?
          @capture&.append(original.b)
          @lines << line if @bytes - 1 <= Truncate::MAX_BYTES
          @bytes += line.bytesize + 1
          @count += 1
          self
        end

        # The result: the lines that fit, then what was left out. +before+ and
        # +after+ are the tool's own notices around the one for the size.
        def result(details, before: [], after: [])
          cut = Truncate.head(@lines.join("\n"), max_lines: Truncate::ANY_LINES, total_lines: @count,
                                                 total_bytes: @bytes - 1)
          notices = before.dup
          if cut.truncated
            notices << "#{Truncate.format_size(Truncate::MAX_BYTES)} limit reached"
            details = details.merge(truncation: cut.to_h)
          end
          notices.concat(after)
          text = notices.empty? ? cut.content : "#{cut.content}\n\n[#{notices.join(". ")}]"
          result = Result.text(text, details: details)
          result.status = before.join(". ") unless before.empty?
          result
        end
      end

      # The first executable of one of +names+ on PATH, or nil.
      def self.program(*names)
        folders = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).reject(&:empty?)
        names.each do |name|
          folders.each do |folder|
            path = File.join(folder, name)
            return path if File.file?(path) && File.executable?(path)
          end
        end
        nil
      end

      # The path a call names, "." when it names none, and what is there.
      def self.locate(input, cwd)
        text = input.to_s
        path = Path.find(text.empty? ? "." : text, cwd).last
        begin
          [path, File.stat(path)]
        rescue Errno::ENOENT, Errno::ENOTDIR
          raise "Path not found: #{path}"
        end
      end

      def self.limit(value, default) = whole(value, default, at_least: 1)

      # A whole number from what the schema check left of a "number" argument.
      def self.whole(value, default, at_least:)
        number = value.is_a?(Integer) || value.is_a?(Float) ? value : default
        number.clamp(at_least, Truncate::ANY_LINES).floor
      end

      # Runs a search program and yields its output line by line. A true answer
      # ends it early and returns nil; otherwise returns its exit status and
      # what it wrote to standard error.
      def self.run(argv, chdir:, signal:, &block)
        output, output_end = IO.pipe
        errors, errors_end = IO.pipe
        pid = nil #: Integer?
        collector = nil #: Thread?
        begin
          pid = spawn(*argv, chdir: chdir, in: File::NULL, out: output_end, err: errors_end)
          output_end.close
          errors_end.close
          collector = Thread.new { errors.read.to_s }
          return unless lines(output, signal, &block)

          _, status = Process.wait2(pid)
          pid = nil
          answer = collector.value.to_s.force_encoding(Encoding::UTF_8).scrub
          [status&.exitstatus, answer] #: [Integer?, String]
        ensure
          if pid
            Process.kill(:KILL, pid)
            Process.wait(pid)
          end
          collector&.join
          [output, output_end, errors, errors_end].each(&:close)
        end
      end

      # Yields each line of +io+. Returns false when the block ended it early.
      def self.lines(io, signal)
        pending = "".b
        loop do
          raise "Operation aborted" if signal&.aborted?
          next unless io.wait_readable(0.05)

          chunk = io.read_nonblock(64 * 1024, exception: false)
          break unless chunk
          next unless chunk.is_a?(String)

          pending << chunk
          start = 0
          while (newline = pending.byteindex("\n", start))
            return false if yield(pending.byteslice(start, newline - start).to_s)

            start = newline + 1
          end
          pending = pending.byteslice(start, pending.bytesize - start).to_s
        end
        pending.empty? || !yield(pending)
      end

      private_class_method :lines
    end
  end
end
