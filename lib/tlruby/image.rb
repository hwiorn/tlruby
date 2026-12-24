# frozen_string_literal: true

require_relative "llm/message"

# The limits, the hints and the handling of tool results are adapted from Pi
# (packages/coding-agent/src/utils/image-process.ts, image-resize.ts and
# tool-result-images.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil
# Inc. See NOTICE.
module TLRuby
  # Makes an image fit to send to a model. Everything that sends one goes
  # through here: the read tool, the images tools and plugins return, @file
  # attachments and pasting.
  module Image
    MAX_SIDE = 2000
    # Counted as it is sent, in base64.
    MAX_BYTES = 4_718_592
    # The most bytes of an image that are taken in. fit refuses a picture that
    # takes more than this decoded, and no format it reads needs more bytes for
    # a picture than the picture has decoded, headers and metadata aside, so a
    # larger file is none it would accept. Camera files stay far below: a
    # 100-megapixel JPEG is under 100 MB.
    MAX_INPUT_BYTES = 512 * 1024 * 1024
    # The same limit on base64 text, checked before it is decoded into a copy.
    MAX_ENCODED_BYTES = (MAX_INPUT_BYTES + 2) / 3 * 4
    READ_BYTES = 1024 * 1024
    # What the providers take. Anything else that can be decoded is converted.
    SENT_TYPES = %w[image/png image/jpeg image/gif image/webp].freeze
    # How often a waiting caller looks whether the run was cancelled, in seconds.
    POLL = 0.05
    # One image is decoded at a time: each can take hundreds of megabytes.
    ONE_AT_A_TIME = Thread::Mutex.new

    # An image that has been through prepare, so nothing prepares it again.
    class Sent < LLM::Image
    end

    # What is sent for one image: the picture, or nil when it is left out, and
    # what the model is told about it, or nil when nothing changed.
    class Prepared
      # @dynamic image, note
      attr_reader :image, :note

      def initialize(image:, note:)
        @image = image
        @note = note
      end
    end

    # +bytes+ made fit to send. Their content decides what they are;
    # +mime_type+ is what the caller took them for.
    def self.prepare(bytes, mime_type, signal: nil)
      prepared(mime_type, signal) do
        bytes.bytesize > MAX_INPUT_BYTES ? too_large("the image is #{bytes.bytesize} bytes,") : fit(bytes)
      end
    end

    # prepare for the image in the file at +path+, of which no more than
    # MAX_INPUT_BYTES and one byte are ever read. A file is given this way.
    def self.prepare_file(path, mime_type, signal: nil)
      prepared(mime_type, signal) { fit_file(path) }
    end

    def self.prepared(mime_type, signal, &work)
      fitted = aside(signal, &work)
      return omitted("Operation aborted") unless fitted
      return omitted(fitted) if fitted.is_a?(String)

      image = Sent.new(data: [fitted.data].pack("m0"), mime_type: fitted.mime_type)
      hints = [conversion_hint(mime_type, fitted.mime_type), dimension_hint(fitted)].compact
      Prepared.new(image: image, note: (hints.join("\n") unless hints.empty?))
    end

    # +content+ with each image that has not been prepared made fit to send.
    def self.within_limits(content, signal: nil)
      content.flat_map do |block|
        next block unless block.is_a?(LLM::Image) && !block.is_a?(Sent)

        encoded = block.data
        prepared = if encoded.bytesize > MAX_ENCODED_BYTES
                     omitted(too_large("the image is about #{encoded.bytesize / 4 * 3} bytes,"))
                   else
                     prepare(encoded.unpack1("m").to_s, block.mime_type, signal: signal)
                   end
        note = prepared.note
        [prepared.image, (LLM::Text.new(note) if note)].compact
      end
    end

    # Runs the block in its own thread, so the event loop goes on, and one such
    # block at a time. Returns nil, and ends the thread, once the run is
    # cancelled. Nothing waits for that end: a step of the native resizer cannot
    # be interrupted, and what the block works on is only read.
    def self.aside(signal)
      return if signal&.aborted?

      worker = Thread.new do
        Thread.current.report_on_exception = false
        ONE_AT_A_TIME.synchronize { yield }
      end
      begin
        until worker.join(POLL)
          return if signal&.aborted?
        end
        worker.value
      ensure
        worker.kill
      end
    end

    # The fitted image, or why there is none. The library is loaded here, so a
    # run without images never loads it.
    def self.fit(bytes)
      require "ratatui"
      begin
        Ratatui::ImageData.fit(bytes, max_width: MAX_SIDE, max_height: MAX_SIDE, max_bytes: MAX_BYTES,
                                      formats: SENT_TYPES)
      rescue Ratatui::ImageData::Error => error
        return error.message unless error.message == "unsupported image format"

        "could not be converted to a supported inline image format"
      end
    rescue LoadError => error
      "the image library could not be loaded: #{error.message}"
    end

    # The size the file states is looked at before anything is read, and is not
    # trusted after that: a file may grow, and a FIFO or a device states none.
    def self.fit_file(path)
      File.open(path, "rb") do |file|
        stated = file.stat.size
        next too_large("the file is #{stated} bytes,") if stated > MAX_INPUT_BYTES

        bytes = String.new(capacity: stated)
        chunk = "".b
        while bytes.bytesize <= MAX_INPUT_BYTES &&
              file.read([READ_BYTES, MAX_INPUT_BYTES + 1 - bytes.bytesize].min, chunk)
          bytes << chunk
        end
        bytes.bytesize > MAX_INPUT_BYTES ? too_large("the file is") : fit(bytes)
      end
    end

    def self.too_large(subject) = "#{subject} more than the limit of #{MAX_INPUT_BYTES} bytes"

    def self.omitted(reason) = Prepared.new(image: nil, note: "[Image omitted: #{reason}.]")

    # Names a type the providers do not take that was converted.
    def self.conversion_hint(declared, sent)
      from = declared.split(";").first.to_s.strip.downcase
      from = "image/jpeg" if from == "image/jpg"
      "[Image converted from #{from} to #{sent}.]" unless SENT_TYPES.include?(from)
    end

    def self.dimension_hint(fitted)
      return unless fitted.resized?

      scale = format("%.2f", fitted.original_width.fdiv(fitted.width))
      "[Image: original #{fitted.original_width}x#{fitted.original_height}, " \
        "displayed at #{fitted.width}x#{fitted.height}. " \
        "Multiply coordinates by #{scale} to map to original image.]"
    end

    private_class_method :prepared, :aside, :fit_file, :fit, :too_large, :omitted, :conversion_hint, :dimension_hint
  end
end
