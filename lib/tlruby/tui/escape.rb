# frozen_string_literal: true

# The order of Esc is tlruby's own. How queued messages come back to the input
# box follows Pi's interactive mode (packages/coding-agent/src/modes/interactive
# at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../llm/message"

module TLRuby
  module TUI
    # What an Esc and a Ctrl+C do, decided in one place from what is going on,
    # and what the bottom row says about a second press. It only answers; the
    # caller does what was answered.
    class Escape
      # What is going on when the key comes.
      class State
        # @dynamic menu, subagent, compacting, retrying, working, draft, branches
        attr_reader :menu, :subagent, :compacting, :retrying, :working, :draft, :branches

        # +menu+ is any open list, question or search, +subagent+ a subagent's
        # conversation being looked at, +draft+ the text of the input box, and
        # +branches+ whether there is a list of branches to open.
        def initialize(menu: false, subagent: false, compacting: false, retrying: false, working: false, draft: "",
                       branches: false)
          @menu = menu
          @subagent = subagent
          @compacting = compacting
          @retrying = retrying
          @working = working
          @draft = draft
          @branches = branches
        end
      end

      # What comes back to the input box: its text, and the number of images
      # that it cannot hold.
      class Restored
        # @dynamic text, images
        attr_reader :text, :images

        def initialize(text, images)
          @text = text
          @images = images
        end
      end

      # What the last press left behind: what a second one would do, whether a
      # draft was cleared, the draft it was made over, and until when it counts.
      class Note
        # @dynamic offer, cleared, draft, expires
        attr_reader :offer, :cleared, :draft, :expires

        def initialize(expires:, offer: nil, cleared: false, draft: "")
          @offer = offer
          @cleared = cleared
          @draft = draft
          @expires = expires
        end
      end

      # The longest between the two Escs of a pair: long enough to read what the
      # second one does.
      TWICE_SECONDS = 2.0
      # The longest between the two Ctrl+Cs that quit.
      QUIT_SECONDS = 2.0
      # How long after something was stopped a further press still belongs to
      # the one that stopped it.
      SETTLE_SECONDS = 0.5
      # Without the enhanced keyboard a held key comes as one press after
      # another, 30 to 90 ms apart once it repeats. A press that follows one of
      # its key waits this long for a further one.
      HOLD_SECONDS = 0.1

      # The key of each second press and what it does.
      OFFERS = { quit: ["app.clear", "exit"], clear_draft: ["app.interrupt", "clear"],
                 open_branches: ["app.interrupt", "open branches"] }.freeze #: Hash[offer, [String, String]]
      LABELS = { "escape" => "Esc", "up" => "↑", "down" => "↓", "left" => "←", "right" => "→" }.freeze

      # Moves the text of +editor+ into +history+, where the up key finds it
      # again, and empties the box.
      def self.clear_draft(editor, history)
        history.add(editor.text)
        editor.replace("")
      end

      # +contents+, which waited to be sent, come back before +draft+.
      def self.restore(contents, draft)
        images = 0
        texts = contents.map do |content|
          next content if content.is_a?(String)

          images += content.count { |block| block.is_a?(LLM::Image) }
          content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join
        end #: Array[String]
        Restored.new([*texts, draft].reject { |text| text.strip.empty? }.join("\n\n"), images)
      end

      # Set where the terminal does not say that a key is held.
      # @dynamic plain_repeats=
      attr_writer :plain_repeats

      # +clock+ gives seconds that only go forward.
      def initialize(clock:)
        @clock = clock
        @note = nil #: Note?
        @stopped = nil #: Float?
        @plain_repeats = false
        # The action of the last press of Esc or Ctrl+C, and when it came.
        @last = nil #: [String, Float]?
        # The press that waits for its wait to end.
        @waiting = nil #: [String, Float]?
        @pressed = nil #: Float?
      end

      # Whether the press of +action+, nil for any other key, is to be acted on
      # now. Where a held key comes as presses, one that follows another of its
      # key waits instead, so that a second press is told from a held key: it is
      # dropped when a further one comes within HOLD_SECONDS.
      def admit(action)
        return true unless @plain_repeats

        at = @clock.call
        last = @last
        @last = ([action, at] if action)
        return true unless action && last && last.first == action

        @waiting = ([action, at] if at - last.last >= HOLD_SECONDS)
        false
      end

      # When the wait of the press that waits ends, or nil.
      def waits_until
        waiting = @waiting
        waiting.last + HOLD_SECONDS if waiting
      end

      # Yields for the press that waits, if its wait is over or +now+ says not
      # to wait any longer. What is pressed in the block counts from when the
      # key came.
      def release(now: false)
        waiting = @waiting
        return unless waiting && (now || @clock.call >= waiting.last + HOLD_SECONDS)

        @waiting = nil
        @pressed = waiting.last
        begin
          yield
        ensure
          @pressed = nil
        end
      end

      # :close_menu, :leave_subagent, :cancel_compaction, :cancel_retry,
      # :interrupt, :clear_draft, :open_branches, the first presses of the last
      # two :hint_clear and :hint_branches, or :ignore.
      def next_action(state)
        at = pressed_at
        note = live(at)
        @note = nil
        return :close_menu if state.menu
        return :leave_subagent if state.subagent
        return :ignore if settling?(at)

        stop = stopping(state)
        return pair(note, state, at) unless stop

        @stopped = at
        stop
      end

      # :quit for a second Ctrl+C within QUIT_SECONDS, else :close_menu or
      # :clear_draft. +draft+ is the text of the input box. One that only closes
      # a menu is not the first of two: the draft would be lost unsaid.
      def clear_action(menu: false, draft: "")
        at = pressed_at
        if menu
          forget
          return :close_menu
        end
        if live(at)&.offer == :quit
          forget
          return :quit
        end

        @note = Note.new(offer: :quit, cleared: !draft.strip.empty?, expires: at + QUIT_SECONDS)
        :clear_draft
      end

      # Any other key: the next press is a first one, and no longer follows
      # what was stopped.
      def forget
        @note = @stopped = nil
      end

      # When the note of the last press stops counting, or nil.
      def expires = @note&.expires

      # What the bottom row may say at +at+, the fullest first, or nil. +keys+
      # names the keys.
      def hint(keys, at = @clock.call)
        note = live(at) or return
        restore = label(keys, "tui.editor.cursorUp") if note.cleared
        cleared = "Cleared · #{restore} to restore" if restore
        offer = note.offer
        return (cleared ? [cleared] : nil) unless offer

        action, what = OFFERS.fetch(offer)
        again = "#{label(keys, action)} again to #{what}"
        forms = [[cleared, "Press #{again}"], [cleared, again], [again]]
        forms.map { |parts| parts.compact.join(" · ") }.uniq
      end

      private

      def pressed_at = @pressed || @clock.call

      def live(at)
        note = @note
        note if note && at < note.expires
      end

      # "ctrl+c" as "Ctrl+C", the first key set for +action+.
      def label(keys, action)
        key = keys.keys(action).first or return
        key.split(/\+(?=.)/).map { |part| LABELS.fetch(part) { part.capitalize } }.join("+")
      end

      # A press that follows on the heels of one that stopped something, which
      # keeps the burst going.
      def settling?(at)
        stopped = @stopped
        return false unless stopped && at - stopped < SETTLE_SECONDS

        @stopped = at
        true
      end

      def stopping(state)
        return :cancel_compaction if state.compacting
        return :cancel_retry if state.retrying

        :interrupt if state.working
      end

      def pair(note, state, at)
        draft = state.draft
        empty = draft.strip.empty?
        return :ignore if empty && !state.branches

        offer = empty ? :open_branches : :clear_draft #: :open_branches | :clear_draft
        if note && note.offer == offer && note.draft == draft
          @note = Note.new(cleared: true, expires: at + QUIT_SECONDS) unless empty
          return offer
        end

        @note = Note.new(offer: offer, draft: draft, expires: at + TWICE_SECONDS)
        empty ? :hint_branches : :hint_clear
      end
    end
  end
end
