# frozen_string_literal: true

require_relative "../fuzzy"
require_relative "../key_mask"
require_relative "../skill_call"
require_relative "entry"

module TLRuby
  module Session
    # What is typed in the resume list, searched in the title, folder and id of
    # each session and in what the user and the model said in it. Nothing is
    # written anywhere: the texts are read from the session files when something
    # is typed, and no more of them than Texts::LIMIT stay in memory.
    module Search
      # How long one step of reading and searching goes on, in seconds.
      SLICE = 0.008

      # The part of a text around a match: what is +before+ it, and the match
      # with what is +after+ it.
      Excerpt = Data.define(:before, :after)

      # A session that matches. The lower +score+ the better; +excerpt+ is nil
      # unless the session needed its messages to match.
      Hit = Data.define(:score, :excerpt)

      # What is searched of a session without reading it. +folder+ is +cwd+ as
      # the screen writes it.
      Head = Data.define(:title, :id, :cwd, :folder)

      # Reopened for the methods, which the signature knows.
      class Head
        # @dynamic initialize, title, id, cwd, folder
        SKILL = /\A<skill name="([^"]+)"/

        # A session that begins with a called skill has its name for a title:
        # the text of the skill is not something the user typed.
        def self.of(info, folder)
          title = info.name || info.first_message.to_s
          skill = title[SKILL, 1]
          new(title: skill ? "[skill] #{skill}" : title.scrub, id: info.id.scrub, cwd: info.cwd.scrub,
              folder: folder.scrub)
        end
      end

      # The rules of the query are those of Pi: words, "phrases" and re:pattern.
      # Adapted from Pi (packages/coding-agent/src/modes/interactive/components/
      # session-selector-search.ts at 9d2e941), MIT License,
      # Copyright (c) 2026 Earendil Inc. See NOTICE.
      class Query
        # How long one match of a pattern of the user's may take, in seconds.
        TIMEOUT = 0.1
        PARTS = /"([^"]*)"|([^[:space:]"]+)/
        # The tiers, best first: literally in the title, literally anywhere
        # else, scattered over the title or the folder.
        TITLE = 0.0
        TEXT = 1_000_000.0
        SCATTERED = 2_000_000.0

        # +pattern+ finds the part as it is written, +fuzzy+ its characters
        # scattered; a phrase and a pattern of the user's have no +fuzzy+.
        Part = Data.define(:pattern, :fuzzy)

        # Why nothing is searched, or nil.
        # @dynamic error
        attr_reader :error

        def initialize(typed)
          text = typed.strip
          @error = nil #: String?
          @parts = [] #: Array[Part]
          text.start_with?("re:") ? pattern(text.delete_prefix("re:").strip) : words(text)
        end

        # Whether there is nothing to search for.
        def blank? = @parts.empty? && !@error

        # The match of +head+ and +text+, what was said, which is nil while the
        # file is not read. The second value is whether reading could change
        # nothing.
        def judge(head, text)
          score = 0.0
          first = nil #: MatchData?
          settled = true
          @parts.each do |part|
            if part.pattern.match?(head.title) then score += TITLE + (closeness(part, head.title) || 0.0)
            elsif [head.id, head.cwd, head.folder].any? { |text| part.pattern.match?(text) } then score += TEXT
            else
              settled = false
              if text && (found = part.pattern.match(text))
                score += TEXT
                first = found if !first || found.begin(0).to_i < first.begin(0).to_i
              else
                # Not over the whole path: what all folders begin with would
                # make every session match.
                loose = [closeness(part, head.title), closeness(part, head.folder)].compact.min
                return [nil, false] unless loose

                score += SCATTERED + loose
              end
            end
          end
          [Hit.new(score: score, excerpt: first && excerpt(first)), settled]
        end

        private

        # An unclosed quote is one of the characters, as in Pi.
        def words(text)
          if text.count('"').odd?
            text.split.each { |word| word(word) }
          else
            text.scan(PARTS) do |phrase, word|
              # One of the two is nil, and a word is never empty.
              next word(word.to_s) unless word.to_s.empty?

              said = phrase.to_s.split
              next if said.empty?

              @parts << Part.new(pattern: literal(said.map { |one| Regexp.escape(one) }.join("\\s+")), fuzzy: nil)
            end
          end
        end

        def word(word)
          @parts << Part.new(pattern: literal(Regexp.escape(word)), fuzzy: Fuzzy::Token.new(word.downcase))
        end

        def literal(source) = Regexp.new(source, Regexp::IGNORECASE)

        def pattern(source)
          return @error = "Empty pattern" if source.empty?

          @parts << Part.new(pattern: Regexp.new(source, Regexp::IGNORECASE, timeout: TIMEOUT), fuzzy: nil)
        rescue RegexpError => error
          @error = "Bad pattern: #{error.message}"
        end

        def closeness(part, text)
          fuzzy = part.fuzzy or return
          lower = Fuzzy.lower(text)
          fuzzy.score(fuzzy.plain? ? Fuzzy.plain(lower) : lower)
        end

        # Of the one message the match is in.
        def excerpt(found)
          text = found.string
          at = found.begin(0).to_i
          before = text[[at - 40, 0].max...at].to_s.split(Texts::BETWEEN, -1).last.to_s
          after = text[at, 160].to_s.split(Texts::BETWEEN, -1).first.to_s
          Excerpt.new(before: before.gsub(/[[:space:]]+/, " "), after: after.gsub(/[[:space:]]+/, " "))
        end
      end

      # What the user and the model said in session files. Tool output, thinking
      # and what the program added are left out, and keys are masked. A large
      # file is read over several calls. The texts read last stay in memory up to
      # +limit+ bytes: the first ones found are kept, since every search reads
      # the files in the same order, and the others are read again.
      class Texts
        LIMIT = 32 * 1024 * 1024
        # Between two messages: no phrase reaches over it.
        BETWEEN = "\n\u0000\n"
        # A line without one of these holds no words of either; it is not parsed.
        SPEAKERS = ['"role":"user"', '"role":"assistant"'].freeze

        # A file that is not read to its end yet.
        Reading = Struct.new(:path, :modified, :at, :said)

        # The bytes of the texts that are kept.
        # @dynamic bytes
        attr_reader :bytes

        def initialize(limit: LIMIT)
          @limit = limit
          @kept = {} #: Hash[String, [Time, String]]
          @bytes = 0
          @reading = nil #: Reading?
        end

        # The text of +path+, last changed at +modified+, or nil when +deadline+
        # came first: the next call goes on. Empty for a file that is gone.
        def read(path, modified, deadline:)
          kept = @kept[path]
          return kept.last if kept && kept.first == modified

          reading = @reading
          unless reading && reading.path == path && reading.modified == modified
            reading = @reading = Reading.new(path, modified, 0, [])
          end
          return unless finished?(reading, deadline)

          @reading = nil
          keep(path, modified, reading.said.join(BETWEEN))
        rescue SystemCallError
          # Deleted or replaced since it was listed: it has no words to find.
          @reading = nil
          ""
        end

        private

        def finished?(reading, deadline)
          File.open(reading.path, "rb") do |file|
            file.seek(reading.at)
            while (line = file.gets)
              words = spoken(line)
              reading.said << words if words
              break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            end
            reading.at = file.pos
            file.eof?
          end
        end

        def spoken(line)
          return unless SPEAKERS.any? { |speaker| line.include?(speaker) }

          record = Entry.parse(line.force_encoding(Encoding::UTF_8).scrub)
          message = record && record["type"] == "message" && record["message"]
          return unless message.is_a?(Hash)

          text = case message["role"]
                 when "user" then typed(joined(message["content"]))
                 when "assistant" then joined(message["content"])
                 end
          masked(text) if text && !text.empty?
        end

        def joined(content)
          return content.scrub if content.is_a?(String)
          return "" unless content.is_a?(Array)

          content.filter_map do |block|
            block["text"] if block.is_a?(Hash) && block["type"] == "text" && block["text"].is_a?(String)
          end.join("\n").scrub
        end

        # A called skill is what the user typed to call it.
        def typed(text) = SkillCall.read(text)&.line || text

        def masked(text)
          stream = KeyMask::SHARED.stream
          (stream.push(text.b) + stream.finish).force_encoding(Encoding::UTF_8).scrub
        end

        def keep(path, modified, text)
          old = @kept.delete(path)
          @bytes -= old.last.bytesize if old
          if @bytes + text.bytesize <= @limit
            @kept[path] = [modified, text]
            @bytes += text.bytesize
          end
          text
        end
      end

      # The search of one list, step by step: the Picker asks it which of its
      # items match what is typed, and #step reads the files that are still to be
      # read. A title matches at once.
      class Finder
        # +info+ tells the Session::List::Info of an item's value, +folder+ how
        # the screen writes a folder.
        def initialize(info, folder:, slice: SLICE)
          @info = info
          @folder = folder
          @slice = slice
          @texts = Texts.new
          @typed = ""
          @query = Query.new(@typed)
          @items = [] #: Array[TUI::Picker::Item]
          @excerpts = false
          @gave_up = nil #: String?
          reset
        end

        # Forgets what was found, not what was read: the list is another.
        def reset
          @results = {} #: Hash[String, Hit?]
          @heads = {} #: Hash[String, Hit?]
          @next = 0
        end

        # Why nothing matches whatever the sessions hold, or nil.
        def error = @query.error || @gave_up

        # Whether something is typed that can be searched for.
        def searching? = !@query.blank? && !error

        # Whether a file is still to be read.
        def busy? = !pending.nil?

        # Whether one of the matches shows where it matched.
        def excerpts? = @excerpts

        def excerpt(path) = @results[path]&.excerpt

        # How many of the sessions are judged, and how many there are.
        def progress = [@items.count { |item| @results.key?(item.value) }, @items.size]

        # The +items+ that match +typed+, the best first and in their own order
        # among equals.
        def filter(items, typed)
          unless typed == @typed
            # A copy: the caller goes on writing into its own.
            @typed = typed.dup
            @query = Query.new(typed)
            @gave_up = nil
            reset
          end
          @items = items
          @next = 0
          @excerpts = false
          searching? ? ranked : []
        rescue Regexp::TimeoutError
          give_up
        end

        # Reads and judges for about +slice+ seconds, and says whether a match
        # came or changed.
        def step
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @slice
          changed = false
          while (path = pending)
            info = @info.call(path)
            text = @texts.read(path, info.modified, deadline: deadline) or break
            hit, = @query.judge(head(info), text)
            changed = true if hit != @heads.delete(path)
            @results[path] = hit
            break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          end
          changed
        rescue Regexp::TimeoutError
          give_up
          true
        end

        private

        def pending
          return unless searching?

          @next += 1 while @next < @items.size && @results.key?(@items.fetch(@next).value)
          @items[@next]&.value
        end

        def ranked
          found = @items.each_with_index.filter_map do |item, place|
            hit = judged(item.value)
            [hit.score, place, item, hit] if hit
          end #: Array[[Float, Integer, TUI::Picker::Item, Hit]]
          found.sort_by! { |score, place| [score, place] }
          @excerpts = found.any? { |entry| entry.last.excerpt }
          found.map { |score, _, item| Fuzzy::Found.new(item, score, [], "") }
        end

        def judged(path)
          return @results[path] if @results.key?(path)
          return @heads[path] if @heads.key?(path)

          hit, settled = @query.judge(head(@info.call(path)), nil)
          (settled ? @results : @heads)[path] = hit
        end

        def head(info) = Head.of(info, @folder.call(info.cwd))

        # One match that takes too long would take as long for every session.
        def give_up
          @gave_up = "The pattern takes too long"
          reset
          []
        end
      end
    end
  end
end
