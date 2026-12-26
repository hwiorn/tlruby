# frozen_string_literal: true

# The block of a called skill, and how it is read back, are Pi's
# (packages/coding-agent/src/core/agent-session.ts, parseSkillBlock, at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "command_names"

module TLRuby
  # A called skill in a message of the user's: the block that is sent to the
  # model and saved, written and read in this one place, so that only the block
  # tlruby writes is taken for one. +content+ is what the block holds, +rest+
  # the words typed with the call, nil without any.
  SkillCall = Data.define(:name, :content, :rest)

  # Reopened for the methods, which the signature knows.
  class SkillCall
    # @dynamic initialize, name, content, rest
    BLOCK = %r{\A<skill\ name="([^"\n]+)"\ location="([^"\n]+)">\n
               (References\ are\ relative\ to\ ([^\n]+)\.\n\n.*?)\n</skill>(?:\n\n(.+))?\z}mx

    # The block of the skill +name+ whose file is at +location+, with +body+.
    def self.block(name, location, body)
      "<skill name=\"#{name}\" location=\"#{location}\">\n" \
        "References are relative to #{File.dirname(location)}.\n\n#{body}\n</skill>"
    end

    # The call +text+ begins with, nil for any other text.
    def self.read(text)
      return unless text.start_with?("<skill ") && text.valid_encoding?

      found = BLOCK.match(text) or return
      name, location, content, folder, rest = found.captures
      return unless folder == File.dirname(location.to_s)

      new(name: name.to_s, content: content.to_s, rest: rest)
    end

    # The line that called it, as the user typed it. +taken+ says whether
    # "/name" is not the skill's.
    def typed(taken)
      long = !name.match?(CommandNames::NAME) || CommandNames.long?(name) || taken.call(name)
      ["#{long ? CommandNames::SKILL : "/"}#{name}", rest].compact.join(" ")
    end

    # The call in one line, as it is told where there is no room for more.
    def line = ["[skill]", name, rest].compact.join(" ")
  end
end
