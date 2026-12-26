# frozen_string_literal: true

module TLRuby
  module TUI
    class Keybindings
      # What the keys of the user's keybindings.json take from other actions, so
      # that a key does one thing where it is pressed, and what cannot be had.
      # A key is taken where both actions are read and stays where one of them
      # alone is.
      class Claims
        # Where keys are read: the input box, an open list, and the search of
        # the conversation.
        PLACES = %i[box list search].freeze
        NOWHERE = [] #: Array[Symbol]
        # Read only where a list is open.
        LIST_ONLY = /\A(?:tui\.select\.|app\.session\.|tui\.input\.tab\z)/
        # Read in a list as in the box.
        IN_LISTS = %w[app.interrupt app.clear app.suspend tui.editor.cursorLeft tui.editor.cursorRight
                      tui.editor.cursorLineStart tui.editor.cursorLineEnd tui.editor.deleteCharBackward
                      tui.editor.deleteCharForward].freeze
        # Read only while the conversation is searched, and as in the box there.
        SEARCH_ONLY = /\Atui\.altScreen\.search(?:Next|Previous|Close)\z/
        IN_SEARCH = %w[app.interrupt app.clear app.suspend tui.editor.deleteCharBackward tui.altScreen.pageUp
                       tui.altScreen.pageDown tui.altScreen.top tui.altScreen.bottom tui.altScreen.search].freeze
        # Act in an empty box only, where these others of the box do nothing.
        EMPTY_ONLY = %w[app.exit app.help.show].freeze
        NOTHING_TO_DO_THERE = /\Atui\.editor\.(?:delete|jump|cursor(?!Up|Down))/
        # What one key of these, at least, is left for in the box.
        WAYS = { "app.interrupt" => "stop a run", "app.clear" => "quit", "app.exit" => "quit" }.freeze
        # Offered a key before the others are.
        FIRST = %w[app.interrupt app.clear app.suspend].freeze
        SECOND = /\A(?:app\.message\.copy\z|app\.tools\.expand\z|tui\.altScreen\.|app\.session\.)/
        # What a terminal without the enhanced keyboard sends for Ctrl with
        # these: [what arrives, whether Ctrl is still seen].
        SENT = { "-" => ["7", true], "_" => ["7", true], "\\" => ["4", true], "]" => ["5", true], "^" => ["6", true],
                 "i" => ["tab", false], "m" => ["enter", false], "[" => ["escape", false],
                 "h" => ["backspace", false] }.freeze #: Hash[String, [String, bool]]
        # How many of one kind the one line names.
        NAMED_AT_MOST = 3

        def self.list_only?(action) = action.match?(LIST_ONLY)

        # The keys each action of the file asks for beyond its default ones.
        # @dynamic claimed
        attr_reader :claimed

        # Takes from +keys+ what the actions in +mine+, those the file sets,
        # have beyond their +defaults+.
        def initialize(keys, defaults, mine)
          @keys = keys
          @mine = mine
          @claimed = mine.sort_by { |action| rank(action) }.to_h do |action|
            [action, spelled(keys.fetch(action)) - spelled(defaults.fetch(action))]
          end
          # Where a key that an action still has does not act.
          @gone = {} #: Hash[[String, String], Array[Symbol]]
          @kept = [] #: Array[String]
          @lost = {} #: Hash[[String, String], Array[String]]
          @claimed.each { |action, taken| taken.each { |key| take(action, key) } }
        end

        def gone?(action, key, place) = @gone.fetch([key, action], NOWHERE).include?(place)

        # One line of what the user asked for and cannot have, or nil.
        def clash
          lost = @lost.map { |(key, winner), losers| "#{key} is #{winner}, not #{listed(losers)}" }
          said = @kept + unreachable + lost + alike
          return if said.empty?

          more = said.size - NAMED_AT_MOST
          "#{FILE}: #{said.first(NAMED_AT_MOST).join("; ")}#{" and #{more} more" if more.positive?}"
        end

        private

        def rank(action)
          tier = if FIRST.include?(action) then 0
                 else action.match?(SECOND) ? 1 : 2
                 end
          [tier, DEFAULTS.keys.index(action).to_i]
        end

        def spelled(keys) = keys.map { |key| Keybindings.parse(key) }

        def holds?(action, key) = spelled(@keys.fetch(action)).include?(key)

        # The places where +key+ does +action+.
        def where(action, key)
          holds?(action, key) ? places(action) - @gone.fetch([key, action], NOWHERE) : NOWHERE
        end

        def take(winner, key)
          DEFAULTS.each_key do |other|
            next if other == winner || idle_beside?(winner, other) || idle_beside?(other, winner)

            shared = where(winner, key) & where(other, key)
            next if shared.empty?

            if shared.include?(:box) && last_way?(other, key) && !last_way?(winner, key)
              drop(winner, key, shared)
              @kept << "#{key} stays #{other}, not #{winner}: the file leaves no other key to #{WAYS[other]}"
            else
              drop(other, key, shared)
              (@lost[[key, winner]] ||= []) << other if @mine.include?(other)
            end
          end
        end

        def drop(action, key, shared)
          gone = @gone.fetch([key, action], NOWHERE) | shared
          @gone[[key, action]] = gone
          return unless (places(action) - gone).empty?

          @keys[action] = @keys.fetch(action).reject { |written| Keybindings.parse(written) == key }
        end

        def box_keys(action) = spelled(@keys.fetch(action)).reject { |key| gone?(action, key, :box) }

        # Whether without this key of +action+ nothing is left to do what it does.
        def last_way?(action, key)
          purpose = WAYS[action] or return false
          WAYS.none? do |name, what|
            what == purpose && box_keys(name).any? { |one| name != action || one != key }
          end
        end

        # What an empty list of keys, which turns an action off, has left
        # without any.
        def unreachable
          WAYS.values.uniq.filter_map do |purpose|
            next if WAYS.any? { |name, what| what == purpose && !box_keys(name).empty? }

            purpose == "quit" ? "no key quits; /quit does" : "no key stops a run"
          end
        end

        def idle_beside?(one, other) = EMPTY_ONLY.include?(one) && other.match?(NOTHING_TO_DO_THERE)

        def places(action)
          return [:list] if Claims.list_only?(action)
          return [:search] if action.match?(SEARCH_ONLY)

          [:box, (:list if IN_LISTS.include?(action)), (:search if IN_SEARCH.include?(action))].compact
        end

        # The keys asked for that arrive as the key of another action.
        def alike
          @claimed.flat_map do |action, taken|
            taken.filter_map do |key|
              sent = sent_as(key)
              next if sent == key || !holds?(action, key) || holds?(action, sent)

              other = DEFAULTS.each_key.find { |name| holds?(name, sent) }
              "some terminals send #{key} as #{sent} (#{other})" if other
            end
          end
        end

        def sent_as(key)
          held = key.split(/\+(?=.)/)
          base = held.pop.to_s
          return key unless held.include?("ctrl")

          held -= ["shift"] if base.match?(/\A[a-z]\z/)
          found = SENT.fetch(base, [base, true]) #: [String, bool]
          arrives, control = found
          held -= ["ctrl"] unless control
          Keybindings.id(held, arrives)
        end

        def listed(names)
          more = names.size - NAMED_AT_MOST
          "#{names.first(NAMED_AT_MOST).join(", ")}#{" and #{more} more" if more.positive?}"
        end
      end
    end
  end
end
