# frozen_string_literal: true

require "date"
require "psych"

module TLRuby
  # Reads the keys a skill needs from front matter that YAML refuses, such as a
  # description with a colon and no quotes, as a person would read it. Each key
  # is first tried as YAML on its own lines, with the same limits as the whole.
  # Nothing is evaluated, and every other key is passed over.
  module PlainFrontMatter
    KEYS = %w[name description disable-model-invocation].freeze
    FLAG = "disable-model-invocation"
    LINE = /\A([A-Za-z0-9_-]+):(?:[ \t]|\z)/
    # A line that goes on with the key above it: blank, indented, a list item or
    # a comment.
    CONTINUES = /\A(?:\z|[ \t#]|-(?:[ \t]|\z))/
    # What a value that is meant as text does not start with: a block, a tag, an
    # anchor or an alias. Markdown's "**" is text.
    NOT_PLAIN = /\A(?:[|>&!]|\*(?!\*))/
    CLOSERS = { "\"" => "\"", "'" => "'", "[" => "]", "{" => "}" }.freeze

    class Result
      # @dynamic data, dropped
      attr_reader :data, :dropped

      def initialize(data, dropped)
        @data = data
        @dropped = dropped
      end
    end

    # A flag that cannot be read counts as set, so that a skill meant to be kept
    # from the model is not offered to it.
    def self.read(yaml)
      found, strays = blocks(yaml)
      data = {} #: Hash[untyped, untyped] # untyped: what the writer of the file put there
      dropped = [] #: Array[String]
      found.each do |key, lines|
        next if lines.join("\n").sub(LINE, "").strip.empty?

        meant = value(key, lines)
        if meant.nil?
          dropped << (key == FLAG ? "#{FLAG} (the skill is not offered to the model)" : key)
          meant = true if key == FLAG
        end
        data[key] = meant
      end
      dropped << "#{strays} #{strays == 1 ? "line that is" : "lines that are"} no key" if strays.positive?
      Result.new(data, dropped)
    end

    def self.blocks(yaml)
      found = {} #: Hash[String, Array[String]]
      strays = 0
      lines = nil #: Array[String]?
      yaml.each_line(chomp: true) do |line|
        if (key = line[LINE, 1])
          started = [line]
          found[key] = started if KEYS.include?(key)
          lines = started
        elsif line.match?(CONTINUES)
          lines&.push(line)
        else
          strays += 1
          lines = nil
        end
      end
      [found, strays]
    end
    private_class_method :blocks

    def self.value(key, lines)
      found = Psych.safe_load("#{lines.join("\n")}\n", permitted_classes: [Date, Time], aliases: false)
      found[key] if found.is_a?(Hash)
    rescue Psych::Exception, ArgumentError, RangeError, SystemStackError
      plain(lines) unless key == FLAG
    end
    private_class_method :value

    # The text as written, or nil when it is not plain what was meant.
    def self.plain(lines)
      text = fold([lines.first.to_s.sub(LINE, ""), *lines.drop(1)])
      closer = CLOSERS[text[0].to_s]
      return if text.empty? || text.match?(NOT_PLAIN) || (closer && !text.index(closer, 1))

      text
    end
    private_class_method :plain

    # As YAML folds a plain value: a line end is a space, and a blank line is a
    # line end.
    def self.fold(lines)
      kept = lines.map(&:strip).reject { |line| line.start_with?("#") }
      kept.join("\n").strip.gsub(/(?<!\n)\n(?!\n)/, " ").gsub(/\n(\n+)/, "\\1")
    end
    private_class_method :fold
  end
end
