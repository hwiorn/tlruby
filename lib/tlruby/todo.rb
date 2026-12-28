# frozen_string_literal: true

require "time"
require_relative "note"
require_relative "session/entry"

module TLRuby
  # The to-do list the harness keeps for a conversation: no file in the
  # project, only records of the session.
  #
  # The model replaces the whole list with every write: one call completes an
  # item and starts the next, a repeated call changes nothing and the tool
  # needs one small schema. An item that keeps its id needs no text.
  #
  # What the user changes is remembered as news until the model has been told,
  # so that a write made without knowing of it cannot undo it.
  module Todo
    autoload :Graph, "#{__dir__}/todo/graph"
    KIND = "tlruby.todo"
    STATUSES = %w[pending in_progress completed cancelled].freeze
    MAX_ITEMS = 100
    MAX_TEXT = 200
    # How many items a message names before it only counts them.
    NAMED = 30
    # After this many user prompts with no update, an open list is treated as stale.
    STALE_AFTER_PROMPTS = 2
    # Minimum interval between repeated stale to-do reminders (15 minutes = 4/hour).
    STALE_REMIND_INTERVAL = 15 * 60
    ESCAPES = /\e(?:\[[0-?]*[ -\/]*[@-~]|\][^\a\e]*(?:\a|\e\\)?|.)/
    # Control characters and those that turn the direction of the text around.
    UNPRINTABLE = /[\p{Cc}\u2028\u2029\u202A-\u202E\u2066-\u2069]+/

    # +text+ as one line a terminal can show.
    def self.clean(text) = text.scrub("").gsub(ESCAPES, "").gsub(UNPRINTABLE, " ").strip

    # Whether the list of +branch+ was written after the last message of the
    # user's.
    def self.changed_since_prompt?(branch)
      branch.reverse_each do |entry|
        return true if entry["customType"] == KIND && entry["type"] == "custom"
        return false if entry["type"] == "message" && entry.dig("message", "role") == "user"
      end
      false
    end

    # Number of user prompts recorded in +branch+ since the last todo list
    # update, or nil when no todo entry exists.
    def self.prompts_since_update(branch)
      prompts = 0
      branch.reverse_each do |entry|
        return prompts if entry["customType"] == KIND && entry["type"] == "custom"
        next unless entry["type"] == "message" && entry.dig("message", "role") == "user"

        content = entry.dig("message", "content")
        next if content.is_a?(String) && (Note.note?(content) || Notice.notice?(content))

        prompts += 1
      end
      nil
    end

    # Time of the most recent todo list entry in +branch+, or nil if absent/unparseable.
    def self.last_update_time(branch)
      entry = branch.reverse_each.find { |one| one["customType"] == KIND && one["type"] == "custom" }
      raw = entry && entry["timestamp"]
      return nil unless raw.is_a?(String) && !raw.empty?

      Time.parse(raw)
    rescue ArgumentError
      nil
    end

    def self.lines(items, most: MAX_ITEMS)
      named = items.first(most).map { |item| "##{item.id} [#{item.status}] #{item.text}" }
      named << "and #{items.size - most} more" if items.size > most
      named
    end

    class Error < StandardError
    end

    # The "todo" settings: +tool+ offers it to the model, +panel+ shows the list
    # above the input box and +go_on+ keeps a run going while items are open.
    class Settings
      KEYS = %w[tool panel continue].freeze

      # Why the setting +found+ cannot be used, or nil.
      def self.problem(found)
        return if found.nil?
        return "todo must be an object" unless found.is_a?(Hash)

        key = KEYS.find { |name| ![nil, true, false].include?(found[name]) }
        "todo.#{key} must be true or false" if key
      end

      # What the settings say, a later one of +layers+ over an earlier one.
      def self.read(*layers)
        found = {} #: Hash[String, untyped] # untyped: parsed JSON
        layers.each { |layer| found.merge!(layer) if layer }
        new(tool: found["tool"] != false, panel: found["panel"] != false, go_on: found["continue"] != false)
      end

      # @dynamic tool, panel, go_on
      attr_reader :tool, :panel, :go_on

      def initialize(tool: true, panel: true, go_on: true)
        @tool = tool
        @panel = panel
        @go_on = go_on
      end
    end

    # One thing to do. +by+ says who changed it last, :model or :user.
    class Item
      # @dynamic id, text, status, by
      attr_reader :id, :text, :status, :by

      def initialize(id:, text:, status:, by:)
        @id = id
        @text = text
        @status = status
        @by = by
      end

      def with(text: @text, status: @status, by: @by) = Item.new(id: id, text: text, status: status, by: by)

      def open? = status == "pending" || status == "in_progress"

      def record = { "id" => id, "text" => text, "status" => status, "by" => by.to_s }
    end

    # A change of the user's. +text+ is what a rewritten or removed item said
    # before, by which a model that does not send ids still means it.
    class Change
      KINDS = %i[added removed text status moved].freeze

      # @dynamic kind, id, text
      attr_reader :kind, :id, :text

      def initialize(kind:, id:, text: "")
        @kind = kind
        @id = id
        @text = text
      end

      def record = { "kind" => kind.to_s, "id" => id, "text" => text }
    end

    # The list as a value: every operation answers a new one.
    class List
      # +paused+ is why the work on the list stands still, nil while it goes on.
      # @dynamic items, news, next_id, paused
      attr_reader :items, :news, :next_id, :paused

      # The list a session recorded. A record is read from a file, so whatever
      # in it is not an item or a change is left out.
      def self.from(data)
        return new unless data.is_a?(Hash)

        items = listed(data["items"]).filter_map { |one| item(one) }.uniq(&:id).first(MAX_ITEMS)
        changes = listed(data["news"]).filter_map { |one| change(one) }
        # An id is never given out again, whatever the record says is next.
        free = (items.map(&:id) + changes.map(&:id)).max.to_i + 1
        after = data["nextId"]
        new(items: items, news: changes, next_id: after.is_a?(Integer) && after > free ? after : free,
            paused: reason(data["paused"]))
      end

      # A reason to stand still as it is kept, nil for none.
      def self.reason(value)
        text = Todo.clean(value)[0, MAX_TEXT].to_s if value.is_a?(String)
        text unless text.nil? || text.empty?
      end

      def self.listed(value)
        return value if value.is_a?(Array)

        [] #: Array[LLM::json]
      end

      def self.item(data)
        return unless data.is_a?(Hash)

        id = data["id"]
        text = data["text"]
        status = data["status"]
        return unless id.is_a?(Integer) && text.is_a?(String) && status.is_a?(String) && STATUSES.include?(status)

        text = Todo.clean(text)[0, MAX_TEXT].to_s
        Item.new(id: id, text: text, status: status, by: data["by"] == "user" ? :user : :model) unless text.empty?
      end

      def self.change(data)
        return unless data.is_a?(Hash)

        kind = Change::KINDS.find { |one| one.to_s == data["kind"] }
        id = data["id"]
        text = data["text"]
        return unless kind && id.is_a?(Integer)

        Change.new(kind: kind, id: id, text: text.is_a?(String) ? Todo.clean(text)[0, MAX_TEXT].to_s : "")
      end

      private_class_method :listed

      def initialize(items: [], news: [], next_id: 1, paused: nil)
        @paused = paused
        @items = items.dup.freeze
        @news = news.dup.freeze
        @next_id = next_id
      end

      def find(id) = items.find { |item| item.id == id }

      def open = items.select(&:open?)

      # The item in progress, else the next one.
      def current = items.find { |item| item.status == "in_progress" } || open.first

      def finished? = !items.empty? && open.empty?

      def done = items.count { |item| item.status == "completed" }

      def total = items.count { |item| item.status != "cancelled" }

      def signature = items.map { |item| [item.id, item.text, item.status] }

      # The model's write of the whole list. Answers the list and what the
      # model has to be told about it. A write without +paused+ takes the work
      # up again.
      def write(entries, paused: nil)
        rows, after = written(entries)
        only_one_started(rows)
        rows = merged(rows)
        within_limit(rows.size)
        notes = [] #: Array[String]
        unless news.empty?
          notes << "The user changed the list while you worked, and their changes are kept:"
          notes.concat(news.map { |change| "- #{told_of(change, rows)}" })
        end
        dropped = open.reject { |item| removed?(item.id) || rows.any? { |row| row.id == item.id } }
        notes << "Removed while unfinished: #{Todo.lines(dropped, most: NAMED).join(', ')}" unless dropped.empty?
        still = List.reason(paused) if rows.any?(&:open?)
        [List.new(items: rows, news: [], next_id: after, paused: still), notes]
      end

      def add(text)
        text = valid(Todo.clean(text), "The item")
        raise Error, "The list is full (#{MAX_ITEMS} items)." if items.size >= MAX_ITEMS

        item = Item.new(id: next_id, text: text, status: "pending", by: :user)
        changed(items + [item], noted(news, :added, item.id), next_id: next_id + 1)
      end

      def edit(id, text)
        item = fetch(id)
        text = valid(Todo.clean(text), "The item")
        return self if text == item.text

        rows = items.map { |one| one.id == id ? one.with(text: text, by: :user) : one }
        changed(rows, noted(news, :text, id, item.text))
      end

      def remove(id)
        item = fetch(id)
        rest = items.reject { |one| one.id == id }
        others = news.reject { |change| change.id == id }
        # What the model never heard of, it does not have to hear is gone.
        return changed(rest, others) if change(:added, id)

        changed(rest, noted(others, :removed, id, change(:text, id)&.text || item.text))
      end

      # Sets the status. Only one item is in progress, so another one that was
      # goes back to pending.
      def mark(id, status)
        item = fetch(id)
        raise Error, "#{status} is no status; use #{STATUSES.join(', ')}." unless STATUSES.include?(status)
        return self if item.status == status

        noted_news = news
        rows = items.map do |one|
          next one unless one.id == id || (status == "in_progress" && one.status == "in_progress")

          noted_news = noted(noted_news, :status, one.id)
          one.with(status: one.id == id ? status : "pending", by: :user)
        end
        changed(rows, noted_news)
      end

      # Moves the item +offset+ places down, or up when it is negative.
      def move(id, offset)
        item = fetch(id)
        from = items.index(item).to_i
        to = (from + offset).clamp(0, items.size - 1)
        return self if to == from

        rows = items.reject { |one| one.id == id }
        rows.insert(to, item)
        changed(rows, noted(news, :moved, id))
      end

      # The list once the model has been told the news.
      def told = news.empty? ? self : changed(items, [])

      # What the user changed and how the list stands, for the model.
      def account
        moved = false
        said = news.filter_map do |change|
          next if change.kind == :moved && moved

          moved ||= change.kind == :moved
          "- #{told_of(change, items)}"
        end
        now = items.empty? ? ["The list is empty now."] : ["It is now:", *Todo.lines(items)]
        [*said, *now]
      end

      # The open items, for a summary of the conversation; "" when none is.
      def remaining
        return "" if open.empty?

        said = ["Open to-do items:", *Todo.lines(open).map { |line| "- #{line}" }]
        said << "The list is paused (#{paused}): do not go on with it until the user says so." if paused
        said.join("\n")
      end

      def record
        kept = { "items" => items.map(&:record), "news" => news.map(&:record), "nextId" => next_id }
        paused ? kept.merge("paused" => paused) : kept
      end

      private

      def fetch(id) = find(id) || raise(Error, "There is no item ##{id}.")

      def valid(text, of)
        raise Error, "#{of} has no text." if text.empty?
        return text if text.length <= MAX_TEXT

        raise Error, "#{of} is #{text.length} characters long; the limit is #{MAX_TEXT}."
      end

      # The items of a write as rows, and the number the next new one gets.
      def written(entries)
        within_limit(entries.size)
        taken = claimed(entries)
        after = next_id
        rows = entries.each_with_index.filter_map do |entry, index|
          found = match(entry, taken)
          next if found == :removed

          id = found ? found.id : after
          after += 1 unless found
          proposed(entry, found, index + 1, id)
        end
        [rows, after]
      end

      def within_limit(count)
        return if count <= MAX_ITEMS

        raise Error, "The list would have #{count} items; the limit is #{MAX_ITEMS}. Join small steps."
      end

      # The ids a write names, each of which may be named once.
      def claimed(entries)
        taken = {} #: Hash[Integer, bool]
        entries.each do |entry|
          id = entry["id"]
          next unless id.is_a?(Integer)
          raise Error, "Item ##{id} is listed twice." if taken.key?(id)

          taken[id] = true
        end
        taken
      end

      # The item an entry means: the one of its id, else one with its text,
      # :removed when the user took it away, nil for a new one. A model that
      # numbers its new items itself names none that is there.
      def match(entry, claimed)
        id = entry["id"]
        if id.is_a?(Integer)
          item = find(id)
          return item if item
          return :removed if removed?(id)
          unless entry["text"].is_a?(String)
            raise Error, "There is no item ##{id}. The list is:\n#{Todo.lines(items).join("\n")}"
          end
        end
        given = entry["text"]
        return unless given.is_a?(String)

        text = Todo.clean(given)
        free = items.reject { |item| claimed.key?(item.id) }
        item = free.find { |one| one.text == text } || free.find { |one| change(:text, one.id)&.text == text }
        return :removed if !item && news.any? { |change| change.kind == :removed && change.text == text }

        claimed[item.id] = true if item
        item
      end

      def proposed(entry, found, number, id)
        given = entry["text"]
        text = given.is_a?(String) ? Todo.clean(given) : found&.text.to_s
        status = entry["status"]
        status = found&.status || "pending" unless status.is_a?(String)
        raise Error, "#{status} is no status; use #{STATUSES.join(', ')}." unless STATUSES.include?(status)

        text = valid(text, "Item #{number}")
        by = found && found.text == text && found.status == status ? found.by : :model
        Item.new(id: id, text: text, status: status, by: by)
      end

      def only_one_started(rows)
        started = rows.select { |row| row.status == "in_progress" }
        return if started.size <= 1

        named = started.map { |row| "##{row.id}" }.join(" and ")
        raise Error, "Only one item can be in_progress, but #{named} are. Set all but one to pending."
      end

      # +rows+ with what the user changed and the model did not know of. An item
      # the user wrote, rewrote or restatused stays although the write lacks it.
      def merged(rows)
        rows = rows.map { |row| kept(row) }
        missing = items.select { |item| touched?(item.id) && rows.none? { |row| row.id == item.id } }
        one_started(ordered(rows + missing))
      end

      def touched?(id) = %i[added text status].any? { |kind| change(kind, id) }

      def kept(row)
        item = find(row.id)
        return row unless item

        row = row.with(text: item.text, by: :user) if change(:text, row.id)
        row = row.with(status: item.status, by: :user) if change(:status, row.id)
        row
      end

      # The user's order, when they changed it, with what is new behind its
      # predecessor.
      def ordered(rows)
        return rows unless news.any? { |change| change.kind == :moved }

        places = items.each_with_index.to_h { |item, index| [item.id, index] }
        anchor = -1
        keyed = rows.each_with_index.map do |row, index|
          anchor = places.fetch(row.id, anchor)
          [[anchor, index], row] #: [[Integer, Integer], Item]
        end
        keyed.sort_by { |key, _| key }.map { |_, row| row }
      end

      # The item the user started stays the one in progress.
      def one_started(rows)
        chosen = rows.find { |row| row.status == "in_progress" && change(:status, row.id) }
        return rows unless chosen

        rows.map { |row| row.id != chosen.id && row.status == "in_progress" ? row.with(status: "pending") : row }
      end

      def removed?(id) = !change(:removed, id).nil?

      def change(kind, id) = news.find { |one| one.kind == kind && one.id == id }

      # +news+ with one more change. The first text of an item is the one the
      # model knows, so a later rewrite does not replace it.
      def noted(news, kind, id, text = "")
        earlier = news.find { |change| change.kind == kind && change.id == id }
        return news if earlier

        news + [Change.new(kind: kind, id: id, text: text)]
      end

      def told_of(change, rows)
        item = rows.find { |row| row.id == change.id }
        return "removed ##{change.id}: #{change.text}" if change.kind == :removed
        return "reordered the list" if change.kind == :moved
        return "##{change.id} is gone" unless item

        case change.kind
        when :added then "added ##{item.id}: #{item.text}"
        when :text then "rewrote ##{item.id}: #{item.text}"
        else "set ##{item.id} to #{item.status}"
        end
      end

      def changed(items, news, next_id: @next_id)
        List.new(items: items, news: news, next_id: next_id, paused: paused)
      end
    end

    # The message that tells the model about the list: a user message to the
    # model, recorded as a custom message of the session.
    class Notice < Note
      KIND = Todo::KIND
      OPENING = "<todo-list>"

      def self.about(*lines) = new(content: wrap(*lines, tag: "todo-list"))

      # Whether +content+ of a recorded message is such a notice, which a
      # screen shows otherwise than what the user typed.
      def self.notice?(content) = content.is_a?(String) && content.start_with?("#{OPENING}\n")

      # The session entry that records it, one that Pi reads as well.
      def entry = { "type" => "custom_message", "customType" => KIND, "content" => content.to_s, "display" => true }
    end

    # The list in use. A change is recorded before it takes effect: one that
    # cannot be recorded raises and leaves the list as it was.
    class Board
      # @dynamic list, revision, stale_prompts
      attr_reader :list, :revision, :stale_prompts

      # Records nothing until it is attached to a session.
      def initialize
        @list = List.new
        @keep = nil #: (^(Hash[String, LLM::json]) -> void)?
        @revision = 0
        @stale_prompts = 0
        @watchers = [] #: Array[^(List) -> void]
        @lock = Thread::Mutex.new
      end

      def stale? = !@list.open.empty? && !@list.paused && @stale_prompts >= STALE_AFTER_PROMPTS

      # Takes up the list of +session+ and records every change there.
      def attach(session)
        restore(session.branch)
        # A change that cannot be saved is not made, so the session holds none.
        @keep = ->(data) { session.append(Session::Entry.custom(KIND, data), keep: false) }
      end

      # The list as it was at the end of +branch+.
      def restore(branch)
        entry = branch.reverse_each.find { |one| one["type"] == "custom" && one["customType"] == KIND }
        list = List.from(entry && entry["data"])
        age = Todo.prompts_since_update(branch).to_i
        @lock.synchronize do
          @stale_prompts = age
          show(list)
        end
        announce(list)
      end

      # Calls the block with the list after every change, until the returned
      # lambda is called.
      def watch(&block)
        @watchers << block
        -> { @watchers.delete(block) }
      end

      def write(entries, paused: nil)
        notes = [] #: Array[String]
        change do |list|
          after, notes = list.write(entries, paused: paused)
          after
        end
        notes
      end

      def add(text) = change { |list| list.add(text) }.items.fetch(-1)

      def edit(id, text)
        change { |list| list.edit(id, text) }
      end

      def remove(id)
        change { |list| list.remove(id) }
      end

      def mark(id, status)
        change { |list| list.mark(id, status) }
      end

      def move(id, offset)
        change { |list| list.move(id, offset) }
      end

      # The message that tells the model what the user changed, once; nil when
      # it knows.
      def news
        said = nil #: Array[String]?
        change do |list|
          said = list.account unless list.news.empty?
          list.told
        end
        Notice.about("The user changed the to-do list:", *said, "Keep these changes in your next todo call.") if said
      end

      private

      def change
        before = after = @list
        @lock.synchronize do
          before = @list
          after = yield(before)
          next if after.equal?(before)

          @keep&.call(after.record)
          @stale_prompts = 0
          show(after)
        end
        announce(after) unless after.equal?(before)
        after
      end

      def show(list)
        @revision += 1 unless list.signature == @list.signature && list.paused == @list.paused
        @list = list
      end

      # Outside the lock, so that a watcher may use the board.
      def announce(list)
        @watchers.dup.each { |watcher| watcher.call(list) }
      end
    end
  end
end
