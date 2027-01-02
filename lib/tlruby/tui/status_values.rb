# frozen_string_literal: true

require_relative "../llm/message"
require_relative "../usage"

module TLRuby
  module TUI
    # Tells plugins what a status area shows of the conversation, with the
    # event status_values, before the first frame that follows a change of it:
    # :provider, :model_name, :context_tokens (nil after a summary until the
    # next reply), :context_window, :last (the last reply's usage), :cost in
    # dollars, :limit_until and :screen_returns (how often the terminal came
    # back from another program).
    class App
      private

      def tell_status_values
        @status.label = @registry&.model_label
        heard = @registry&.hooks&.observers("status_values")
        session = @session
        return if !heard || heard.empty? || !session

        spec = @live&.spec
        # Looked at before every frame, so it costs no more than looking.
        seen = [session, session.leaf_id, session.entries.size, spec, @limit_until, @screen&.returns, heard, @status.label]
        return if seen == @told

        @told = seen
        values = status_values(session, spec)
        heard.each { |hook| tell(hook, values) }
      end

      def status_values(session, spec)
        branch = session.branch
        { provider: @live&.model&.provider, model_name: @status.label || spec&.name,
          context_tokens: Usage.in_context(branch), context_window: spec&.context_window,
          last: Usage.last_reply(branch), cost: spent(session_tally(session), spec),
          limit_until: @limit_until, screen_returns: @screen&.returns.to_i }.freeze
      end

      def session_tally(session)
        Usage.of_entries(session.entries) { |provider, id, usage| @live&.free_reply?(provider, id, usage) }
      end

      # What the session cost, replies and summaries of every branch. Before
      # anything was paid that is 0 for a model whose price is known, and nil
      # where a price is not known.
      def spent(tally, spec)
        return tally.cost if tally.priced?

        0.0 if !tally.unpriced? && spec&.cost_of(LLM::Usage.new)
      end

      def tell(hook, values)
        hook.call(values)
      rescue StandardError, ScriptError, SystemStackError
        # The plugin's context has reported it; the next plugin is still told.
        nil
      end
    end
  end
end
