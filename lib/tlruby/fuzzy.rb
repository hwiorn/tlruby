# frozen_string_literal: true

# Adapted from Pi (packages/tui/src/fuzzy.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE. The places of the matched
# characters, what a search keeps from key to key and the shorter search of a
# word typed as it is are tlruby's.

module TLRuby
  # Matching as Pi does it for its search lists: the characters of each word of
  # the query occur in the text in order. A lower score is a better match.
  module Fuzzy
    # What a word starts after.
    BOUNDARY = "[[:space:]\\-_./:]"
    # Matches only at the place it is asked about, and makes no string.
    SEPARATOR_HERE = Regexp.new("\\G#{BOUNDARY}")
    # Stands for any character outside ASCII in the plain copy of a text.
    MASK = "\u0001"
    WIDE_SPACE = /[[:space:]&&[^\u0000-\u007F]]/
    # The bytes a wide space can start with in UTF-8, far quicker to look for.
    WIDE_SPACE_LEAD = /[\xC2\xE1-\xE3]/n
    # The bytes of a character outside ASCII in UTF-8: its first and the rest.
    LEAD_BYTES = "\xC0-\xFF".b.freeze
    CONTINUATION_BYTES = "\x80-\xBF".b.freeze

    class Match
      # @dynamic score, positions
      attr_reader :score, :positions

      def initialize(score, positions)
        @score = score
        @positions = positions
      end
    end

    # One item of a filtered list with where it matched.
    class Found
      # @dynamic item, score
      attr_reader :item, :score

      def initialize(item, score, tokens, lower)
        @item = item
        @score = score
        @tokens = tokens
        @lower = lower
      end

      # The places of the matched characters in the text, in order. They are
      # worked out when asked for, which a list does for the rows it shows.
      def positions = Fuzzy.positions(@tokens, @lower)
    end

    # A list being searched as the query is typed. Each text is put in lower case
    # once, and what a word scored is kept: a word that begins with an earlier
    # one matches only where that one did, also when its letters and digits are
    # read the other way round. A word in ASCII is looked for in the plain copy
    # of a text, where finding a place does not mean counting up to it.
    class Search
      # What one word of the query scored so far.
      class Word
        # @dynamic token, scores
        attr_reader :token, :scores

        def initialize(token, scores)
          @token = token
          @scores = scores
        end
      end

      # The block gives the text of an item.
      def initialize(items)
        @items = items.dup
        @lowers = [] #: Array[String]
        @items.each { |item| @lowers << Fuzzy.lower(yield(item)) }
        # The plain copies, each made when a word first needs it.
        @plains = [] #: Array[String?]
        @words = {} #: Hash[String, Word]
      end

      # The items that match every word of +query+: the best first, those that
      # score the same in the order of the list. A blank query gives them all.
      def filter(query)
        typed = Fuzzy.words(query)
        forget(typed)
        words = typed.map { |text| word(text) }
        tokens = words.map(&:token)
        matching(words).group_by { |place| total(words, place) }.sort_by(&:first)
                       .flat_map { |score, places| places.map { |place| found(place, score, tokens) } }
      end

      private

      # Keeps the words the query now begins with, so that deleting what was
      # typed finds them again, and no others.
      def forget(typed)
        @words.select! { |text, _| typed.any? { |word| word.start_with?(text) } }
      end

      def word(typed)
        kept = @words[typed]
        return kept if kept

        earlier = @words.keys.select { |text| typed.start_with?(text) }.max_by(&:length)
        scores = Array.new(@lowers.size) #: Array[Float | false | nil]
        # What did not match the shorter word does not match this one.
        @words.fetch(earlier).scores.each_with_index { |score, place| scores[place] = false if score == false } if earlier
        @words[typed] = Word.new(Token.new(typed), scores)
      end

      # Its scores are looked up and filled here rather than through a method a
      # place: this runs for every item and word at every key.
      def matching(words)
        size = @lowers.size
        return (0...size).to_a if words.empty?

        first = words.fetch(0)
        token = first.token
        scores = first.scores
        plain = token.plain?
        places = [] #: Array[Integer]
        place = 0
        while place < size
          known = scores[place]
          matched =
            if known.nil?
              scores[place] = token.score(plain ? plain_at(place) : @lowers.fetch(place)) || false
            else
              known
            end
          places << place if matched
          place += 1
        end
        return places if words.size == 1

        words.drop(1).each do |word|
          token = word.token
          scores = word.scores
          plain = token.plain?
          places.select! do |idx|
            known = scores[idx]
            next known unless known.nil?

            scores[idx] = token.score(plain ? plain_at(idx) : @lowers.fetch(idx)) || false
          end
        end
        places
      end

      def plain_at(place) = @plains[place] ||= Fuzzy.plain(@lowers.fetch(place))

      # Added up in the order of the words, as Pi adds them.
      def total(words, place)
        sum = 0.0
        words.each do |word|
          score = word.scores[place]
          sum += score if score
        end
        sum
      end

      def found(place, score, tokens) = Found.new(@items.fetch(place), score, tokens, @lowers.fetch(place))
    end

    # One word of a query as it is typed.
    class Pattern
      # A match is looked for again wherever this start of the word occurs.
      ANCHOR = /\A(?:[a-z]{2,}|[0-9]{2,})/
      # Up to this length, starting later always costs less than the wider gap
      # after the anchor, at 2 a character, saves at 0.1 a character of it.
      SHORT_ANCHOR = 19

      def initialize(text)
        @text = text
        @chars = text.chars
        @head = @chars.fetch(0)
        @anchor = text[ANCHOR] || text
        @whole = @anchor == text #: bool
        # The word after what ends one. With the class first and not looked
        # behind for, the search can go straight to the characters of the word.
        @at_boundary = (Regexp.new("#{BOUNDARY}#{Regexp.escape(text)}") if @whole)
        # Whether the character before each one of the word ends a word, for
        # when the two are matched next to each other.
        @after = [false, *@chars.map { |char| SEPARATOR_HERE.match?(char) }]
        # The scores of runs of the word, by where they start and whether a word
        # starts there: they are the same in every text.
        @runs = [] #: Array[Float?]
      end

      # The best score of the word in +lower+, a text in lower case, or nil when
      # it is not in it. Yields where the best match starts.
      #
      # When the anchor is the whole word, a match started at each of its
      # occurrences is a run of the same characters: those differ only in where
      # they start, so the first run and the first one at a word boundary beat
      # every other. Pi tries them all.
      def score(lower)
        return if @text.length > lower.length

        first = lower.index(@head) or return
        # One character matches where it first is, or better where a word starts
        # with it, at 0.1 a character of the way there.
        if @chars.size == 1
          start = first
          # Pi counts a match at the very start as following on.
          best = first.zero? ? -15.0 : first * 0.1
          edge = (starts?(lower, first) ? first : at_boundary(lower, first)) unless first.zero?
          if edge && (found = (edge * 0.1) - 10) < best
            best = found
            start = edge
          end
        else
          plain = (lower.index(@text, first) if @whole)
          # Where the word stands whole at its first character, the first match is
          # that run, whose score is known.
          best = plain == first ? run_score(lower, first) : walk(lower, first)
          return unless best

          start = first
          if !@whole
            # @type var from: Integer?
            from = lower.index(@anchor, first + 1)
            while from
              later = lower.index(@anchor, from + 1)
              unless later && overtaken?(lower, from, later)
                break unless (found = walk(lower, from))

                if found < best
                  best = found
                  start = from
                end
              end
              from = later
            end
          elsif plain
            if plain > first && (found = run_score(lower, plain)) < best
              best = found
              start = plain
            end
            if !starts?(lower, plain) && (edge = at_boundary(lower, plain)) && (found = run_score(lower, edge)) < best
              best = found
              start = edge
            end
          end
        end
        yield start if block_given?
        @text == lower ? best - 100 : best
      end

      def positions(lower)
        start = nil #: Integer?
        score(lower) { |found| start = found }
        places = [] #: Array[Integer]
        walk(lower, start, places) if start
        places
      end

      private

      # The score of the first place of each character in turn from +from+ on, or
      # nil; the places go +into+. It runs for every item at every key, hence one
      # plain loop.
      def walk(lower, from, into = nil)
        total = 0.0
        last = -1
        run = 0
        typed = 0
        while typed < @chars.size
          char = @chars[typed] #: String
          place = lower.index(char, from)
          return unless place

          adjacent = last == place - 1
          if adjacent
            run += 1
            total -= run * 5
          else
            run = 0
            total += (place - last - 1) * 2 if last >= 0
          end
          total -= 10 if place.zero? || (adjacent ? @after[typed] : SEPARATOR_HERE.match?(lower, place - 1))
          total += place * 0.1
          into&.push(place)
          last = place
          from = place + 1
          typed += 1
        end
        total
      end

      # Whether the match from +later+ surely beats the one from +start+, so that
      # the latter need not be scored: both go on from the same place after the
      # anchor, and the later one is at a word boundary if the earlier one is.
      def overtaken?(lower, start, later)
        size = @anchor.length
        after = lower.index(@chars.fetch(size), start + size)
        return false unless after && after >= later + size && size <= SHORT_ANCHOR

        starts?(lower, later) || !starts?(lower, start)
      end

      # The score of the word standing whole at +start+.
      def run_score(lower, start)
        @runs[(start * 2) + (starts?(lower, start) ? 1 : 0)] ||= walk(lower, start) #: Float
      end

      def starts?(lower, place) = place.zero? || SEPARATOR_HERE.match?(lower, place - 1)

      # The first place after +at+ where the word stands whole and a word starts,
      # or nil; +at+ itself is not such a place.
      def at_boundary(lower, at)
        boundary = @at_boundary or return
        before = lower.index(boundary, at) #: Integer?
        before + 1 if before
      end
    end

    # A word of a query, also read with its letters and digits the other way
    # round: "codex52" finds "5.2-codex".
    class Token
      SWAPS = [/\A([a-z]+)([0-9]+)\z/, /\A([0-9]+)([a-z]+)\z/].freeze
      SWAP_PENALTY = 5

      def initialize(text)
        # One character is found fast enough in the text itself, and the first
        # key has enough to do.
        @plain = text.length > 1 && text.ascii_only? && !text.include?(MASK)
        @pattern = Pattern.new(text)
        parts = SWAPS.filter_map { |swap| swap.match(text) }.first
        @swapped = (Pattern.new("#{parts[2]}#{parts[1]}") if parts)
      end

      # Whether to look for the word in the plain copy of a text, where it scores
      # the same.
      def plain? = @plain

      # The score of the better reading, or nil when neither is in +lower+.
      # Yields the reading that won.
      def score(lower)
        primary = @pattern.score(lower)
        swapped = @swapped
        other = swapped&.score(lower)
        if swapped && other && !(primary && primary <= other + SWAP_PENALTY)
          yield swapped if block_given?
          return other + SWAP_PENALTY
        end
        yield @pattern if primary && block_given?
        primary
      end

      def positions(lower)
        winner = nil #: Pattern?
        score(lower) { |pattern| winner = pattern }
        none = [] #: Array[Integer]
        winner ? winner.positions(lower) : none
      end
    end

    # The match of +text+ against every word of +query+, or nil when one of them
    # is not in it. A blank query matches with score 0.
    def self.match(query, text)
      tokens = words(query).map { |word| Token.new(word) }
      lower = lower(text)
      total = 0.0
      tokens.each do |token|
        score = token.score(lower)
        return unless score

        total += score
      end
      Match.new(total, positions(tokens, lower))
    end

    def self.words(query) = query.split(%r{[[:space:]/]+}).reject(&:empty?).map(&:downcase)

    # In lower case, one character for each character of +text+, so that places
    # in it are places in +text+.
    def self.lower(text)
      return text.downcase if text.ascii_only?

      text = text.scrub unless text.valid_encoding?
      lower = text.downcase
      return lower if lower.length == text.length

      text.each_char.map { |char| char.downcase.length == 1 ? char.downcase : char }.join
    end

    # +lower+ with every character outside ASCII made one that no word in ASCII
    # holds, or a space where it was one. The places stay as they were.
    def self.plain(lower)
      return lower if lower.ascii_only?

      lower = lower.gsub(WIDE_SPACE, " ") if lower.b.match?(WIDE_SPACE_LEAD)
      # Byte by byte, far quicker than character by character: without the bytes
      # that continue a character, one is left of each.
      bytes = lower.b
      bytes.delete!(CONTINUATION_BYTES)
      bytes.tr!(LEAD_BYTES, MASK)
      bytes.force_encoding(Encoding::UTF_8)
    end

    def self.positions(tokens, lower) = tokens.flat_map { |token| token.positions(lower) }.uniq.sort
  end
end
