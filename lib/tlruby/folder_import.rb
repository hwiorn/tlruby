# frozen_string_literal: true

# The folder layout, the file names and the credential entries are Pi's
# (packages/coding-agent/src/core/auth-storage.ts and config.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require "fileutils"
require "securerandom"
require_relative "config"
require_relative "file_lock"
require_relative "profile"

module TLRuby
  # Copies chosen parts of an agent folder into a profile's folder, once: from
  # Pi's folder (kind :pi) or from another tlruby profile (:profile). The source
  # is only read. What the target has is never replaced, and what is copied
  # appears whole or not at all. No key is kept in the object.
  class FolderImport
    # The two folders are not apart, so nothing may be written.
    class Refused < StandardError; end

    # One thing is not taken; the message says why.
    class Left < StandardError; end
    private_constant :Left

    # Nothing more can be written.
    class Full < StandardError; end
    private_constant :Full

    MARKER = "pi-import-asked"
    STAGING = ".import-"
    CHOSEN = %i[settings skills instructions].freeze
    SETTINGS_FILES = %w[settings.json models.json keybindings.json].freeze
    PROMPT_FILES = %w[SYSTEM.md APPEND_SYSTEM.md].freeze
    # The settings Pi and tlruby share, and what tlruby takes as their value.
    SHARED = {
      "defaultProvider" => ->(value) { value.is_a?(String) },
      "defaultModel" => ->(value) { value.is_a?(String) },
      "defaultThinkingLevel" => ->(value) { Config::THINKING_LEVELS.include?(value) },
      "defaultTools" => ->(value) { value.is_a?(Array) && value.all?(String) },
      "theme" => ->(value) { !ThemeName.read(value).nil? },
      "retry" => ->(value) { FolderImport.retry?(value) },
      "compaction" => ->(value) { !value.nil? && Compaction::Settings.problem(value).nil? }
    }.freeze
    NOT_TAKEN = {
      "extensions" => "Pi's TypeScript extensions are not imported", "themes" => "themes are not imported",
      "mcp.json" => "MCP servers are not imported", "mods" => "mods are not imported"
    }.freeze
    # The settings Pi keeps for itself: what it has shown, what it counts and how
    # it installs. Nobody would miss one in tlruby.
    PI_OWN = %w[$schema lastChangelogVersion radiusIntroShown extensionChangelogVersions collapseChangelog
                enableAnalytics enableInstallTelemetry trackingId deviceId selfUpdateCommand npmCommand].freeze
    # The kinds of which many are taken, by how their names begin: they are told
    # as a count.
    COUNTED = { "settings.json " => "setting", "skills/" => "skill", "prompts/" => "prompt template" }.freeze
    # A link may not bring these in as something else: they hold keys or talk.
    PRIVATE = %w[auth.json models.json settings.json sessions].freeze
    CONTROL = /[\p{Cc}\u202A-\u202E\u2066-\u2069]/
    HEADER_BYTES = 1 << 20
    # What an import that is told nothing of the environment knows of it.
    NO_ENVIRONMENT = Hash.new.freeze #: Hash[String, String]

    Item = Data.define(:name, :reason)
    Part = Data.define(:key, :names, :chosen)
    Sessions = Data.define(:count, :bytes)
    Found = Data.define(:folder, :file, :path, :bytes)

    # What a source folder has to give, and where Pi keeps its sessions when
    # that is not inside the folder.
    Offer = Data.define(:source, :parts, :here, :all, :elsewhere)

    # Reopened, so that the type check sees whose methods these are.
    class Offer
      # @dynamic initialize, source, parts, here, all, elsewhere

      def lines
        [
          "From #{Profile.printable(source)}:",
          *parts.map { |part| "  #{part.key.to_s.ljust(12)}  #{summary(part)}#{unchosen(part.chosen)}" },
          (sessions_line unless all.count.zero?),
          ("  #{"sessions".ljust(12)}  Pi keeps them in #{elsewhere}; they are not imported from there" if elsewhere)
        ].compact
      end

      private

      def summary(part)
        case part.key
        when :keys then "API keys for #{part.names.join(", ")}"
        when :skills
          prompts, skills = part.names.partition { |name| name.start_with?("prompts/") }
          "#{counted(skills.size, "skill")}, #{counted(prompts.size, "prompt template")}"
        else part.names.join(", ")
        end
      end

      def counted(count, word) = "#{count} #{word}#{"s" unless count == 1}"

      def unchosen(chosen) = ("; not chosen unless you say so" unless chosen)

      def sessions_line
        "  #{"sessions".ljust(12)}  #{here.count} here (#{FolderImport.size(here.bytes)}), " \
          "#{all.count} in all (#{FolderImport.size(all.bytes)})#{unchosen(false)}"
      end
    end

    # What an import took and what it left, and why.
    class Report
      # @dynamic taken, skipped
      attr_reader :taken, :skipped

      def initialize
        @taken = [] #: Array[Item]
        @skipped = [] #: Array[Item]
        @passed_over = [] #: Array[Item]
        @complete = true
      end

      # False when the import stopped before the end.
      def complete? = @complete

      def take(name)
        @taken << Item.new(name: Profile.printable(name), reason: nil)
      end

      def skip(name, reason)
        @skipped << Item.new(name: Profile.printable(name), reason: reason)
      end

      # A setting of Pi's own, which only all the lines name.
      def pass_over(name)
        @passed_over << Item.new(name: Profile.printable(name), reason: "only Pi has a use for it")
      end

      def stop(name, reason)
        @complete = false
        skip(name, reason)
      end

      # What to say of the import: the many of a kind as a count, and what was
      # skipped by name, one line for each kind and reason. With +all+, one line
      # for every item.
      def lines(all: false)
        return [*counted, *named] unless all

        [*taken.map { |item| "Imported: #{item.name}" },
         *[*skipped, *@passed_over].map { |item| "Skipped: #{item.name}: #{item.reason}" }]
      end

      private

      def counted
        taken.map(&:name).group_by { |name| kind_of(name) }.map do |kind, names|
          word = COUNTED[kind]
          next "Imported: #{kind}" unless word

          "Imported: #{names.size} #{word}#{"s" unless names.size == 1}"
        end
      end

      def named
        skipped.group_by { |item| [kind_of(item.name), item.reason] }.map do |(_, reason), items|
          "Skipped: #{items.map(&:name).join(", ")}: #{reason}"
        end
      end

      # How +name+ begins when its kind has many, else the name itself.
      def kind_of(name) = COUNTED.keys.find { |start| name.start_with?(start) } || name
    end

    # Pi's folder: what PI_CODING_AGENT_DIR names, else ~/.pi/agent; nil when
    # there is none.
    def self.pi_folder(home, env, cwd)
      moved = env["PI_CODING_AGENT_DIR"].to_s
      path = if !moved.empty? then Profile.expand(moved, home, cwd)
             elsif !home.empty? then File.join(home, ".pi", "agent")
             end
      path if path && File.directory?(path)
    end

    # Whether to ask, on a start, if Pi's things should be imported: once, and
    # only where there is a screen to ask on.
    def self.ask?(source:, target:, screen:)
      return false unless screen && source && target

      !File.exist?(File.join(target, MARKER))
    end

    # Keeps in mind that the question was answered. Returns nil, or a warning.
    def self.answered(target)
      FileUtils.mkdir_p(target, mode: 0o700)
      File.write(File.join(target, MARKER), "", perm: 0o600)
      nil
    rescue SystemCallError => error
      "Warning: the question about Pi will be asked again: #{Profile.reason(error)}."
    end

    def self.size(bytes)
      return "#{bytes} B" if bytes < 1024

      power = (Math.log2(bytes) / 10).floor.clamp(1, 3)
      format("%<value>.1f %<unit>s", value: bytes.fdiv(1 << (10 * power)), unit: %w[KB MB GB].fetch(power - 1))
    end

    def self.retry?(value)
      return false unless value.is_a?(Hash)

      value.all? do |key, inner|
        case key
        when "enabled" then [true, false].include?(inner)
        when "provider" then retry?(inner)
        else inner.is_a?(Integer) && !inner.negative?
        end
      end
    end

    # +uid+ is whose auth.json may be read. +home+ and +env+ say where Pi was
    # told to keep its sessions.
    def initialize(source:, target:, kind:, cwd:, home: "", env: NO_ENVIRONMENT, uid: Process.uid)
      @target = target.dup.force_encoding(Encoding::UTF_8)
      @source = canonical(source.dup.force_encoding(Encoding::UTF_8))
      @kind = kind
      @cwd = cwd
      @home = home
      @env = env
      @uid = uid
      @staging = nil #: String?
    end

    # What there is to choose from, or nil without a source folder.
    def offer
      return unless File.directory?(@source)

      unused = Report.new
      parts = [
        Part.new(key: :settings, names: present_names(SETTINGS_FILES), chosen: true),
        Part.new(key: :skills, names: entries("skills") + entries("prompts"), chosen: true),
        Part.new(key: :instructions, names: present_names(PROMPT_FILES + instruction_names), chosen: true),
        Part.new(key: :keys, names: credentials(unused).keys.map { |name| Profile.printable(name) }, chosen: false)
      ].reject { |part| part.names.empty? }
      found = found_sessions(unused)
      here = Profile.session_folder_name(@cwd)
      Offer.new(source: @source, parts: parts, here: total(found.select { _1.folder == here }), all: total(found),
                elsewhere: sessions_elsewhere)
    end

    # Copies the +parts+ (of :settings, :skills, :instructions, :keys) and, for
    # +sessions+ :here or :all, the sessions of this folder or of every one.
    def import(parts, sessions: nil)
      report = Report.new
      return report unless File.directory?(@source)

      separate
      NOT_TAKEN.each { |name, reason| report.skip(name, reason) if File.exist?(File.join(@source, name)) }
      begin
        copy_parts(parts, report)
        copy_sessions(sessions, report) if sessions
      rescue Full
        report
      ensure
        discard
      end
      report
    end

    private

    def copy_parts(parts, report)
      # Asked before models.json is copied, whose own keys do not count.
      had = parts.include?(:keys) ? providers_with_a_model_key : [] #: Array[String]
      if parts.include?(:settings)
        copy_settings(report)
        copy_models(report, parts.include?(:keys))
        copy_keyboard(report)
      end
      %w[skills prompts].each { |folder| copy_entries(folder, report) } if parts.include?(:skills)
      copy_instructions(report) if parts.include?(:instructions)
      copy_keys(had, report) if parts.include?(:keys)
    end

    # Runs the block for one thing, and reports why it was left.
    def unit(report, name)
      yield
    rescue Left => left
      report.skip(name, left.message)
    rescue Errno::ENOSPC, Errno::EDQUOT, Errno::EFBIG
      report.stop(name, "the disk is full")
      raise Full
    rescue SystemCallError => error
      report.skip(name, Profile.reason(error))
    end

    # --- where things are read and written

    def canonical(path)
      File.realpath(path)
    rescue SystemCallError
      parent = File.dirname(path)
      parent == path ? path : File.join(canonical(parent), File.basename(path))
    end

    def inside?(path, folder) = path == folder || path.start_with?(File.join(folder, ""))

    def separate
      target = canonical(@target)
      return unless inside?(target, @source) || inside?(@source, target)

      raise Refused, "Nothing was imported: #{Profile.printable(@target)} and the source folder are not apart."
    end

    # +path+ of the source as it may be read, nil when nothing is there.
    def readable(path)
      return path unless File.lstat(path).symlink?

      real = File.realpath(path)
      raise Left, "a link that leads out of the source folder" unless inside?(real, @source)

      real
    rescue Errno::ELOOP
      raise Left, "a link that goes round"
    rescue Errno::ENOENT, Errno::ENOTDIR
      raise Left, "a link that leads nowhere" if File.symlink?(path)

      nil
    end

    def present(relative) = readable(File.join(@source, relative))

    # Where +relative+ goes in the target, unless that is in the source after all.
    def destination(relative)
      path = File.join(@target, relative)
      raise Left, "tlruby's copy leads into the source folder" if inside?(canonical(path), @source)

      path
    end

    def there?(path) = File.exist?(path) || File.symlink?(path)

    def fresh
      staging = @staging || begin
        FileUtils.mkdir_p(@target, mode: 0o700)
        Profile.sweep(@target, STAGING)
        made = File.join(@target, "#{STAGING}#{Process.pid}-#{SecureRandom.hex(4)}")
        Dir.mkdir(made, 0o700)
        @staging = made
      end
      File.join(staging, SecureRandom.hex(8))
    end

    def discard
      staging = @staging or return
      FileUtils.rm_rf(staging)
      @staging = nil
    end

    def write(path, content, mode)
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, mode) do |file|
        file.chmod(mode)
        file.binmode
        file.write(content)
        file.fdatasync
      end
    end

    # Gives a staged file or folder its name, never over another.
    def publish(staged, path)
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      return File.rename(staged, path) if File.directory?(staged)

      begin
        File.link(staged, path)
      rescue Errno::EPERM, Errno::EOPNOTSUPP, NotImplementedError
        File.rename(staged, path) # a file system without hard links
      end
    rescue Errno::EEXIST, Errno::ENOTEMPTY
      raise Left, "tlruby already has it"
    end

    # Writes a file that may exist with what was added to it, keeping its mode.
    def replace(path, content, mode = nil)
      real = canonical(path)
      mode ||= File.exist?(real) ? File.stat(real).mode & 0o777 : 0o600
      beside = File.dirname(real) != canonical(@target)
      staged = beside ? "#{real}.#{Process.pid}-#{SecureRandom.hex(4)}" : fresh
      begin
        write(staged, content, mode)
        File.rename(staged, real)
      ensure
        FileUtils.rm_f(staged)
      end
    end

    # --- reading

    def bytes(path)
      raise Left, "not a regular file" unless File.stat(path).file?

      File.binread(path)
    end

    # The JSON object in +path+. What is wrong is never quoted: it may be a key.
    def object(path, problem = "not a JSON object")
      found = JSON.parse(bytes(path).force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF"))
      raise Left, problem unless found.is_a?(Hash)

      found
    rescue JSON::ParserError, EncodingError, ArgumentError
      raise Left, problem
    end

    def own(relative, path)
      return {} unless there?(path)

      object(path, "tlruby's #{relative} is not a JSON object, so it is left alone")
    end

    # The names in a folder of the source that can be shown and taken.
    def entries(folder)
      from = present(folder) or return []
      listed(from).reject { unprintable?(_1) }.map { "#{folder}/#{_1}" }
    rescue Left, SystemCallError
      [] # the import says why
    end

    # A name that begins with a dot is a program's own file, never a skill or a
    # prompt.
    def listed(from) = Dir.children(from, encoding: Encoding::UTF_8).reject { _1.start_with?(".") }.sort

    # Pi's order: the variable, then its setting. nil when the sessions are in
    # the source folder.
    def sessions_elsewhere
      return unless @kind == :pi

      named = @env["PI_CODING_AGENT_SESSION_DIR"].to_s
      named = sessions_setting.to_s if named.empty?
      return if named.empty?

      path = Profile.expand(named, @home, @cwd)
      Profile.shown(path, @home) unless path == File.join(@source, "sessions")
    end

    def sessions_setting
      path = present("settings.json") or return
      value = object(path)["sessionDir"]
      value if value.is_a?(String)
    rescue Left, SystemCallError
      nil # the import says why
    end

    def present_names(names) = names.select { there?(File.join(@source, _1)) }

    def instruction_names = SystemPrompt::Instructions::Settings::NAMES

    def unprintable?(name) = !name.valid_encoding? || CONTROL.match?(name)

    # --- settings, models and keyboard keys

    def copy_settings(report)
      unit(report, "settings.json") do
        from = present("settings.json") or next
        theirs = object(from)
        path = destination("settings.json")
        locked(path) do
          mine = own("settings.json", path)
          added = new_settings(theirs, mine, report)
          next if added.empty?

          replace(path, "#{JSON.pretty_generate(mine.merge(added))}\n")
          added.each_key { report.take("settings.json #{_1}") }
        end
      end
    end

    # Runs the block, which reads, changes and writes the file at +path+, while
    # no other tlruby does.
    def locked(path, &)
      FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
      FileLock.hold(path, &)
    rescue FileLock::Busy => error
      raise Left, error.message
    end

    def new_settings(theirs, mine, report)
      theirs.filter_map do |key, value|
        if @kind == :pi && PI_OWN.include?(key)
          report.pass_over("settings.json #{key}")
          next
        end
        reason = mine.key?(key) ? "tlruby already has it" : refusal(key, value)
        next [key, without_secrets(key, value, report)] unless reason

        report.skip("settings.json #{key}", reason)
        nil
      end.to_h
    end

    def without_secrets(key, value, report)
      taken = [] #: Array[String]
      clean = scrub(value, taken)
      report.skip("settings.json #{key}", "keys written out in it are not copied") unless taken.empty?
      clean
    end

    def refusal(key, value)
      return "not taken: tlruby keeps its own sessions folder" if key == "sessionDir"
      return unless @kind == :pi

      usable = SHARED[key] or return "tlruby does not know this setting"
      "tlruby cannot use this value" unless usable.call(value)
    end

    # +value+ without the keys and headers that are written out; the providers
    # or places they were taken from are added to +taken+.
    def scrub(value, taken, at = nil)
      case value
      when Array then value.map { |inner| scrub(inner, taken, at) }
      when Hash
        kept = {} #: Hash[String, untyped] # untyped: parsed JSON of any shape, copied as it is
        value.each do |key, inner|
          if key == "apiKey" && secret?(inner)
            taken << (at || key)
          elsif key == "headers" && inner.is_a?(Hash)
            plain = inner.reject { |_, header| secret?(header) }
            taken << "headers" unless plain.size == inner.size
            kept[key] = plain
          else
            kept[key] = scrub(inner, taken, at || (key unless key == "providers"))
          end
        end
        kept
      else value
      end
    end

    def secret?(value)
      value.is_a?(String) && (Config::Secret.literal?(value) || reads_source?(value))
    end

    def reads_source?(value)
      value.start_with?("!") && (value.include?(@source) || value.include?(@kind == :pi ? ".pi/" : ".tlruby/"))
    end

    def copy_models(report, with_keys)
      unit(report, "models.json") do
        from = present("models.json") or next
        theirs = object(from)
        taken = [] #: Array[String]
        clean = scrub(theirs, taken)
        path = destination("models.json")
        raise Left, "tlruby already has it" if there?(path)

        staged = fresh
        write(staged, clean == theirs ? bytes(from) : "#{JSON.pretty_generate(clean)}\n", 0o600)
        publish(staged, path)
        report.take("models.json")
        left_out(taken, with_keys, report)
      end
    end

    def left_out(taken, with_keys, report)
      providers = taken.uniq - ["headers"]
      providers.each { report.skip("the key for #{_1}", "keys are not chosen") } unless with_keys
      return unless taken.include?("headers")

      report.skip("headers in models.json", "values written out are secrets and are not copied")
    end

    def copy_keyboard(report)
      unit(report, "keybindings.json") do
        from = present("keybindings.json") or next
        object(from)
        path = destination("keybindings.json")
        raise Left, "tlruby already has it" if there?(path)

        staged = fresh
        write(staged, bytes(from), 0o600)
        publish(staged, path)
        report.take("keybindings.json")
      end
    end

    # --- skills, templates and instructions

    def copy_entries(folder, report)
      unit(report, folder) do
        from = present(folder) or next
        listed(from).each do |entry|
          name = "#{folder}/#{entry}"
          next report.skip(name, "its name has control characters") if unprintable?(entry)

          add(name, File.join(from, entry), report)
        end
      end
    end

    def copy_instructions(report)
      PROMPT_FILES.each { |name| add(name, File.join(@source, name), report) if there?(File.join(@source, name)) }
      # tlruby reads the first of these names, so another one would take over.
      mine = instruction_names.find { |name| there?(File.join(@target, name)) }
      present_names(instruction_names).each do |name|
        next report.skip(name, "tlruby already has #{mine}") if mine

        add(name, File.join(@source, name), report)
      end
    end

    # Copies one file or folder under its own name.
    def add(name, from, report)
      unit(report, name) do
        path = destination(name)
        raise Left, "tlruby already has it" if there?(path)

        real = readable(from) or next
        staged = fresh
        copy(real, staged, name, report, [])
        publish(staged, path)
        report.take(name)
      end
    end

    # Copies the file or folder at +from+ to +to+, which is not there yet.
    def copy(from, to, name, report, walked)
      raise Left, "a link to the settings, keys or sessions of the source" if private?(from)

      stat = File.stat(from)
      return write(to, bytes(from), stat.mode.anybits?(0o111) ? 0o700 : 0o600) unless stat.directory?

      real = File.realpath(from)
      raise Left, "a link that goes round" if walked.include?(real)

      Dir.mkdir(to, 0o700)
      copy_folder(from, to, name, report, [*walked, real])
    end

    def copy_folder(from, to, name, report, walked)
      Dir.children(from, encoding: Encoding::UTF_8).sort.each do |entry|
        inner = "#{name}/#{entry}"
        begin
          raise Left, "its name has control characters" if unprintable?(entry)

          real = readable(File.join(from, entry)) or next
          copy(real, File.join(to, entry), inner, report, walked)
        rescue Left => left
          report.skip(inner, left.message)
        end
      end
    end

    def private?(path)
      real = File.realpath(path)
      real == @source || PRIVATE.any? { |name| inside?(real, canonical(File.join(@source, name))) }
    end

    # --- API keys

    # The API keys of the source by provider. A subscription login is never one.
    def credentials(report)
      found = {} #: Hash[String, String]
      unit(report, "auth.json") do
        each_provider("auth.json", nil) do |provider, entry|
          reason = not_a_key(entry)
          next found[provider] = entry["key"] unless reason

          name = entry.is_a?(Hash) && entry["type"] == "oauth" ? "login" : "key"
          report.skip("the #{name} for #{provider}", reason)
        end
      end
      unit(report, "models.json") { model_keys(found, report) }
      found
    end

    def each_provider(file, under)
      from = present(file) or return
      raise Left, "it belongs to another user" unless File.stat(from).uid == @uid

      held = object(from)
      held = held[under] if under
      held.each { |provider, entry| yield provider, entry } if held.is_a?(Hash)
    end

    # A key written out in models.json is kept with the others in auth.json.
    def model_keys(found, report)
      each_provider("models.json", "providers") do |provider, entry|
        key = entry["apiKey"] if entry.is_a?(Hash)
        next unless key.is_a?(String) && Config::Secret.literal?(key) && !found.key?(provider)

        reason = not_a_key({ "type" => "api_key", "key" => key })
        reason ? report.skip("the key for #{provider}", reason) : found[provider] = key
      end
    end

    def not_a_key(entry)
      return "it has no key" unless entry.is_a?(Hash)
      return "a subscription login is not imported" if entry["type"] == "oauth"
      return "tlruby uses API keys only" unless entry["type"] == "api_key"

      key = entry["key"]
      return "it has no key" unless key.is_a?(String) && !key.empty?
      return "a subscription token is not imported" if key.start_with?("sk-ant-oat")

      "its command reads the source folder" if reads_source?(key)
    end

    def providers_with_a_model_key
      providers = object(File.join(@target, "models.json"))["providers"]
      providers.is_a?(Hash) ? providers.select { |_, entry| entry.is_a?(Hash) && entry["apiKey"] }.keys : []
    rescue Left, SystemCallError
      [] # no models.json of tlruby's own that names a key
    end

    def copy_keys(had, report)
      theirs = credentials(report)
      return if theirs.empty?

      unit(report, "auth.json") do
        path = destination("auth.json")
        locked(path) do
          mine = own("auth.json", path)
          added = theirs.reject do |provider, _|
            (mine.key?(provider) || had.include?(provider)).tap do |has|
              report.skip("the key for #{provider}", "tlruby already has a key for it") if has
            end
          end
          next if added.empty?

          entries = added.transform_values { |key| { "type" => "api_key", "key" => key } }
          replace(path, "#{JSON.pretty_generate(mine.merge(entries))}\n", 0o600)
          added.each_key { report.take("API key for #{_1}") }
        end
      end
    end

    # --- sessions

    # The session files of the source, by their sizes alone.
    def found_sessions(report)
      found = [] #: Array[Found]
      unit(report, "sessions") do
        root = present("sessions") or next
        Dir.children(root, encoding: Encoding::UTF_8).each { |folder| sessions_in(root, folder, found, report) }
      end
      found
    end

    def sessions_in(root, folder, found, report)
      unit(report, "sessions/#{folder}") do
        from = readable(File.join(root, folder))
        next unless from && File.directory?(from)

        Dir.children(from, encoding: Encoding::UTF_8).each do |file|
          next unless file.valid_encoding? && file.end_with?(".jsonl")

          unit(report, "sessions/#{folder}/#{file}") do
            path = File.join(from, file)
            stat = File.lstat(path)
            if stat.symlink?
              path = readable(path) or next
              stat = File.stat(path)
            end
            found << Found.new(folder: folder, file: file, path: path, bytes: stat.size) if stat.file?
          end
        end
      end
    end

    def total(found) = Sessions.new(count: found.size, bytes: found.sum(&:bytes))

    def copy_sessions(which, report)
      here = Profile.session_folder_name(@cwd)
      found = found_sessions(report).select { which == :all || _1.folder == here }
      tally = { taken: 0, bytes: 0, kept: 0 }
      begin
        found.group_by(&:folder).each do |folder, files|
          unit(report, "sessions/#{folder}") do
            ids = ids_in(destination("sessions/#{folder}"))
            files.sort_by(&:file).each { |file| copy_session(file, ids, tally, report) }
          end
        end
      ensure
        # What was taken is told even when a full disk ends the import here.
        tell_sessions(tally, report)
      end
    end

    def tell_sessions(tally, report)
      taken = tally.fetch(:taken)
      kept = tally.fetch(:kept)
      report.take("#{taken} session#{"s" unless taken == 1} (#{FolderImport.size(tally.fetch(:bytes))})") if taken.positive?
      report.skip("#{kept} session#{"s" unless kept == 1}", "tlruby already has #{kept == 1 ? "it" : "them"}") if kept.positive?
    end

    # The same session, by its file name or its id, is not taken twice; one that
    # went on in tlruby stays as it is.
    def copy_session(file, ids, tally, report)
      unit(report, "sessions/#{file.folder}/#{file.file}") do
        held = bytes(file.path)
        # Pi may be writing: what follows the last line end is not there yet.
        held = held.byteslice(0, (held.rindex("\n") || -1) + 1).to_s
        id = session_id(held[0, held.index("\n") || 0].to_s) or raise Left, "not a session file"
        path = destination("sessions/#{file.folder}/#{file.file}")
        next tally[:kept] = tally.fetch(:kept) + 1 if there?(path) || ids.include?(id)

        staged = fresh
        write(staged, held, 0o600)
        publish(staged, path)
        ids[id] = true
        tally[:taken] = tally.fetch(:taken) + 1
        tally[:bytes] = tally.fetch(:bytes) + held.bytesize
      end
    end

    def session_id(line)
      return if line.bytesize > HEADER_BYTES

      header = JSON.parse(line.dup.force_encoding(Encoding::UTF_8))
      header["id"] if header.is_a?(Hash) && header["type"] == "session" && header["id"].is_a?(String)
    rescue JSON::ParserError, EncodingError, ArgumentError
      nil
    end

    def ids_in(folder)
      ids = {} #: Hash[String, bool]
      return ids unless File.directory?(folder)

      Dir.children(folder, encoding: Encoding::UTF_8).each do |file|
        next unless file.valid_encoding? && file.end_with?(".jsonl")

        line = File.open(File.join(folder, file), "rb") { _1.gets("\n", HEADER_BYTES) }
        id = session_id(line.to_s)
        ids[id] = true if id
      end
      ids
    end
  end
end
