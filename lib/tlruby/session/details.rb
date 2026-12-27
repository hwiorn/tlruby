# frozen_string_literal: true

require "time"
require_relative "../key_mask"
require_relative "../usage"
require_relative "entry"
require_relative "journal"

module TLRuby
  module Session
    # What one session file holds, for the list of sessions: read in pieces, so
    # that the screen is drawn between them, and kept only as what is said of it
    # and where each record stands in the file. The file is never written.
    class Details
      # Bytes read at one step.
      CHUNK = 128 * 1024
      # A longer line is left out rather than held in memory.
      LINE_LIMIT = 32 * 1024 * 1024
      # The messages of the talk that are shown, and the characters of each.
      LAST = 4
      SNIPPET = 200
      # Times a file that is replaced while it is read is started over.
      RESTARTS = 3
      GONE = "This session file no longer exists"

      # One record: the one before it, where its line stands and, of a message of
      # the talk, who said it and how it starts.
      Node = Data.define(:parent, :offset, :length, :role, :said)

      # What there is to say of a session once its file is read. +gone+ says that
      # its folder is not there any more, +branch+ is the git branch and +others+
      # the names of the branches of the talk besides the one last used.
      Report = Data.define(:id, :cwd, :gone, :branch, :created, :used, :name, :models, :messages, :cost, :last,
                           :others, :summaries, :damaged)

      # @dynamic error, report
      # Why the file could not be read, or nil.
      attr_reader :error
      # What was read, or nil until all of it is.
      attr_reader :report

      # +free+ says whether a reply that records no cost truly cost nothing.
      def initialize(path, &free)
        @path = path
        @free = free || ->(_provider, _model, _usage) { false }
        @error = nil #: String?
        @report = nil #: Report?
        @restarts = 0
        @stat = nil #: File::Stat?
        start
      end

      def done? = !(@report.nil? && @error.nil?)

      # How much of the file is read, from 0 to 100.
      def percent
        size = @stat&.size.to_i
        return 100 if done?

        size.zero? ? 0 : @offset * 100 / size
      end

      # Takes one step more: a piece of the file is read, the talk is followed
      # back, the other ends of it are named, or the report is made. Each is a
      # step of its own, so that none holds up the screen for long.
      def step
        return if done?
        return @report = summary if @others
        return @others = others if @linked
        return link if @read

        stat = File.stat(@path)
        return fail_with("This file is not a session") unless stat.file?

        read(follow(stat)) unless done?
      rescue Errno::ENOENT
        fail_with(GONE)
      rescue SystemCallError => error
        fail_with("Cannot read this session: #{error.message}")
      end

      # Whether the file is another than what was read, or gone.
      def changed?
        seen = @stat or return false
        now = File.stat(@path)
        now.ino != seen.ino || now.size != seen.size
      rescue SystemCallError
        true
      end

      # Whether the file is not there any more.
      def gone? = !File.file?(@path)

      # The ids of the records of the talk last used, the oldest first.
      def chain = @chain

      # The records of the talk from place +from+ of the chain on, as they stood
      # when they were read, until +bytes+ of them are taken, and the place after
      # the last. Nil when the file does not hold them there any more.
      def records(from, bytes)
        seen = @stat or return
        File.open(@path, "rb") do |file|
          now = file.stat
          return unless now.ino == seen.ino && now.size >= seen.size

          results = journal(file)
          found = [] #: Array[record]
          taken = 0
          while taken < bytes && (id = @chain[from])
            node = @nodes.fetch(id)
            file.seek(node.offset)
            record = parse(file.read(node.length).to_s)
            return unless record

            found << results.expand(record, node.offset, images: false)
            taken += node.length
            from += 1
          end
          [found, from]
        end
      rescue SystemCallError
        nil
      end

      private

      # Pictures need only their placeholder. Linked text is read on demand
      # from this same file, without retaining the body of the session.
      def journal(file)
        Journal.new do |id|
          node = @nodes[id]
          next if !node || @duplicates[id]

          file.seek(node.offset)
          record = parse(file.read(node.length).to_s)
          [node.offset, record] if record
        end
      end

      def start
        @offset = 0
        @carry = "".b
        @base = 0
        @skipping = false
        @header = nil #: record?
        @nodes = {} #: Hash[String, Node]
        @duplicates = {} #: Hash[String, bool]
        @leaf = nil #: String?
        @chain = [] #: Array[String]
        @name = nil #: String?
        @changed_models = [] #: Array[String]
        @answered = [] #: Array[record]
        @labels = {} #: Hash[String, String]
        @messages = @summaries = @damaged = 0
        @read = @linked = false
        @others = nil #: Array[String]?
      end

      # The size to read up to: that of the file when it was first looked at, so
      # that one that is written to does not keep the reading going. A file that
      # took the place of the one being read is read from its start.
      def follow(stat)
        seen = @stat
        return (@stat = stat).size unless seen
        return seen.size if stat.ino == seen.ino && stat.size >= @offset

        @restarts += 1
        fail_with("This session file keeps changing") if @restarts > RESTARTS
        start
        (@stat = stat).size
      end

      def read(size)
        return if done?

        data = File.open(@path, "rb") do |file|
          file.seek(@offset)
          file.read([CHUNK, size - @offset].min)
        end.to_s
        consume(data)
        # A file cut shorter since it was looked at ends where it ends.
        @read = true if data.empty? || @offset >= size
      end

      def consume(data)
        seen = @carry.bytesize
        @offset += data.bytesize
        @carry << data
        from = 0
        while (newline = @carry.index("\n", from > seen ? from : seen))
          @skipping ? @skipping = false : take(@carry.byteslice(from, newline - from).to_s, @base + from)
          from = newline + 1
        end
        @base += from
        @carry = @carry.byteslice(from, @carry.bytesize - from).to_s
        drop_long
      end

      def drop_long
        return unless @skipping || @carry.bytesize > LINE_LIMIT

        @damaged += 1 unless @skipping
        @skipping = true
        @base += @carry.bytesize
        @carry = "".b
      end

      def parse(line) = Entry.parse(line.force_encoding(Encoding::UTF_8).scrub)

      # +last+ marks a line with no end, which may still be being written: it is
      # no damage when it cannot be read.
      def take(line, offset, last: false)
        return if done?

        length = line.bytesize
        return if line.match?(/\A\s*\z/n)

        record = parse(line)
        if !record then @damaged += 1 unless last
        elsif !@header then head(record)
        elsif record["type"] != "session" then keep(record, offset, length)
        end
      end

      def head(record)
        return fail_with("This file is not a session") unless record["type"] == "session" && record["id"].is_a?(String)

        @header = record
      end

      def keep(record, offset, length)
        id = record["id"]
        parent = record["parentId"]
        unless id.is_a?(String)
          # The first version of Pi's files had no ids: each record follows the
          # one before.
          return @damaged += 1 unless @header&.fetch("version", 1).to_i < 2

          id = "at #{offset}"
          parent = @leaf
        end
        role, said = note(record)
        @duplicates[id] = true if @nodes.key?(id)
        @nodes[id] = Node.new(parent: (parent if parent.is_a?(String)), offset: offset, length: length,
                              role: role, said: said)
        @leaf = id
      end

      # Counts what +record+ says of the whole session, and returns who said it
      # and how it starts when it is a line of the talk.
      def note(record)
        case record["type"]
        when "message" then message(record["message"])
        when "compaction" then summarized(record)
        when "custom" then summarized(record) if record["customType"] == Usage::SUMMARY_KIND
        when "session_info" then @name = one_line(record["name"])
        when "model_change" then used(record["provider"], record["modelId"], @changed_models)
        when "label" then label(record["targetId"], record["label"])
        end
        said = record["message"]
        record["type"] == "message" && said.is_a?(Hash) ? spoken(said) : [nil, nil]
      end

      def message(said)
        # A shell line is no message of the talk.
        @messages += 1 unless said.is_a?(Hash) && said["role"] == "bashExecution"
        return unless said.is_a?(Hash) && said["role"] == "assistant"

        @answered << { "type" => "message",
                       "message" => said.slice("role", "provider", "model").merge("usage" => counts(said["usage"])) }
      end

      # A summary, made or not, was paid for as a reply is.
      def summarized(record)
        @summaries += 1 if record["type"] == "compaction"
        paid = Usage.paid(record) or return
        said = paid.slice("provider", "model").merge("usage" => counts(paid["usage"]))
        @answered << { "type" => "custom", "customType" => Usage::SUMMARY_KIND, "data" => said }
      end

      # The counts of a reply, without what is no number.
      def counts(usage)
        return unless usage.is_a?(Hash)

        kept = usage.slice("input", "output", "cacheRead", "cacheWrite", "estimated", "cost")
        kept.reject { |key, value| !%w[estimated cost].include?(key) && !number?(value) }
      end

      def number?(value) = value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)

      def used(provider, model, models)
        models << "#{provider}/#{model}" if provider.is_a?(String) && model.is_a?(String)
      end

      def label(target, text)
        return unless target.is_a?(String)

        name = one_line(text)
        name ? @labels[target] = name : @labels.delete(target)
      end

      def spoken(said)
        role = said["role"]
        return [role, one_line("! #{said["command"]}")] if role == "bashExecution"
        return [nil, nil] unless %w[user assistant].include?(role)

        content = said["content"]
        if content.is_a?(Array)
          content = content.filter_map { |block| block["text"] if block.is_a?(Hash) && block["type"] == "text" }
                           .join(" ")
        end
        [role, one_line(content)]
      end

      # The start of +text+ on one line, or nil when there is nothing in it.
      def one_line(text)
        return unless text.is_a?(String)

        line = KeyMask::SHARED.excerpt(text.scrub, SNIPPET * 4).split.join(" ")[0, SNIPPET].to_s
        line unless line.empty?
      end

      # Takes what is left and follows the talk back from its last record.
      def link
        take(@carry, @base, last: true) unless @carry.empty? || @skipping
        return fail_with("This file is not a session") unless @header
        return if done?

        @chain = path_to(@leaf, {})
        @linked = true
      end

      def summary
        header = @header #: record
        replies = @answered.filter_map do |record|
          said = Usage.paid(record) or next
          "#{said["provider"]}/#{said["model"]}" if said["provider"].is_a?(String) && said["model"].is_a?(String)
        end
        models = (replies.empty? ? @changed_models : replies).uniq
        cost = Usage.by_model(@answered) { |provider, model, usage| @free.call(provider, model, usage) }.fetch(nil)
        cwd = header["cwd"].to_s
        Report.new(id: header["id"].to_s, cwd: cwd, gone: gone_folder?(cwd),
                   branch: one_line(header["gitBranch"]), created: time(header["timestamp"]),
                   used: @stat&.mtime || Time.at(0), name: @name, models: models, messages: @messages, cost: cost,
                   last: last_said, others: @others.to_a, summaries: @summaries, damaged: @damaged)
      end

      # No folder has a name with a zero byte, and Ruby refuses to be asked.
      def gone_folder?(cwd) = !cwd.empty? && (cwd.include?("\0") || !File.directory?(cwd))

      def time(stamp)
        Time.iso8601(stamp.to_s)
      rescue ArgumentError
        nil
      end

      # The ids from the start of the talk down to +id+, stopping at one that is
      # in +known+.
      def path_to(id, known)
        path = [] #: Array[String]
        seen = {} #: Hash[String, bool]
        climb(id) do |here|
          node = @nodes[here]
          break unless node && !seen[here] && !known[here]

          seen[here] = true
          path << here
          node.parent
        end
        path.reverse!
      end

      # Gives the block +id+, then what it returns for that, until it is nil.
      def climb(id)
        loop do
          here = id or break
          id = yield(here)
        end
      end

      def last_said
        said = [] #: Array[[String, String]]
        @chain.reverse_each do |id|
          node = @nodes.fetch(id)
          role = node.role
          text = node.said
          said.unshift([role, text]) if role && text
          break if said.size == LAST
        end
        said
      end

      # The names of the branches that end somewhere else than the talk last
      # used: the label on it, or what was first said there.
      def others
        shown = @chain.to_h { |id| [id, true] }
        below = {} #: Hash[String, bool]
        talk = @nodes.select { |_, node| node.role }
        talk.each_value do |node|
          climb(node.parent) do |here|
            break if below[here]

            below[here] = true
            @nodes[here]&.parent
          end
        end
        ends = talk.keys.reject { |id| below[id] || shown[id] }
        ends.map { |id| branch_name(path_to(id, shown)) }
      end

      def branch_name(ids)
        label = ids.reverse.filter_map { |id| @labels[id] }.first
        return label if label

        nodes = ids.map { |id| @nodes.fetch(id) }
        first = nodes.find { |node| node.role == "user" && node.said } || nodes.find(&:said)
        first&.said || "unnamed"
      end

      def fail_with(message)
        @error = message
        nil
      end
    end
  end
end
