# frozen_string_literal: true

module TLRuby
  module CLI
    # Skills and prompt templates as the running screen changes them.
    class Live
      # The folder the user is still to be asked about, nil when there is none.
      def trust_question = @resources.question

      def templates = @resources.templates

      def skills = @resources.skills

      # Whether --no-skills turned them off for this run.
      def skills_off? = @resources.skills_off?

      def project?(path) = @resources.project?(path)

      # Keeps the answer, takes up what it allows and returns what is to be said.
      def answer_trust(yes)
        notices = Fiber.blocking { @resources.answer(yes) }
        refresh_prompt
        notices
      end

      def expand(line, taken:, &) = Fiber.blocking { @resources.expand(line, taken: taken, &) }

      def skill_manager(taken:) = Fiber.blocking { @resources.manager(taken: taken) }

      def reread_templates = Fiber.blocking { @resources.reread_templates }

      # Takes up what /skills left. The model is told of another list with the
      # next message, by #apply_prompt.
      def skills_closed(manager)
        # The manager reads settings again when opened, before tracking edits.
        changed = @resources.skills.prompt != manager.skills.prompt
        @resources.adopt(manager.skills)
        refresh_prompt if changed
      end

      # Reconnects may finish during a reply. Only an actual user message
      # publishes the new tools; continuing a paused reply keeps its catalog.
      def apply_prompt(user_message: true)
        # A message that waited for a run to end was not asked about before it
        # went out, so the plugins of the profile are looked at here as well.
        refresh_executables if user_message && @choice.file_plugins&.refresh
        if user_message && @mcp&.apply_pending
          refresh_prompt
          @notice.call("MCP tools changed. This message refreshes the prompt cache.") if @mcp_requested
        end
        @mcp_requested = true
        return unless @stale

        @stale = false
        change
      end

      private

      def refresh_prompt
        @choice.skills = @resources.skills.prompt
        @prompt = Fiber.blocking { prompt_for(@model) }
        @stale = true
      end
    end
  end
end
