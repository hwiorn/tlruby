# frozen_string_literal: true

require_relative "pacing"
require_relative "terminal_progress"

module TLRuby
  module TUI
    # The even pace at which a streamed answer appears, and what the terminal is
    # told of the work: its title and its progress. Only what is drawn is paced:
    # the message and the session hold all that arrived.
    class App
      private

      # A message_end hook may have put other content in the place of what
      # arrived. An entry only grows, so what does not go on from it is taken
      # off the screen, to be said again whole.
      def take_back_changed(message)
        return if @parts.all? { |place, entry| entry.continued_by?(content_at(message, place, entry.kind)) }

        @paced = nil
        @parts.each_value(&:clear)
        @parts = {}
        @glow.clear
        @glowing = nil
      end

      # The text of the block at +place+ of +message+, if it is of +kind+.
      def content_at(message, place, kind)
        case (block = message.content[place])
        when LLM::Text then block.text if kind == :assistant
        when LLM::Thinking then block.thinking if kind == :thinking
        end
      end

      # Gives +entry+ the +text+ of its block: at an even pace while it is the
      # one that grows, at once otherwise. The words of the status row follow
      # what arrives, not what is shown.
      def take_in(entry, text, live:, growing:)
        fresh = if growing then pace(entry, text)
                elsif @paced&.first.equal?(entry) then flush(text)
                else words?(reveal(entry, text, glow: live))
                end
        @writing = entry.kind == :assistant if fresh
      end

      # True when +text+ brought something new to read.
      def pace(entry, text)
        entry_paced, pacing = @paced
        unless entry_paced.equal?(entry) && pacing
          flush
          pacing = Pacing.new(even: @motion.moves?)
          @paced = [entry, pacing]
        end
        return false unless pacing.push(text, at: now)

        # None of it waits where nothing is to move, and where many lines came.
        flush if pacing.settles.zero?
        words?(text)
      end

      def words?(text) = text.scrub.match?(/[^[:space:]]/)

      # Returns what of +text+ the entry did not have yet. With +glow+ the new
      # letters of an answer light up from +at+ on.
      def reveal(entry, text, glow: true, at: now)
        added = entry.update(text)
        arrived(entry, added, at) if glow && entry.kind == :assistant
        added
      end

      # Shows all that has arrived of the block being streamed, or +final+ for
      # it. Nil, so that it never says that something arrived.
      def flush(final = nil)
        entry, pacing = @paced
        return unless entry && pacing

        reveal(entry, final ? pacing.finish(final) : pacing.finish)
        nil
      end

      # What the frame of +at+ shows of the text that waits. Behind a list or a
      # session, and in a wait for a limit, none waits: nothing there is drawn
      # anew for it.
      def reveal_paced(at)
        entry, pacing = @paced
        return unless entry && pacing && pacing.settles.positive?
        return flush if @window || @limit_until || at >= pacing.settles

        reveal(entry, pacing.shown(at), at: at)
      end

      # The next frame for text that waits, as soon after the last one as a
      # change is shown, and later when drawing takes much.
      def paced_due
        _, pacing = @paced
        return unless pacing && !@window && !@limit_until && @shown < pacing.settles

        @drawn + [@motion.change_seconds, @cost * Motion::LOAD].max.to_f
      end

      # Nothing is written while the terminal is lent to another program.
      def tell_terminal(at)
        screen = @screen
        return unless screen&.open?

        session_label = @session&.name || @session&.id&.slice(0, 8)
        bytes = @progress.show(@activity&.phase, folder: @cwd, session: session_label, at: at)
        bytes += @progress.alert(@activity&.phase, folder: @cwd, session: session_label)
        # With the fiber blocking: in the reactor's way of writing, Ruby warns
        # about IO::Buffer on the screen.
        Fiber.blocking { screen.write(bytes) } unless bytes.empty?
      end

      def notify_terminal(message)
        screen = @screen
        return unless screen&.open?

        session_label = @session&.name || @session&.id&.slice(0, 8)
        bytes = @progress.notify_event(message, folder: @cwd, session: session_label)
        Fiber.blocking { screen.write(bytes) } unless bytes.empty?
      end

      # When the terminal must be told again before it forgets.
      def progress_due = (@progress.due if @screen&.open?)
    end
  end
end
