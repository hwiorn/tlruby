# frozen_string_literal: true

module TLRuby
  module Tools
    # A glob as rg, fd and .gitignore read one: "*" and "?" stay inside one
    # path segment, "**" crosses them, and braces list alternatives.
    module Glob
      class Invalid < StandardError
        def initialize(glob, reason)
          super("error parsing glob '#{glob}': #{reason}")
        end
      end

      def self.regexp(glob, ignore_case: false)
        Regexp.new("\\A#{translate(glob)}\\z", ignore_case ? Regexp::IGNORECASE : 0)
      rescue RegexpError => error
        raise Invalid.new(glob, error.message)
      end

      # +text+ with every character a glob reads as more than itself escaped.
      def self.escape(text) = text.gsub(/[\\*?\[\]{}]/) { |char| "\\#{char}" }

      def self.translate(glob)
        source = +""
        open = 0
        index = 0
        while index < glob.length
          char = glob[index]
          case char
          when "*"
            index = stars(glob, index, source)
            next
          when "?" then source << "[^/]"
          when "["
            index = character_class(glob, index, source)
            next
          when "{"
            open += 1
            source << "(?:"
          when "}", ","
            if open.zero?
              source << Regexp.escape(char)
            elsif char == ","
              source << "|"
            else
              open -= 1
              source << ")"
            end
          when "\\"
            index += 1
            source << Regexp.escape(glob[index] || "\\")
          else source << Regexp.escape(char.to_s)
          end
          index += 1
        end
        raise Invalid.new(glob, "unclosed alternate group") unless open.zero?

        source
      end

      # Writes what the stars starting at +index+ match and returns where the
      # glob goes on.
      def self.stars(glob, index, source)
        stop = index
        stop += 1 while glob[stop] == "*"
        segment_starts = index.zero? || ["/", "{", ","].include?(glob[index - 1])
        unless stop - index > 1 && segment_starts
          source << "[^/]*"
          return stop
        end

        if glob[stop] == "/"
          source << "(?:[^/]*/)*"
          return stop + 1
        end
        source << (stop == glob.length ? ".*" : "[^/]*")
        stop
      end

      # Writes the class starting at +index+ and returns where the glob goes on.
      def self.character_class(glob, index, source)
        start = index + 1
        negated = ["!", "^"].include?(glob[start])
        start += 1 if negated
        # A "]" that comes first is a member.
        stop = glob.index("]", start + 1)
        raise Invalid.new(glob, "unclosed character class; missing ']'") unless stop

        members = glob[start...stop].to_s.gsub(/[\\\[\]&^]/) { |char| "\\#{char}" }
        source << (negated ? "[^/#{members}]" : "(?!/)[#{members}]")
        stop + 1
      end

      private_class_method :translate, :stars, :character_class
    end
  end
end
