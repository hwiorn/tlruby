# frozen_string_literal: true

# The prompts and the text form of a conversation are adapted from Pi's
# compaction (packages/coding-agent/src/core/compaction/compaction.ts and
# utils.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc.
# See NOTICE.

require "json"
require_relative "../llm/message"
require_relative "../note"

module TLRuby
  module Compaction
    # The words of the summary requests.
    module Prompts
      SYSTEM = <<~PROMPT.chomp
        You are a context summarization assistant. Your task is to read a conversation between a user and an AI assistant, then produce a structured summary following the exact format specified.

        Do NOT continue the conversation. Do NOT respond to any questions in the conversation. ONLY output the structured summary.
      PROMPT

      SUMMARIZE = <<~PROMPT.chomp
        The messages above are a conversation to summarize. Create a structured context checkpoint summary that another LLM will use to continue the work.

        Use this EXACT format:

        ## Goal
        [What is the user trying to accomplish? Can be multiple items if the session covers different tasks.]

        ## Constraints & Preferences
        - [Any constraints, preferences, or requirements mentioned by user]
        - [Or "(none)" if none were mentioned]

        ## Progress
        ### Done
        - [x] [Completed tasks/changes]

        ### In Progress
        - [ ] [Current work]

        ### Blocked
        - [Issues preventing progress, if any]

        ## Key Decisions
        - **[Decision]**: [Brief rationale]

        ## Next Steps
        1. [Ordered list of what should happen next]

        ## Critical Context
        - [Any data, examples, or references needed to continue]
        - [Or "(none)" if not applicable]

        Keep each section concise. Preserve exact file paths, function names, and error messages.
      PROMPT

      UPDATE_INSTRUCTIONS = <<~PROMPT.chomp
        Update the existing structured summary with new information. RULES:
        - PRESERVE all existing information from the previous summary
        - ADD new progress, decisions, and context from the new messages
        - UPDATE the Progress section: move items from "In Progress" to "Done" when completed
        - UPDATE "Next Steps" based on what was accomplished
        - PRESERVE exact file paths, function names, and error messages
        - If something is no longer relevant, you may remove it

        Use this EXACT format:

        ## Goal
        [Preserve existing goals, add new ones if the task expanded]

        ## Constraints & Preferences
        - [Preserve existing, add new ones discovered]

        ## Progress
        ### Done
        - [x] [Include previously done items AND newly completed items]

        ### In Progress
        - [ ] [Current work - update based on progress]

        ### Blocked
        - [Current blockers - remove if resolved]

        ## Key Decisions
        - **[Decision]**: [Brief rationale] (preserve all previous, add new)

        ## Next Steps
        1. [Update based on current state]

        ## Critical Context
        - [Preserve important context, add new if needed]

        Keep each section concise. Preserve exact file paths, function names, and error messages.
      PROMPT

      UPDATE = "The messages above are NEW conversation messages to incorporate into the existing summary " \
               "provided in <previous-summary> tags.\n\n#{UPDATE_INSTRUCTIONS}"

      TURN_PREFIX = <<~PROMPT.chomp
        The messages above are earlier context from an ongoing conversation. Later messages are stored separately and do not need to be reconstructed.

        Create a concise checkpoint of the user's request and the progress shown above. This checkpoint will be placed before the later messages so the conversation can continue with the necessary context.

        ## Original Request
        [What did the user ask for?]

        ## Progress So Far
        - [Key decisions and work completed in these messages]

        ## Context Needed to Continue
        - [Information from these messages needed to understand the later work]

        Only summarize information explicitly present above. Do not infer or recreate later messages.
      PROMPT

      # Unlike Pi: what a request says that repeats the running conversation
      # instead of carrying it as text.
      IN_PLACE = "Stop working on the task. Do not call any tools and do not answer the conversation above. " \
                 "Your only reply is a summary of it."
      EXISTING = "The existing summary is the <summary> block at the start of the conversation above: read " \
                 "\"<previous-summary> tags\" below as that block, and the messages after it as the NEW messages."
      SPLIT = "The kept messages are the end of a turn that began before them. End the summary with a section " \
              "headed \"**Turn Context (split turn):**\" that gives that turn's ## Original Request, " \
              "## Progress So Far and ## Context Needed to Continue."

      RESULT_CHARS = 2000
      REQUEST_CHARS = 2000
      EXCERPT_CHARS = 400

      # Pi's request for the summary of whole turns.
      def self.history(plan, remaining, instructions)
        previous = plan.previous_summary
        said = "<previous-summary>\n#{previous}\n</previous-summary>\n\n" if previous
        "<conversation>\n#{transcript(plan.history)}\n</conversation>\n\n" \
          "#{said}#{remaining}#{previous ? UPDATE : SUMMARIZE}#{focus(instructions)}"
      end

      # Pi's request for the summary of the start of a split turn.
      def self.turn_prefix(plan, remaining, instructions)
        "# Conversation\n#{transcript(plan.turn_prefix)}\n\n# Instructions\n" \
          "#{remaining}#{TURN_PREFIX}#{focus(instructions)}"
      end

      # The message that follows the running conversation and asks for all of
      # the summary at once.
      def self.in_place(plan, remaining, instructions)
        previous = plan.previous_summary
        parts = [IN_PLACE, kept(plan), (EXISTING if previous), "#{remaining}#{previous ? UPDATE : SUMMARIZE}",
                 (SPLIT if plan.split?)]
        parts.compact.join("\n\n") + focus(instructions)
      end

      # The work that is not done, put into the request by the program so that
      # the summary cannot lose it. +open+ lists the open to-do items.
      def self.remaining(request, queued, open = "")
        parts = [] #: Array[String]
        parts << "Latest request from the user:\n#{shorten(request, REQUEST_CHARS)}" if request
        unless queued.empty?
          waiting = queued.map { |one| "- #{shorten(one, REQUEST_CHARS)}" }
          parts << "Waiting to be sent:\n#{waiting.join("\n")}"
        end
        parts << open unless open.empty?
        return "" if parts.empty?

        "<remaining-work>\n#{parts.join("\n\n")}\n</remaining-work>\n" \
          "The ## Goal and ## Next Steps sections must cover whatever of this work is not finished.\n\n"
      end

      # Pi's text form, in which a model reads a conversation instead of going
      # on with it. Thinking is left out and long tool results are cut.
      def self.transcript(messages) = messages.flat_map { |message| said(message) }.join("\n\n")

      def self.said(message)
        case message
        when LLM::AssistantMessage then replied(message)
        when LLM::ToolResultMessage
          text = text_of(message.content)
          text.empty? ? [] : ["[Tool result]: #{shorten(text, RESULT_CHARS)}"]
        else
          text = text_of(message.content)
          # What tlruby itself told the model is nothing the user asked for.
          text.empty? || text.start_with?("<#{Note::TAG}>\n") ? [] : ["[User]: #{text}"]
        end
      end

      def self.replied(reply)
        texts = reply.content.filter_map { |block| block.text if block.is_a?(LLM::Text) }
        calls = reply.content.filter_map { |block| call(block) if block.is_a?(LLM::ToolCall) }
        parts = [] #: Array[String]
        parts << "[Assistant]: #{texts.join("\n")}" unless texts.empty?
        parts << "[Assistant tool calls]: #{calls.join("; ")}" unless calls.empty?
        parts
      end

      def self.call(call)
        arguments = call.arguments.map { |key, value| "#{key}=#{JSON.generate(value)}" }
        "#{call.name}(#{arguments.join(", ")})"
      end

      def self.text_of(content)
        return content if content.is_a?(String)

        content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join
      end

      def self.shorten(text, limit)
        return text if text.length <= limit

        "#{text[0, limit]}\n\n[... #{text.length - limit} more characters truncated]"
      end

      # Where the kept messages begin, which the request cannot mark inside the
      # conversation without losing the cache.
      def self.kept(plan)
        first = plan.kept.first
        return nil unless first

        "The messages from the one quoted below onward stay in the context as they are, after your summary. " \
          "Summarize what came before it, and mention later messages only as far as the summary needs them.\n" \
          "<first-kept-message>\n#{shorten(transcript([first]), EXCERPT_CHARS)}\n</first-kept-message>"
      end

      def self.focus(instructions) = instructions.to_s.empty? ? "" : "\n\nAdditional focus: #{instructions}"

      private_class_method :said, :replied, :call, :text_of, :shorten, :kept, :focus
    end
  end
end
