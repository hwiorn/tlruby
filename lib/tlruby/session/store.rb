# frozen_string_literal: true

# Adapted from Pi's session manager
# (packages/coding-agent/src/core/session-manager.ts and main.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require "securerandom"
require_relative "../output_files"
require_relative "../todo"
require_relative "../usage"
require_relative "../profile"
require_relative "../skill_call"
require_relative "entry"
require_relative "git_branch"
require_relative "journal"
require_relative "lock"
require_relative "../on_demand"

module TLRuby
  module Session
    # One conversation, kept in a Pi version 3 session file or, without a path,
    # in memory only. A record that has been appended is on disk: each one is
    # followed by fdatasync, and a new file or folder by fsync of its folder.
    # The file is only added to; an older version is rewritten once, into a new
    # file that takes its place.
    class Store
      # How far into a file its header is looked for when only that is wanted.
      HEADER_LIMIT = 1 << 20
      # What --session and --resume take for a file path rather than an id.
      PATH = %r{[/\\]|\.jsonl\z}
      # The session entry a turn's verdict is kept in.
      VERDICT = "tlruby.verdict"
      # The custom entry that keeps the level the user asked for by name.
      ASKED_THINKING = "tlruby.thinking"
      # Custom entries that preserve subagent activity/steering and interrupts.
      SUBAGENT_EVENT = "tlruby.subagent"
      INTERRUPTED_EVENT = "tlruby.interrupted"

      # @dynamic path, header, entries
      attr_reader :path, :header, :entries

      # Where the sessions of +cwd+ are kept in the profile folder +agent+, the
      # default profile's when nil.
      def self.folder(home, cwd, agent: nil)
        File.join(agent || File.join(home, ".tlruby", "agent"), "sessions", Profile.session_folder_name(cwd))
      end

      # A new session in a file of its own in +folder+.
      def self.create(folder, cwd:, warnings:, id: nil) = new(cwd: cwd, warnings: warnings, folder: folder, id: id)

      # The session at +path+, which may not exist yet.
      def self.open(path, cwd:, warnings:) = new(cwd: cwd, warnings: warnings, path: File.expand_path(path))

      def self.memory(cwd:, id: nil) = new(cwd: cwd, id: id)

      # A new session that starts with the records of the one in +source+, which
      # stays as it is. Without +folder+ it is kept in memory only.
      def self.fork(source, cwd:, warnings:, folder: nil, id: nil)
        records = read_records(source)
        unless records.first&.fetch("type", nil) == "session"
          raise Error, "Cannot fork: source session file is empty or invalid: #{source}"
        end

        Migrate.call(records)
        entries = records.drop(1).select { |record| record["type"] != "session" && record["id"].is_a?(String) }
        new(cwd: cwd, warnings: warnings, folder: folder, id: id, parent: source, entries: entries)
      end

      # The file of the newest session in +folder+ that belongs to +cwd+.
      def self.recent(folder, cwd:)
        each_header(folder) { |path, header| return path if header["cwd"] == cwd }
        nil
      end

      # The file of the session of +cwd+ in +folder+ whose id is +id+.
      def self.local(folder, id, cwd:)
        each_header(folder) { |path, header| return path if header["id"] == id && header["cwd"] == cwd }
        nil
      end

      # The file `--session` names, as Pi reads it: a path, or a session's id or
      # the start of one. A +folder+ the user chose holds the sessions of every
      # directory.
      def self.find(argument, home:, cwd:, folder: nil, agent: nil)
        return File.expand_path(argument, cwd) if argument.b.match?(PATH)

        local = folder || self.folder(home, cwd, agent: agent)
        found = match(local, argument)
        return found.first if found && (!folder || found.last["cwd"] == cwd)

        path, header = found || elsewhere(agent || File.join(home, ".tlruby", "agent"), argument)
        raise Error, "No session found matching '#{argument}'" unless path && header

        raise Error, "Session found in different project: #{header["cwd"]}\nOpen it with --session #{path}"
      end

      # The session of another directory that +argument+ names, and its header.
      # A folder of another directory that cannot be read is passed over.
      def self.elsewhere(agent, argument)
        root = File.join(agent, "sessions")
        names = Dir.exist?(root) ? Dir.children(root) : [] #: Array[String]
        found = names.filter_map do |name|
          match(File.join(root, name), argument)
        rescue SystemCallError
          nil
        end
        found.find { |_, header| header["id"] == argument } || found.first
      end

      # The newest session in one folder whose id is +argument+, or else starts
      # with it, and its header.
      def self.match(folder, argument)
        found = headers(folder)
        found.find { |_, header| header["id"] == argument } ||
          found.find { |_, header| header["id"].start_with?(argument) }
      end

      def self.headers(folder)
        found = [] #: Array[[String, record]]
        each_header(folder) { |path, header| found << [path, header] }
        found
      end

      def self.each_header(folder)
        return unless Dir.exist?(folder)

        files = Dir.children(folder).filter_map do |name|
          changed(File.join(folder, name)) if name.end_with?(".jsonl")
        end
        files.sort_by { |_, at| at }.reverse_each do |path, _|
          header = read_header(path)
          yield path, header if header
        end
      end

      # [path, time of the last change] of a file that can be read. A link to
      # nothing, a file that is gone by now and a pipe are passed over.
      def self.changed(path)
        stat = File.stat(path)
        [path, stat.mtime] if stat.file?
      rescue SystemCallError
        nil
      end

      def self.read_records(path)
        File.binread(path).each_line.filter_map { |line| Entry.parse(line.force_encoding(Encoding::UTF_8).scrub) }
      rescue SystemCallError
        []
      end

      # As in Pi, a file that cannot be read is not a session here: one broken
      # file must not hide the others.
      def self.read_header(path)
        File.open(path, "rb") do |file|
          bytes = 0
          while bytes < HEADER_LIMIT && (line = file.gets(HEADER_LIMIT - bytes))
            bytes += line.bytesize
            record = Entry.parse(line.force_encoding(Encoding::UTF_8).scrub)
            next unless record

            return record["type"] == "session" && record["id"].is_a?(String) ? record : nil
          end
        end
        nil
      rescue SystemCallError
        nil
      end

      private_class_method :elsewhere, :match, :headers, :each_header, :changed, :read_records, :read_header

      def initialize(cwd:, warnings: $stderr, path: nil, folder: nil, id: nil, parent: nil, entries: [])
        @warnings = warnings
        @header = { "type" => "session", "version" => Entry::VERSION, "id" => id || SecureRandom.uuid_v7,
                    "timestamp" => Entry.timestamp, "cwd" => cwd }
        @header["parentSession"] = parent if parent
        @entries = [] #: Array[record]
        @written = false
        # The bytes a write has still to append.
        @owed = "".b
        @named = nil #: [Integer, String?]?
        @branch = nil #: [[Integer, String?], Array[record]]?
        @mutex = Thread::Mutex.new
        @sync_mutex = Thread::Mutex.new
        @sync_cv = Thread::ConditionVariable.new
        @sync_files = {} #: Hash[String, bool]
        @sync_errors = {} #: Hash[String, SystemCallError]
        @sync_busy = false
        @sync_closing = false
        @sync_thread = nil #: Thread?
        path ||= folder && File.join(folder, "#{@header["timestamp"].tr(":.", "-")}_#{self.id}.jsonl")
        # Pi records no branch, and keeps a member of the header it does not know.
        branch = path && GitBranch.of(cwd)
        @header["gitBranch"] = branch if branch
        take(path) if path
        @entries.concat(entries)
        @ids = Journal.index(@entries)
        @journal = Journal.memory(@entries, @ids)
        @journal.restore(@entries, @warnings)
        @branch = nil
        @leaf_id = @entries.last&.fetch("id") #: String?
      end

      def id = @header["id"]

      # The directory the conversation belongs to.
      def cwd
        found = @header["cwd"]
        found if found.is_a?(String)
      end

      # The entry the conversation is at: the last one written, unless it went
      # back to an earlier one.
      # @dynamic leaf_id
      attr_reader :leaf_id

      # The entries from the first to the one the conversation is at. A turn asks
      # several times, so they are followed once until an entry is added or
      # forgotten, or the conversation goes elsewhere. The list is the caller's.
      def branch
        at = [@entries.size, leaf_id] #: [Integer, String?]
        kept = @branch
        kept = @branch = [at, Entry.branch(@entries, leaf_id)] unless kept && kept.first == at
        kept.last.dup
      end

      # Goes on from the entry +id+, or from before the first one for nil. What
      # is added next starts another branch.
      def move_to(id)
        @leaf_id = id
      end

      # What the model is told so far.
      def messages
        path = branch
        Entry.answered(Entry.context(path).first, path)
      end

      # The provider and model last used on this branch.
      def model
        branch.reverse_each do |entry|
          said = entry["message"]
          pair = if entry["type"] == "model_change" then entry.values_at("provider", "modelId")
                 elsif said.is_a?(Hash) && said["role"] == "assistant" then said.values_at("provider", "model")
                 end
          provider, model = pair
          return [provider, model] if provider.is_a?(String) && model.is_a?(String)
        end
        nil
      end

      # The thinking level last used on this branch, as Pi records it.
      def thinking
        level = branch.reverse_each.find { |entry| entry["type"] == "thinking_level_change" }&.fetch("thinkingLevel", nil)
        level if level.is_a?(String)
      end

      # The level the user last asked for by name. It is kept apart from the
      # level used, which may be a default that holds for one server only.
      def asked_thinking
        entry = branch.reverse_each.find { |one| one["type"] == "custom" && one["customType"] == ASKED_THINKING }
        data = entry && entry["data"]
        level = data["level"] if data.is_a?(Hash)
        level if level.is_a?(String)
      end

      # The records a new session starts with, as Pi's does, and on a resumed
      # one the change of level. +thinking+ is nil when nothing is asked of the
      # model.
      def start(provider:, model:, thinking: nil, asked: nil)
        fields = [] #: Array[record]
        if @entries.all? { |entry| entry["type"] == "session_info" }
          fields.push(Entry.model_change(provider, model), Entry.thinking_level(thinking || "off"))
        elsif thinking && thinking != self.thinking
          fields << Entry.thinking_level(thinking)
        end
        fields << Entry.custom(ASKED_THINKING, { "level" => asked }) if asked && asked != asked_thinking
        append(*fields) unless fields.empty?
      end

      # A change of model, as Pi records it: the model, and the level when it
      # changes.
      def change_model(provider:, model:, thinking:)
        fields = [Entry.model_change(provider, model)]
        level = thinking || "off"
        fields << Entry.thinking_level(level) unless level == (self.thinking || "off")
        append(*fields)
        nil
      end

      AUTO_TITLE_THRESHOLDS = [1, 2, 4, 8, 12, 20].freeze
      AUTO_TITLE_FILLER = /\A(?:continue|ok|okay|yes|no|y|n|go|proceed|계속|응|네|좋아|확인|진행|진행해|진행해줘|고마워)\z/i

      # Gives the session the name it is listed by.
      def rename(name)
        append({ "type" => "session_info", "name" => name })
        nil
      end

      # Whether the current session_info record was generated automatically.
      def auto_named?
        latest = @entries.reverse_each.find { |one| one["type"] == "session_info" }
        !latest.nil? && latest["auto"] == true
      end

      # Automatically generates and periodically updates a persisted
      # session_info record as messages accumulate, without ever overwriting a
      # name set explicitly via --name, /name, or the session menu.
      def auto_name!
        latest_info = @entries.reverse_each.find { |one| one["type"] == "session_info" }
        return nil if latest_info && latest_info["auto"] != true

        all_prompts, substantive = extract_title_prompts
        prompts = substantive.empty? ? all_prompts : substantive
        return nil if prompts.empty?

        current = name
        return nil if current && !AUTO_TITLE_THRESHOLDS.include?(prompts.size)

        candidate = derive_auto_title(prompts)
        return nil if candidate.empty? || candidate == current

        append({ "type" => "session_info", "name" => candidate, "auto" => true })
        candidate
      rescue Error
        nil
      end

      # The name given to the session last, or nil: also when that one was taken
      # away. Looked for once for what the session holds, as the screen asks at
      # every frame.
      def name
        size, name = @named
        return name if size == @entries.size

        entry = @entries.reverse_each.find { |one| one["type"] == "session_info" }
        name = entry && entry["name"].to_s.strip
        name = nil if name.to_s.empty?
        @named = [@entries.size, name]
        name
      end

      # The conversation to go on with. A call the last run was cut off in is
      # answered in the file first, and is not run again: with the result saved
      # when it ended, or as interrupted.
      def resume
        found, skipped = Entry.context(branch)
        if skipped.positive?
          notify "warning: left #{skipped} unreadable entr#{skipped == 1 ? "y" : "ies"} out of the conversation"
        end
        calls = Entry.unfinished(found)
        answer_unfinished(calls) unless calls.empty?
        messages
      end

      # Saves a result as its call ends, so that a kill while others run does not
      # lose it. Its message is recorded later, in the order of the calls.
      def keep_result(message)
        append(Entry.custom(Entry::TOOL_RESULT, { "message" => message.to_h }), keep: false)
        nil
      rescue Error => error
        notify "warning: a tool result was not saved early: #{error.message}"
      end

      def record(said)
        # What the program itself told the model is kept as Pi keeps such a message.
        return append(said.entry).first if said.is_a?(Note)

        fields = [Entry.message(said)]
        if said.is_a?(LLM::AssistantMessage)
          ids = said.content.filter_map { |block| block.id if block.is_a?(LLM::ToolCall) }
          fields << Entry.custom(Entry::TOOL_CALLS, { "toolCallIds" => ids }) unless ids.empty?
        end
        # A message of the user's that cannot be written was not sent: whoever
        # sent it has it still. A hook's own message is no one's to send again.
        append(*fields, keep: !said.instance_of?(LLM::UserMessage))
        nil
      end

      # As in Pi, a reply that is asked for again leaves what the model sees; the
      # file keeps it, with the edit that says so.
      def omit_failed_reply
        failed = branch.reverse_each.find { |entry| entry["type"] == "message" && entry["message"]["role"] == "assistant" }
        append({ "type" => "context_edit", "targetId" => failed["id"], "replacement" => nil }) if failed
      end

      # Records the verdict on a turn, with what the session has used so far.
      def keep_verdict(verdict)
        append(Entry.custom(VERDICT, verdict.merge("sessionUsage" => Usage.of_entries(entries).to_h)))
      end

      # What the latest verdict kept of the start of its requests, if any. After
      # a summary that start is gone, so there is nothing to compare with.
      def last_prefix
        entry = branch.reverse_each.find do |one|
          one["type"] == "compaction" || (one["customType"] == VERDICT && one.dig("data", "prefix"))
        end
        prefix = entry&.dig("data", "prefix")
        prefix if prefix.is_a?(Hash)
      end

      def tool_started(call)
        append(Entry.custom(Entry::TOOL_START, { "toolCallId" => call.id, "toolName" => call.name }), keep: false)
        nil
      end

      def record_subagent(action:, id:, assignment: nil, state: nil, model: nil, thinking: nil, text: nil, tokens: nil)
        data = {
          "action" => action.to_s, "id" => id.to_s, "assignment" => assignment,
          "state" => state&.to_s, "model" => model, "thinking" => thinking,
          "text" => text, "tokens" => tokens
        }.compact
        append(Entry.custom(SUBAGENT_EVENT, data), keep: false)
        nil
      end

      def record_interrupted(reason: "Operation aborted")
        append(Entry.custom(INTERRUPTED_EVENT, { "reason" => reason.to_s }), keep: false)
        nil
      end

      # Adds +fields+ under the last entry, each under the one before it, and
      # returns them as written. When they cannot be written, raises and holds
      # them: they are part of the conversation and are written before anything
      # else, so that no record is lost or written twice. With +keep+ false
      # they are forgotten, as records of what then does not happen.
      def append(*fields, keep: true, sync: false)
        before = 0
        leaf = nil #: String?
        byte_count = 0
        target_path = @path
        result = @mutex.synchronize do
          parent = leaf_id
          leaf = @leaf_id
          before = @entries.size
          lines = fields.map do |entry|
            made = stamp(entry, parent)
            parent = made["id"]
            Entry.line(made)
          end
          # Keep the in-memory records whole even for consumers of one entry.
          # Only previously recorded ancestors can back these new lines.
          added = lines.map.with_index do |line, i|
            raw = JSON.parse(line, max_nesting: false)
            entry = @journal.expand(raw, before + i, warnings: @warnings)
            packed = @written ? @journal.pack(entry, before + i) : entry
            lines[i] = Entry.line(packed) unless packed.equal?(raw)
            entry
          end
          byte_count = lines.sum(&:bytesize)
          @entries.concat(added)
          added.each_with_index { |entry, i| @ids[entry["id"]] = before + i }
          added_count = added.size
          added_leaf_id = added.last&.fetch("id")
          @leaf_id = added_leaf_id
          follow(before, leaf, added)
          begin
            persist(lines.join, force: sync)
          rescue Error
            forget(before, leaf, byte_count) unless keep
            raise
          end
          [added, added_count, added_leaf_id]
        end
        added, added_count, added_leaf_id = result
        if sync
          begin
            wait_for_sync(path: target_path, raise_on_error: true)
          rescue Error
            @mutex.synchronize do
              if !keep && @entries.size == before + added_count && @leaf_id == added_leaf_id
                forget(before, leaf, byte_count)
              end
            end
            raise
          end
        end
        added
      end

      # Writes what could not be written before, or raises.
      def flush
        target_path = @mutex.synchronize do
          check_writable unless @owed.empty?
          @path
        end
        wait_for_sync(path: target_path, raise_on_error: true)
      end

      # Raises unless what comes next can be written; what is owed is, now.
      def check_writable
        @mutex.synchronize { persist("") }
      end

      def close
        last_try
        stop_sync
        @lock&.release
        @lock = nil
      end

      private

      # Records an answer for each of +calls+, in their order.
      def answer_unfinished(calls)
        path = branch
        lost = calls.count do |call|
          kept = @journal.recovered(leaf_id, @entries.size, call)
          kept ? append(kept) : record(Entry.interrupted(call, path))
          !kept
        end
        return if lost.zero?

        noun, verb = lost == 1 ? ["tool call", "was"] : ["tool calls", "were"]
        notify "warning: #{lost} #{noun} #{verb} interrupted and #{verb} not run again"
      end

      # +added+ hang one under the other below +leaf+: a branch kept for that
      # leaf, when there were +size+ entries, only grows by them.
      def follow(size, leaf, added)
        at, path = @branch
        @branch = [[@entries.size, @leaf_id], path.to_a + added] if at == [size, leaf]
      end

      # What is still owed is tried once more. Each of those records raised when
      # it was added, to whoever told the user of it, so a second failure has
      # nothing new to say.
      def last_try
        flush
      rescue Error
        nil
      end

      def extract_title_prompts
        all = [] #: Array[String]
        substantive = [] #: Array[String]
        branch.each do |entry|
          next unless entry["type"] == "message" && entry.dig("message", "role") == "user"

          raw = title_entry_text(entry.dig("message", "content"))
          cleaned = clean_title_prompt(raw)
          next if cleaned.empty?

          all << cleaned
          substantive << cleaned if cleaned.length >= 3 && !cleaned.match?(AUTO_TITLE_FILLER)
        end
        [all, substantive]
      end

      # Of a called skill only what the user wrote after its name counts, or the
      # name where that was all.
      def title_entry_text(content)
        text = case content
               when String then content
               when Array
                 content.filter_map { |block| block["text"] if block.is_a?(Hash) && block["type"] == "text" }.join("\n")
               else
                 ""
               end
        called = SkillCall.read(text) or return text
        called.rest || called.name
      end

      def clean_title_prompt(text)
        stripped = text.to_s
                       .gsub(/```[\s\S]*?```/, " ")
                       .gsub(/<[^>]+>/, " ")
                       .gsub(%r{https?://\S+}, " ")
        lines = stripped.each_line.map(&:strip).reject do |line|
          line.empty? || line.start_with?("/", "!")
        end
        lines.first.to_s.sub(/\A[#>*\-+\d.)\s]+/, "").gsub(/\s+/, " ").strip
      end

      def derive_auto_title(prompts)
        first = prompts.first.to_s
        latest = prompts.last.to_s
        if prompts.size == 1 || latest == first
          fit_auto_title(first, 36)
        elsif prompts.size < 4
          "#{fit_auto_title(first, 16)} · #{fit_auto_title(latest, 17)}"
        else
          "#{fit_auto_title(first, 14)} → #{fit_auto_title(latest, 19)}"
        end
      end

      def fit_auto_title(text, max_cells)
        return text if auto_title_width(text) <= max_cells

        out = +""
        used = 0
        text.each_grapheme_cluster do |cluster|
          w = auto_cluster_width(cluster)
          break if used + w > max_cells - 1

          out << cluster
          used += w
        end
        "#{out.rstrip}…"
      end

      def auto_title_width(text)
        return text.length if text.ascii_only?

        text.each_grapheme_cluster.sum { |cluster| auto_cluster_width(cluster) }
      end

      def auto_cluster_width(cluster)
        return 1 if cluster.bytesize == 1

        ord = cluster.ord
        return 0 if cluster.match?(/\A\p{Mn}\z/)
        return 2 if ord >= 0x1F000 ||
                    (ord >= 0xAC00 && ord <= 0xD7A3) ||
                    (ord >= 0x1100 && ord <= 0x11FF) ||
                    (ord >= 0x3130 && ord <= 0x318F) ||
                    (ord >= 0x2E80 && ord <= 0x9FFF) ||
                    (ord >= 0xF900 && ord <= 0xFAFF) ||
                    (ord >= 0xFF00 && ord <= 0xFF60)

        1
      end

      def take(path)
        make_folder(File.dirname(path))
        real = File.realdirpath(path)
        @path = real
        @lock = Lock.acquire(real, warnings: @warnings)
        load(real) if File.exist?(real)
      rescue SystemCallError => error
        close
        raise cannot_save(path, error)
      rescue Error
        close
        raise
      end

      def load(path)
        bytes = File.binread(path)
        if bytes.empty?
          publish(path, Entry.line(@header))
          @written = true
          return
        end

        lines = bytes.each_line.map do |line|
          [line, Entry.parse(line.dup.force_encoding(Encoding::UTF_8).scrub)] #: [String, record?]
        end
        first = lines.filter_map(&:last).first
        unless first && first["type"] == "session" && first["id"].is_a?(String)
          raise Error, "Session file is not a valid tlruby session: #{path}"
        end

        repair(path, lines)
        adopt(path, lines)
        # The full output of its long commands is read from where it names it.
        OutputFiles.keep(bytes)
      end

      # An older version is rewritten whole, keeping the lines that are not
      # records. A last line cut short is ended, so that what comes next gets a
      # line of its own.
      def repair(path, lines)
        if Migrate.call(lines.filter_map(&:last))
          publish(path, lines.map { |line, record| record ? Entry.line(record).b : "#{line.chomp}\n" }.join)
        elsif !lines.last&.first&.end_with?("\n")
          @owed << "\n"
          add(path)
        end
      end

      def adopt(path, lines)
        header = nil #: record?
        unreadable = [] #: Array[Integer]
        lines.each.with_index(1) do |(line, record), number|
          next if line.match?(/\A\s*\z/n)

          if record && !header then header = record
          elsif record && record["type"] == "session" then next
          elsif record && record["id"].is_a?(String)
            @entries << record
          else unreadable << number
          end
        end
        @header = header if header
        @written = true
        @leaf_id = @entries.last&.fetch("id")
        report(path, unreadable)
      end

      def report(path, unreadable)
        unless unreadable.empty?
          several = unreadable.size > 1
          shown = unreadable.first(10).join(", ")
          shown += ", ..." if unreadable.size > 10
          notify "warning: skipped #{unreadable.size} unreadable line#{"s" if several} in #{path} " \
               "(line#{"s" if several} #{shown})"
        end
        parent = branch.first&.fetch("parentId", nil)
        if parent && @entries.none? { |entry| entry["id"] == parent }
          notify "warning: the conversation before a missing entry is left out: #{path}"
        end
      end

      # Pi's order of members: a custom entry names what it is before its place
      # in the tree, the others after.
      def stamp(entry, parent)
        head, rest = entry["type"] == "custom" ? [entry, {}] : [entry.slice("type"), entry.except("type")]
        id = Entry.new_id(@ids)
        @ids[id] = nil
        head.merge({ "id" => id, "parentId" => parent, "timestamp" => Entry.timestamp }, rest)
      end

      # Nothing is written before something is said, so that a run that says
      # nothing leaves no file. +lines+ are those of the last entries.
      def persist(lines, force: false)
        path = @path
        return unless path

        if @written
          @owed << lines.b
          add(path)
        elsif force || @entries.any? { |entry| %w[user assistant].include?(entry.dig("message", "role")) }
          body = @entries.map.with_index { |entry, i| Entry.line(@journal.pack(entry, i)) }
          publish(path, [Entry.line(@header), *body].join)
          @written = true
        end
      rescue SystemCallError => error
        raise cannot_save(path, error)
      end

      # Forgets the entries from the one at +size+ on, whose lines are +bytes+
      # long. What of them reached the file is ended as a line of its own.
      def forget(size, leaf, bytes)
        @entries.slice!(size..).to_a.each { |entry| @ids.delete(entry["id"]) }
        @leaf_id = leaf
        return unless @written

        @owed = @owed.bytesize >= bytes ? @owed.byteslice(0, @owed.bytesize - bytes).to_s : "\n".b
      end

      # Puts a whole file in place at once: it is there complete or not at all.
      def publish(path, data)
        staged = "#{path}.tmp"
        FileUtils.rm_f(staged)
        File.open(staged, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          write_all(file, data)
        end
        File.rename(staged, path)
        schedule_sync(path, folder: true)
      ensure
        FileUtils.rm_f("#{path}.tmp")
      end

      # Appends what is owed to the file. What a write that failed part way did
      # not take stays owed, so the next one goes on where this one stopped.
      def add(path)
        File.open(path, File::WRONLY | File::APPEND) do |file|
          # The fiber blocks, as in #write_all.
          Fiber.blocking do
            until @owed.empty?
              written = file.syswrite(@owed)
              @owed = @owed.byteslice(written, @owed.bytesize - written).to_s
            end
          end
        end
        schedule_sync(path)
      end

      # Coalesces fdatasync/fsync calls onto a background thread so slow
      # filesystems (e.g. near-full Btrfs) do not stall the event loop.
      def schedule_sync(path, folder: false)
        @sync_mutex.synchronize do
          @sync_files[path] = true if folder || !@sync_files.key?(path)
          @sync_thread = Thread.new { run_sync_loop } unless @sync_thread&.alive?
          @sync_cv.signal
        end
      end

      def run_sync_loop
        loop do
          batch = @sync_mutex.synchronize do
            @sync_cv.wait(@sync_mutex) while @sync_files.empty? && !@sync_closing
            break if @sync_files.empty? && @sync_closing

            pending = @sync_files
            @sync_files = {}
            @sync_busy = true
            pending
          end
          break unless batch

          begin
            batch.each do |file_path, with_folder|
              run_sync_file(file_path, with_folder)
            end
          ensure
            @sync_mutex.synchronize do
              @sync_busy = false
              @sync_cv.broadcast
            end
          end
        end
      end

      def run_sync_file(path, with_folder)
        File.open(path, File::RDONLY, &:fdatasync)
        sync_folder(File.dirname(path)) if with_folder
        @sync_mutex.synchronize { @sync_errors.delete(path) }
      rescue StandardError => error
        @sync_mutex.synchronize { @sync_errors[path] = error }
        nil
      end

      def wait_for_sync(path: nil, raise_on_error: false)
        sync_error = nil #: Exception?
        thread_died = false
        @sync_mutex.synchronize do
          @sync_cv.wait(@sync_mutex) while (@sync_busy || !@sync_files.empty?) && @sync_thread&.alive?
          if raise_on_error && path
            sync_error = @sync_errors.delete(path)
            thread_died = sync_error.nil? && @sync_files.key?(path) && !@sync_thread&.alive?
          end
        end
        if sync_error
          raise cannot_save(path, sync_error) if sync_error.is_a?(SystemCallError)

          raise Error, "Cannot save #{path}: #{sync_error.message}"
        end
        raise Error, "Cannot save #{path}: sync thread stopped before flushing" if thread_died
      end

      def stop_sync
        thread = @sync_mutex.synchronize do
          @sync_closing = true
          @sync_cv.broadcast
          @sync_thread
        end
        thread&.join
        @sync_mutex.synchronize do
          @sync_thread = nil
          @sync_closing = false
        end
      end

      # The fiber blocks for the write: a record is on its way to disk before
      # anything else runs.
      def write_all(file, data)
        bytes = data.b
        written = 0
        Fiber.blocking do
          written += file.syswrite(bytes.byteslice(written, bytes.bytesize)) while written < bytes.bytesize
        end
      end

      # Folders are made for their owner only, one at a time, rather than
      # narrowed after they exist.
      def make_folder(folder)
        return if File.directory?(folder)

        parent = File.dirname(folder)
        make_folder(parent)
        begin
          Dir.mkdir(folder, 0o700)
        rescue Errno::EEXIST
          raise unless File.directory?(folder)
        end
        sync_folder(parent)
      end

      def sync_folder(folder) = File.open(folder, &:fsync)

      def notify(message)
        @warnings.puts(message)
      end

      def cannot_save(path, error) = Error.new("cannot save the session to #{path}: #{error.message}")
    end

    # The built-in plugin that records the conversation: it offers the store as
    # "session" and marks each tool call on disk before the tool runs.
    class Plugin
      def initialize(store, warnings:)
        @store = store
        @warnings = warnings
      end

      def name = "session"

      def apply(context)
        context.service("session", @store)
        context.hook("tool_execute") { |call| started(call) }
        context.on_dispose { @store.close }
      end

      private

      # Raising keeps the tool from running.
      def started(call)
        @store.tool_started(call)
      rescue Error => error
        @warnings.puts "#{call.name} did not run: #{error.message}"
        raise
      end
    end
  end
end
