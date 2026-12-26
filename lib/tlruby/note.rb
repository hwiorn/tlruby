# frozen_string_literal: true

require_relative "llm/message"

module TLRuby
  # What tlruby itself says to the model. It goes behind the conversation, never
  # into the system prompt, and its tag tells it apart from the user's words,
  # also in a session opened again, which keeps the text alone.
  class Note < LLM::UserMessage
    KIND = "tlruby.note"
    TAG = "tlruby-note"
    # How the notes of this program begin, the to-do notices among them.
    OPENINGS = ["<#{TAG}>\n", "<todo-list>\n"].freeze
    # Put behind a summary, which stands for the conversation before it.
    AFTER_SUMMARY = "<#{TAG}>\n" \
                    "This summary stands in for the earlier conversation. Do not redo work it reports as done. " \
                    "Read a file again before you edit it, as it may have changed. " \
                    "A later message of the user wins over the summary.\n" \
                    "</#{TAG}>".freeze

    def self.wrap(*lines, tag: TAG) = ["<#{tag}>", *lines, "</#{tag}>"].join("\n")

    def self.about(*lines) = new(content: wrap(*lines))

    def self.note?(content) = content.is_a?(String) && OPENINGS.any? { |opening| content.start_with?(opening) }

    # As a session records it: a custom message, which Pi reads too and which is
    # no message of the user's.
    def entry
      { "type" => "custom_message", "customType" => self.class::KIND, "content" => content.to_s, "display" => false }
    end
  end
end
