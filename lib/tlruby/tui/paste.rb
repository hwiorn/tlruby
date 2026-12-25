# frozen_string_literal: true

# Follows Pi's paste handling (packages/tui/src/components/editor.ts and the
# interactive mode of packages/coding-agent at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "shellwords"
require_relative "../clipboard"
require_relative "../llm/message"

module TLRuby
  module TUI
    # What a paste becomes, and what is sent for it. In the editor's text a
    # pasted thing is one private-use character of its own (Editor::MARKS), so
    # it is tied to its content and not to what it is shown as.
    module Paste
      # A paste over either of these is folded to a marker.
      LINES = 10
      CHARACTERS = 1000
      # A paste longer than this is not looked at as the paths of files.
      PATHS_BYTES = 16 * 1024
      PATH_START = %r{\A(?:/|~/|\.\.?/|file://)}
      # tmux sends the control keys of a paste into a popup this way.
      CONTROL_KEY = /\e\[(\d+);5u/

      # A long text, shown by its size.
      class Folded
        # @dynamic content
        attr_reader :content

        def initialize(content)
          @content = content
          # Counted once: the name is asked for at every frame.
          lines = content.count("\n") + 1
          @size = lines > LINES ? "+#{lines} lines" : "#{content.length} chars"
        end

        def series = :paste

        def label(number) = "[paste ##{number} #{@size}]"

        def expansion(_number) = content
      end

      # An image that goes with the message. +path+ is that of its file.
      class Picture
        # @dynamic image, note, path
        attr_reader :image, :note, :path

        def initialize(image, note: nil, path: nil)
          @image = image
          @note = note
          @path = path
        end

        def series = :image

        def label(number) = "[image ##{number}]"

        # What stands for it in the text: a file is named as Pi names an @file.
        def expansion(number)
          return "<file name=\"#{CLI.text(path.to_s)}\">#{note}</file>\n" if path

          [label(number), note].compact.join(" ")
        end
      end

      # What was read for a paste: texts and pictures to put in, and what the
      # user is to be told, each with its kind.
      class Taken
        # @dynamic pieces, notices
        attr_reader :pieces, :notices

        def initialize(pieces = [], notices = [])
          @pieces = pieces
          @notices = notices
        end
      end

      # Text from a terminal or the clipboard as the editor keeps it.
      def self.clean(text)
        keys = CLI.text(text).gsub(CONTROL_KEY) do |sent|
          code = Regexp.last_match(1).to_i
          letter = code.between?(65, 90) || code.between?(97, 122)
          letter ? (code & 31).chr : sent
        end
        Editor.normalize(keys)
      end

      # The marker's content for +text+, nil when it is short enough to stay.
      def self.fold(text)
        Folded.new(text) if text.length > CHARACTERS || text.count("\n") >= LINES
      end

      # The image files +text+ names, each with its type, when it names nothing
      # else: paths, also quoted, escaped or as file URLs, as a terminal writes
      # dropped files.
      def self.image_paths(text)
        return if text.bytesize > PATHS_BYTES

        given = CLI.text(text).strip
        return if given.empty? || given.include?("\n")

        # A path with spaces may come without quotes, as one.
        images_at([given[/\A(['"])(.*)\1\z/, 2] || given]) || images_at(words(given))
      end

      def self.words(line)
        Shellwords.split(line)
      rescue ArgumentError
        # An unmatched quote: this is prose, not paths.
        []
      end

      def self.images_at(words)
        return if words.empty? || !words.all? { |word| word.match?(PATH_START) }

        found = words.filter_map { |word| image_at(word) }
        found if found.size == words.size
      end

      # The path and the type of the image file +word+ names, by its content.
      def self.image_at(word)
        require_relative "../tools/path"
        require_relative "../tools/read"
        path = Tools::Path.resolve(word, Dir.pwd)
        return if path.include?("\0") || !File.file?(path)

        type = Tools::Read.image_type(File.binread(path, Tools::Read::SNIFF_BYTES).to_s)
        [path, type] if type
      rescue SystemCallError, ArgumentError
        # A path that cannot be looked at, or a home that is not known, is text.
        nil
      end

      # The pictures of the files +paths+ names, as image_paths returns them. A
      # file that cannot be sent leaves its path, and so do all when +signal+
      # was aborted.
      def self.load(paths, signal: nil)
        pieces = [] #: Array[Picture | String]
        notices = [] #: Array[[String, Symbol]]
        paths.each do |path, type|
          prepared = prepare_file(path, type, signal)
          image = prepared&.image
          if image
            pieces << Picture.new(image, note: prepared&.note, path: path)
          else
            pieces << path
            notices << ["Could not attach #{CLI.text(path)}: #{prepared.note}", :error] if prepared
          end
        end
        Taken.new(pieces, notices)
      end

      # nil when the preparing was aborted.
      def self.prepare_file(path, type, signal)
        require_relative "../image"
        return if signal&.aborted?

        prepared = Image.prepare_file(path, type, signal: signal)
        prepared unless signal&.aborted?
      end

      # What the clipboard read becomes; +content+ is nil when it was cancelled.
      def self.take(content, signal: nil)
        case content
        when Clipboard::Picture then take_image(content, signal)
        when Clipboard::Files then take_files(content.paths, signal)
        when Clipboard::Copied then take_text(content.text, signal)
        when Clipboard::Failed then Taken.new([], [[content.reason, :error]])
        else Taken.new
        end
      end

      def self.take_text(text, signal)
        paths = image_paths(text)
        paths ? load(paths, signal: signal) : Taken.new([text])
      end

      # Image.prepare reads the type from the bytes, whatever the clipboard
      # called it.
      def self.take_image(content, signal)
        require_relative "../image"
        prepared = Image.prepare(content.data, content.mime_type, signal: signal)
        return Taken.new if signal&.aborted?

        image = prepared.image
        return Taken.new([Picture.new(image, note: prepared.note)]) if image

        Taken.new([], [["Could not attach the clipboard image: #{prepared.note}", :error]])
      end

      # Copied files: images are attached and the others named, as Pi names them.
      def self.take_files(paths, signal)
        if paths.any? { |path| path.match?(/\p{Cc}/) }
          return Taken.new([], [["Clipboard file path contains control characters", :error]])
        end

        pieces = [] #: Array[Picture | String]
        notices = [] #: Array[[String, Symbol]]
        paths.each do |path|
          image = image_at(path) if File.absolute_path?(path)
          taken = image ? load([image], signal: signal) : Taken.new([path])
          pieces.concat(taken.pieces)
          notices.concat(taken.notices)
        end
        Taken.new(pieces, notices)
      end

      # Puts what was taken into +editor+ at the cursor, as one step.
      def self.put(editor, taken)
        editor.put(taken.pieces) unless taken.pieces.empty?
        taken.notices
      end

      # The content of the message +marked+ stands for: the text with every
      # marker replaced in place, then the images in the order of their numbers.
      def self.message(editor, marked)
        content = [LLM::Text.new(History.trim(editor.expanded(marked)))] #: Array[LLM::input]
        editor.numbered(marked).each_value do |held, _|
          content << held.image if held.is_a?(Picture)
        end
        content
      end

      # What to say before a message with images goes to a model that the
      # catalog says reads none, nil when nothing is to be said. +model+ is nil
      # when nothing is known of it.
      def self.warning(editor, marked, model)
        return if !model || model.images?

        named = editor.numbered(marked).values.filter_map { |held, number| held.label(number) if held.series == :image }
        return if named.empty?

        "The model #{model.id} cannot read images. Delete #{named.join(", ")} or change the model before sending."
      end

      # The first message of a start, from the command line: +parts+ are texts,
      # kept as they are, and image files as [path, type]. Answers the marked
      # text and what to say. Once +signal+ is aborted the files not yet read
      # are only named.
      def self.opening(editor, parts, signal: nil)
        notices = [] #: Array[[String, Symbol]]
        marked = parts.map do |part|
          next held_text(editor, part) if part.is_a?(String)

          opening_image(editor, part, signal)
        end
        [marked.join, notices]
      end

      # A text the editor would change, or one that is long, is kept whole
      # behind a marker.
      def self.held_text(editor, text)
        text == Editor.normalize(text) && !fold(text) ? text : editor.hold(Folded.new(text))
      end

      # An image of the command line, as its mark. One that cannot be sent
      # keeps its file tag with the reason, as without the screen.
      def self.opening_image(editor, part, signal)
        path, type = part
        prepared = prepare_file(path, type, signal)
        # A space keeps the file's name apart from the words that follow it.
        return "#{path} " unless prepared

        image = prepared.image
        return editor.hold(Picture.new(image, note: prepared.note, path: path)) if image

        held_text(editor, "<file name=\"#{CLI.text(path)}\">#{prepared.note}</file>\n")
      end

      private_class_method :words, :images_at, :prepare_file, :take_text, :take_image, :take_files, :held_text,
                           :opening_image
    end
  end
end
