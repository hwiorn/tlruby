# frozen_string_literal: true

# The files, the setting names, how a project's settings override the user's
# and how a key is written are adapted from Pi (packages/coding-agent/src/core/
# settings-manager.ts, model-config.ts, auth-storage.ts and
# resolve-config-value.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "json"
require_relative "agent/controller"
require_relative "compaction"
require_relative "instructions"
require_relative "key_mask"
require_relative "mods/status_area/options"
require_relative "models"
require_relative "profile"
require_relative "llm/retry"
require_relative "todo"
require_relative "skill_settings"
require_relative "theme_name"

module TLRuby
  # The settings of a profile's folder and of the project's .tlruby folder. A
  # project's files come from whoever wrote the project: they cannot say where
  # requests go, which key they carry or what is run, and they can only tighten
  # limits, retries and the tools that change things.
  class Config
    class Invalid < StandardError
    end

    class Connection
      # @dynamic base_url, api, key, key_source
      attr_reader :base_url, :api, :key, :key_source

      def initialize(base_url:, api:, key:, key_source:, official:)
        @base_url = base_url
        @api = api
        @key = key
        @key_source = key_source
        @official = official
      end

      # Whether requests go to the provider's own address.
      def official? = @official
    end

    class Source
      # @dynamic path
      attr_reader :path

      def initialize(path)
        @path = path
      end

      # The object in the file, or nil when there is no file. An error never
      # quotes the content, which may be a key.
      def read(encoding: "UTF-8")
        return unless File.exist?(@path)

        invalid("is not a regular file") unless File.file?(@path)
        found = JSON.parse(File.read(@path, encoding: encoding))
        invalid("must hold a JSON object") unless found.is_a?(Hash)
        found
      rescue JSON::ParserError => error
        raise Invalid, "#{@path}:#{error.message[/at line (\d+)/, 1] || 1}: not valid JSON"
      rescue SystemCallError, EncodingError => error
        invalid("cannot be read (#{error.class})")
      end

      def string(from, key, name = key)
        value = from[key]
        return value if value.nil? || value.is_a?(String)

        invalid("#{name} must be a string")
      end

      def object(from, key, name = key)
        none = {} #: record
        value = from.fetch(key, none)
        return value if value.is_a?(Hash)

        invalid("#{name} must be an object")
      end

      def invalid(problem) = raise(Invalid, "#{@path}: #{problem}")
    end

    # A key as Pi's files may write it. A command is run only when its key is
    # asked for, in the home folder, and only what it prints is kept.
    class Secret
      INTERPOLATION = /\$(?:([$!])|\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))/
      OUTPUT_BYTES = 64 * 1024

      def self.literal?(value) = !value.to_s.empty? && !value.to_s.start_with?("$", "!")

      def initialize(env, folder:, seconds:)
        @env = env
        @folder = folder
        @seconds = seconds
      end

      # nil when a variable it names is not set or its command gives nothing.
      def resolve(value)
        return command(value.delete_prefix("!")) if value.start_with?("!")

        missing = false
        text = value.gsub(INTERPOLATION) do
          escaped = Regexp.last_match(1)
          next escaped if escaped

          found = @env[Regexp.last_match(2) || Regexp.last_match(3).to_s]
          missing ||= found.to_s.empty?
          found.to_s
        end
        text unless missing || text.empty?
      end

      private

      def command(line)
        reader, writer = IO.pipe
        pid = nil #: Integer?
        status = nil #: Process::Status?
        begin
          pid = spawn("/bin/sh", "-c", line, in: File::NULL, out: writer, err: File::NULL, pgroup: true,
                                                     chdir: @folder || "/")
          writer.close
          deadline = now + @seconds
          output = collect(reader, deadline)
          status = ended(pid, deadline) if output
          found = output.to_s.scrub.strip
          found unless !status&.success? || found.empty?
        ensure
          writer.close
          reader.close
          if pid
            # What the command left running ends with it.
            begin
              Process.kill(:KILL, -pid)
            rescue Errno::ESRCH, Errno::EPERM
              # Nothing is left in the group.
            end
            Process.wait(pid) unless status
          end
        end
      rescue SystemCallError
        nil
      end

      # All it printed, or nil when it was too slow or too much.
      def collect(reader, deadline)
        output = +""
        loop do
          left = deadline - now
          return if left <= 0 || output.bytesize > OUTPUT_BYTES
          next unless reader.wait_readable(left)

          piece = reader.read_nonblock(OUTPUT_BYTES, exception: false) #: String | Symbol | nil
          return output if piece.nil?

          output << piece if piece.is_a?(String)
        end
      end

      def ended(pid, deadline)
        loop do
          _, status = Process.wait2(pid, Process::WNOHANG)
          return status if status
          return if now >= deadline

          sleep 0.005
        end
      end

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    DEFAULT_URLS = { "anthropic" => "https://api.anthropic.com", "openai" => "https://api.openai.com/v1" }.freeze
    APIS = { "anthropic" => ["anthropic-messages"].freeze,
             "openai" => %w[openai-responses openai-completions].freeze }.freeze
    # The settings of skills, read by SkillSettings.
    SKILL_KEYS = [SkillSettings::PATHS, SkillSettings::CLAUDE, SkillSettings::OVERRIDES].freeze
    KEY_VARIABLES = { "anthropic" => "ANTHROPIC_API_KEY", "openai" => "OPENAI_API_KEY" }.freeze
    URL_VARIABLES = { "anthropic" => "ANTHROPIC_BASE_URL", "openai" => "OPENAI_BASE_URL" }.freeze
    TOOLS = %w[read bash edit write grep find ls todo ask timer subagent ptc].freeze
    DEFAULT_TOOLS = %w[read bash edit write todo ask timer subagent ptc].freeze
    CHANGING_TOOLS = %w[bash edit write timer ptc].freeze
    THINKING_LEVELS = %w[off minimal low medium high xhigh max].freeze
    # Settings that say where requests go, which key they carry, what is run or
    # where files are written.
    NOT_FOR_A_PROJECT = %w[providers apiKey baseUrl headers api authHeader shellPath shellCommandPrefix
                           npmCommand httpProxy plugins hooks sessionDir disableAllHooks theme judgeModel
                           sandbox background bypassPermissions].freeze
    # What the catalog does not take of a provider yet, beside what it names
    # itself.
    NOT_YET = %w[headers authHeader].freeze
    LIMITS = %w[tokens seconds repeats].freeze
    # Pi's defaults under its names: what a project may only go below.
    standard = LLM::Retry::Settings.new
    DEFAULT_RETRY = {
      "maxRetries" => standard.max_retries, "baseDelayMs" => standard.base_delay_ms,
      "maxAgentDelayMs" => standard.max_agent_delay_ms,
      "provider" => { "maxRetries" => standard.provider_max_retries,
                      "maxRetryDelayMs" => standard.max_retry_delay_ms }.freeze
    }.freeze
    # Pi's time for a key command.
    COMMAND_SECONDS = 10
    # How much the screen moves, as "motion" in the settings says it.
    MOTIONS = %w[off subtle full].freeze
    DEFAULT_MOTION = "subtle"
    # What "terminal" in the settings can turn off; the first is tlruby's own.
    TERMINAL_SWITCHES = %w[showTerminalTitle showTerminalProgress].freeze

    def self.choose_tools(list, base, available = TOOLS)
      selected =
        if !list
          base
        elsif !list.empty? && list.all? { |entry| entry.start_with?("+", "-") }
          list.reduce(base) do |names, entry|
            name = entry[1..].to_s
            entry.start_with?("+") ? names | [name] : names - [name]
          end
        else
          available.select { |name| list.any? { |pattern| File.fnmatch(pattern, name) } }
        end
      selected.include?("bash") ? selected : selected - ["ptc"]
    end

    # +folder+ is the profile's, nil when there is none; only the user chooses
    # it, never a project.
    def self.load(home:, cwd:, env:, folder: Profile.select(home: home, env: env, cwd: cwd).folder, project: true,
                  command_seconds: COMMAND_SECONDS)
      new(home: home, cwd: cwd, env: env, folder: folder, command_seconds: command_seconds).read(project: project)
    end

    # @dynamic default_provider, default_model, default_thinking, user_thinking, default_tools, session_dir
    # @dynamic retry, limits, motion, mouse, join_pasted_lines, notices, context_files, catalog, folder
    # @dynamic skill_settings, project_skill_settings, compaction, todo, disable_all_hooks, plugins
    # The model that judges undecided actions, and whether model commands are
    # confined; both the user's own to say.
    # @dynamic judge_model, sandbox, background
    # @dynamic auto_fold_tools, bypass_permissions
    attr_reader :judge_model, :sandbox, :background, :bypass_permissions
    attr_reader :default_provider, :default_model, :default_thinking, :user_thinking, :default_tools,
                :session_dir, :retry, :limits, :motion, :mouse, :join_pasted_lines, :auto_fold_tools, :notices, :context_files, :catalog,
                :folder, :skill_settings, :project_skill_settings
    attr_reader :compaction, :todo, :disable_all_hooks, :plugins
    # @dynamic command_hooks
    attr_reader :command_hooks
    # The theme of the screen, one of ThemeName::ALL.
    # @dynamic theme
    attr_reader :theme
    # @dynamic status_area
    attr_reader :status_area
    # Whether the terminal is told the title and the progress of the work.
    # @dynamic terminal_title, terminal_progress
    attr_reader :terminal_title, :terminal_progress
    # Differs after auth.json or models.json was saved and read again.
    # @dynamic keys_stamp
    attr_reader :keys_stamp

    def initialize(home:, cwd:, env:, folder:, command_seconds:)
      @compaction = Compaction::Settings.new
      @todo = Todo::Settings.new
      @status_area = Mods::StatusArea::DEFAULTS
      @home = home
      @folder = folder
      @cwd = cwd
      @env = env
      @secret = Secret.new(env, folder: (home unless home.empty?), seconds: command_seconds)
      @providers = {}
      @keys = {}
      @notices = []
      @retry = LLM::Retry::Settings.new
      @limits = Agent::Limits.new
      @motion = DEFAULT_MOTION
      @theme = ThemeName::DEFAULT
      @mouse = true
      @join_pasted_lines = true
      @auto_fold_tools = true
      @terminal_title = @terminal_progress = true
      @command_hooks = [] #: Array[CommandHooks]
      @disable_all_hooks = false
      @sandbox = @background = true
      @context_files = SystemPrompt::Instructions::Settings.new
      @catalog = Models::Catalog.new(file: shown("models.json"))
      @skill_settings = SkillSettings.new
      @project_skill_settings = {} #: record
    end

    # A broken file of the user's stops the run, where Pi warns and goes on:
    # going on would drop the user's limits and server address without a sound.
    def read(project:)
      mine = user_source("settings.json")
      mine = mine ? settings_of(mine) : {} #: record
      @keys_stamp = saved_stamp
      read_key_files
      theirs, path = project ? project_settings : [{}, ""] #: [record, String]
      merge(mine, theirs, path)
      self
    end

    # Reads auth.json and models.json again when one of them was saved since
    # they were read, and returns what there is to say of them. A broken file
    # raises Invalid and leaves what was read before.
    def reread_keys
      stamp = saved_stamp
      return [] if stamp == @keys_stamp

      before = [@providers, @keys, @catalog] #: [Hash[String, record], Hash[String, String?], Models::Catalog]
      said = @notices.size
      begin
        read_key_files
      rescue Invalid
        @providers, @keys, @catalog = before
        raise
      end
      @keys_stamp = stamp
      @notices.drop(said)
    end

    # The address, protocol and key that +provider+ is asked with for +model+.
    # The key is taken in Pi's order: --api-key, auth.json, models.json, then
    # the environment.
    def connection(provider, api_key: nil, keyed: true, model: nil)
      entry = section(@providers, provider)
      official = DEFAULT_URLS[provider]
      url = model&.base_url || entry["baseUrl"] || environment(URL_VARIABLES[provider]) || official.to_s
      given = entry["api"] || (environment("OPENAI_API") if provider == "openai")
      api = DEFAULT_URLS.key?(provider) ? given || model&.api || APIS.fetch(provider).first : model&.api || given
      key, source = keyed ? key_of(provider, api_key) : []
      # A key from a command is only known here, where it is asked for.
      KeyMask::SHARED.add(api_key, key)
      Connection.new(base_url: url, api: api.to_s, key: key, key_source: source, official: url.chomp("/") == official)
    end

    # The providers with a key that a command gives: it is known only once the
    # command has run, so it cannot be taken out of anything before that.
    def command_keys
      (@keys.keys | @providers.keys).select do |provider|
        [@keys[provider], @providers.dig(provider, "apiKey")].any? { |value| value.to_s.start_with?("!") }
      end
    end

    # Whether there is a key for +provider+. No key command is run to find out.
    def key?(provider, api_key: nil)
      return true if present(api_key) || environment(KEY_VARIABLES[provider])

      Models.key?([@keys[provider], @providers.dig(provider, "apiKey")], @secret)
    end

    # The path of +file+ in the profile's folder, as a message shows it.
    def shown(file) = folder ? Profile.shown(File.join(folder.to_s, file), @home) : file

    private

    def read_key_files
      @providers = {}
      @keys = {}
      @catalog = Models::Catalog.new(file: shown("models.json"))
      read_keys
      read_models
      hide_keys
    end

    def saved_stamp
      %w[auth.json models.json].map do |name|
        source = user_source(name) or next
        stat = File.stat(source.path)
        [stat.mtime, stat.size, stat.ino]
      rescue SystemCallError
        nil
      end
    end

    # The keys that are written down or in the environment, none of which a
    # command's output may show. No key command is run for it.
    def hide_keys
      written = [*@keys.values, *@providers.values.map { |entry| entry["apiKey"] }]
      stored = written.filter_map { |value| value.to_s unless value.to_s.start_with?("!") }
      names = stored.flat_map { |value| value.scan(Secret::INTERPOLATION).map { |_, braced, bare| braced || bare } }
      exported = (KEY_VARIABLES.values + names.compact).map { |name| environment(name) }
      KeyMask::SHARED.add(*exported, *stored.map { |value| @secret.resolve(value) })
    end

    def key_of(provider, api_key)
      return [api_key, "--api-key"] if present(api_key)

      stored = { "auth.json" => @keys[provider], "models.json" => @providers.dig(provider, "apiKey") }
      stored.each do |file, value|
        found = present(value) && @secret.resolve(value.to_s)
        return [found, shown(file)] if found
      end
      variable = KEY_VARIABLES[provider]
      found = environment(variable)
      [found, (variable if found)]
    end

    def present(value) = (value unless value.to_s.empty?)

    def environment(variable) = (present(@env[variable]) if variable)

    def section(from, key)
      none = {} #: record
      from.fetch(key, none)
    end

    def user_source(name)
      kept = folder
      Source.new(File.join(kept, name)) if kept
    end

    # The settings tlruby uses, checked. Pi's other settings are passed over.
    def settings_of(source)
      found = source.read or return {}
      settings = {} #: record
      %w[defaultProvider defaultModel defaultThinkingLevel sessionDir].each do |key|
        value = source.string(found, key)
        settings[key] = value if value
      end
      level = settings["defaultThinkingLevel"]
      if level && !THINKING_LEVELS.include?(level)
        source.invalid("defaultThinkingLevel must be one of #{THINKING_LEVELS.join(", ")}")
      end
      tools = checked_tools(source, found)
      settings["defaultTools"] = tools if tools
      motion = checked_motion(source, found)
      settings["motion"] = motion if motion
      theme = checked_theme(source, found)
      settings["theme"] = theme if theme
      mouse = checked_mouse(source, found)
      settings["mouse"] = mouse unless mouse.nil?
      joined = checked_join(source, found)
      settings["joinPastedLines"] = joined unless joined.nil?
      auto_fold = checked_auto_fold_tools(source, found)
      settings["autoFoldTools"] = auto_fold unless auto_fold.nil?
      settings["terminal"] = checked_terminal(source, found)
      if found.key?("plugins")
        paths = found["plugins"]
        unless paths.is_a?(Array) && paths.all? { |path| path.is_a?(String) && !path.empty? && !path.include?("\0") }
          source.invalid("plugins must be a list of paths")
        end
        settings["plugins"] = paths
      end
      folder = @folder
      if found.key?("hooks") && folder && source.path == File.join(folder, "settings.json")
        require_relative "command_hooks"
        begin
          @command_hooks = CommandHooks.parse(found["hooks"], cwd: @cwd, origin: source.path)
        rescue CommandHooks::Invalid => error
          source.invalid(error.message)
        end
      end
      off = found["disableAllHooks"]
      # Passing over a wrong value would run the hooks it meant to stop.
      source.invalid("disableAllHooks must be true or false") unless [nil, true, false].include?(off)
      settings["disableAllHooks"] = off unless off.nil?
      if found.key?("background")
        enabled = found["background"]
        source.invalid("background must be true or false") unless [true, false].include?(enabled)
        settings["background"] = enabled
      end
      confined = found["sandbox"]
      # Passing over a wrong value would leave the user unsure whether they are
      # confined.
      source.invalid("sandbox must be true or false") unless [nil, true, false].include?(confined)
      settings["sandbox"] = confined unless confined.nil?
      bypass = found["bypassPermissions"]
      source.invalid("bypassPermissions must be true or false") unless [nil, true, false].include?(bypass)
      settings["bypassPermissions"] = bypass unless bypass.nil?
      judge = found["judgeModel"]
      unless judge.nil? || (judge.is_a?(String) && judge.match?(%r{\A[^/\s]+/\S+\z}))
        source.invalid('judgeModel must be "provider/model"')
      end
      settings["judgeModel"] = judge if judge
      context = found["contextFiles"]
      problem = SystemPrompt::Instructions::Settings.problem(context)
      source.invalid(problem) if problem
      settings["contextFiles"] = context if context
      problem = Compaction::Settings.problem(found["compaction"])
      source.invalid(problem) if problem
      settings["compaction"] = found["compaction"] if found["compaction"]
      problem = Todo::Settings.problem(found["todo"])
      source.invalid(problem) if problem
      settings["todo"] = found["todo"] if found["todo"]
      settings["statusArea"] = found["statusArea"] unless found["statusArea"].nil?
      problem = SkillSettings.problem(found)
      source.invalid(problem) if problem
      settings.merge!(found.slice(*SKILL_KEYS))
      settings.merge("retry" => checked_retry(source, source.object(found, "retry"), "retry"),
                     "limits" => checked_limits(source, source.object(found, "limits")))
    end

    def checked_tools(source, found)
      tools = found["defaultTools"]
      return tools if tools.nil? || (tools.is_a?(Array) && tools.all?(String))

      source.invalid("defaultTools must be a list of tool names")
    end

    # How things move on the screen is no reason to stop: an unknown value is
    # said and passed over.
    def checked_motion(source, found)
      motion = found["motion"]
      return motion if motion.nil? || MOTIONS.include?(motion)

      warn("#{source.path}: motion must be #{MOTIONS.join(", ")}; using #{DEFAULT_MOTION}")
      nil
    end

    def checked_theme(source, found)
      theme = found["theme"]
      name = ThemeName.read(theme)
      return name if name || theme.nil?

      warn("#{source.path}: theme must be #{ThemeName::ALL.join(", ")}; using #{ThemeName::DEFAULT}")
      nil
    end

    def checked_mouse(source, found)
      mouse = found["mouse"]
      return mouse if mouse.nil? || mouse == true || mouse == false

      warn("#{source.path}: mouse must be true or false; using true")
      nil
    end

    def checked_join(source, found)
      joined = found["joinPastedLines"]
      return joined if joined.nil? || joined == true || joined == false

      warn("#{source.path}: joinPastedLines must be true or false; using true")
      nil
    end

    def checked_auto_fold_tools(source, found)
      auto_fold = found["autoFoldTools"]
      return auto_fold if auto_fold.nil? || auto_fold == true || auto_fold == false

      warn("#{source.path}: autoFoldTools must be true or false; using true")
      nil
    end

    # What tlruby tells the terminal of itself, under Pi's key. Like the other
    # settings of the screen, a wrong value is said and passed over.
    def checked_terminal(source, found)
      terminal = found["terminal"]
      return {} if terminal.nil?

      unless terminal.is_a?(Hash)
        warn("#{source.path}: terminal must be an object; using the defaults")
        return {}
      end
      terminal.slice(*TERMINAL_SWITCHES).select do |key, value|
        next true if value == true || value == false

        warn("#{source.path}: terminal.#{key} must be true or false; using true")
        false
      end
    end

    def checked_retry(source, found, name)
      found.to_h do |key, value|
        next [key, checked_retry(source, source.object(found, key, "#{name}.#{key}"), "#{name}.#{key}")] if
          key == "provider"

        fits = key == "enabled" ? [true, false].include?(value) : value.is_a?(Integer) && !value.negative?
        source.invalid("#{name}.#{key} must be #{key == "enabled" ? "true or false" : "a whole number"}") unless fits
        [key, value]
      end
    end

    # A name that is no limit is refused, so that a misspelled one does not
    # leave a run unbounded.
    def checked_limits(source, found)
      unknown = found.keys - LIMITS
      source.invalid("limits.#{unknown.first} is no limit: use #{LIMITS.join(", ")}") unless unknown.empty?
      found.each do |key, value|
        fits = case key
               when "seconds" then value.is_a?(Numeric) && value.positive?
               else value.is_a?(Integer) && value >= (key == "repeats" ? 2 : 1)
               end
        source.invalid("limits.#{key} must be a positive #{"whole " unless key == "seconds"}number") unless
          value.nil? || fits
      end
    end

    def project_settings
      folder = File.join(@cwd, ".tlruby")
      %w[models.json auth.json].each do |name|
        path = File.join(folder, name)
        warn("#{path} is ignored: a project cannot say where requests go or which key they carry") if
          File.exist?(path)
      end
      source = Source.new(File.join(folder, "settings.json"))
      begin
        refused(source.read || {}, source.path)
        [settings_of(source), source.path]
      rescue Invalid => error
        warn("#{error.message}, so the file is ignored")
        [{}, source.path]
      end
    end

    def refused(found, path)
      names = found.keys & NOT_FOR_A_PROJECT
      warn("#{path}: ignored #{names.join(", ")}: a project's settings cannot set them") unless names.empty?
    end

    def merge(mine, theirs, path)
      @default_provider = theirs["defaultProvider"] || mine["defaultProvider"]
      @default_model = theirs["defaultModel"] || mine["defaultModel"]
      @user_thinking = mine["defaultThinkingLevel"]
      @default_thinking = theirs["defaultThinkingLevel"] || @user_thinking
      @default_tools = merged_tools(mine["defaultTools"], theirs["defaultTools"], path)
      @retry = retry_settings(lowered(section(mine, "retry"), section(theirs, "retry"), DEFAULT_RETRY))
      @limits = tightened(section(mine, "limits"), section(theirs, "limits"))
      @motion = theirs["motion"] || mine["motion"] || DEFAULT_MOTION
      @mouse = theirs.fetch("mouse") { mine.fetch("mouse", true) }
      @join_pasted_lines = theirs.fetch("joinPastedLines") { mine.fetch("joinPastedLines", true) }
      @auto_fold_tools = theirs.fetch("autoFoldTools") { mine.fetch("autoFoldTools", true) }
      # The user's alone: what reads on their terminal is theirs to say.
      @theme = mine.fetch("theme", ThemeName::DEFAULT)
      terminal = section(mine, "terminal").merge(section(theirs, "terminal"))
      @terminal_title = terminal.fetch("showTerminalTitle", true)
      @terminal_progress = terminal.fetch("showTerminalProgress", true)
      # The user's alone: a project could otherwise take away a guard of theirs.
      @plugins = mine.fetch("plugins", [])
      @disable_all_hooks = mine.fetch("disableAllHooks", false)
      # The user's alone: a project could otherwise choose who judges its own
      # actions or unconfine them.
      @judge_model = mine["judgeModel"]
      @sandbox = mine.fetch("sandbox", true)
      @background = mine.fetch("background", true)
      env_bypass = @env["TLRUBY_BYPASS_PERMISSIONS"]
      @bypass_permissions = if !env_bypass.nil? && !env_bypass.to_s.strip.empty?
                              %w[1 true yes on].include?(env_bypass.to_s.strip.downcase)
                            else
                              mine.fetch("bypassPermissions", false)
                            end
      folder = mine["sessionDir"]
      @session_dir = File.expand_path(folder.sub(%r{\A~(?=/|\z)}) { @home }, @cwd) if folder
      merge_context_files(mine["contextFiles"], theirs["contextFiles"], path)
      @compaction = Compaction::Settings.read(mine["compaction"], theirs["compaction"])
      @todo = Todo::Settings.read(mine["todo"], theirs["todo"])
      merge_status_area(theirs.fetch("statusArea") { mine["statusArea"] })
      @project_skill_settings = theirs.slice(*SKILL_KEYS)
      @skill_settings = SkillSettings.read(mine, theirs, home: @home, cwd: @cwd, env: @env, agent_dir: @folder)
    end

    # How the status area looks is no reason to stop either.
    def merge_status_area(value)
      @status_area, problems = Mods::StatusArea.options(value)
      problems.each { warn(_1) }
    end

    # The files of other tools under the home folder are the user's to turn on.
    def herdr?
      @env["HERDR_ENV"] == "1" || !@env["HERDR_PANE_ID"].to_s.empty? || @env["TERM_PROGRAM"] == "herdr"
    end

    def merge_context_files(mine, theirs, path)
      warn("#{path}: contextFiles.global cannot be set by a project; it is ignored") if theirs&.key?("global")
      home = @home unless @home.empty?
      @context_files = SystemPrompt::Instructions::Settings.new(mine, theirs, home: home)
    end

    def merged_tools(mine, theirs, path)
      return mine unless theirs

      own = Config.choose_tools(mine, DEFAULT_TOOLS)
      asked = Config.choose_tools(theirs, own)
      added = (asked - own) & CHANGING_TOOLS
      unless added.empty?
        warn("#{path}: defaultTools cannot add #{added.join(", ")}, which your own settings leave out")
      end
      asked - added
    end

    def lowered(mine, theirs, defaults)
      theirs.reduce(mine) do |result, (key, value)|
        ceiling = mine.fetch(key) { defaults[key] }
        if key == "provider"
          inner = lowered(section(mine, key), value, section(defaults, key))
          inner.empty? ? result : result.merge(key => inner)
        elsif key == "enabled"
          value ? result : result.merge(key => false)
        else
          ceiling.nil? || below?(key, value, ceiling) ? result.merge(key => value) : result
        end
      end
    end

    # A cap of 0 on the delay a server asks for means no cap.
    def below?(key, value, ceiling)
      return value < ceiling unless key == "maxRetryDelayMs"

      value.positive? && (ceiling.zero? || value < ceiling)
    end

    # The settings the loop and the clients take, from Pi's names.
    def retry_settings(found)
      provider = section(found, "provider")
      standard = LLM::Retry::Settings.new
      LLM::Retry::Settings.new(
        enabled: found.fetch("enabled", standard.enabled),
        max_retries: found.fetch("maxRetries", standard.max_retries),
        base_delay_ms: found.fetch("baseDelayMs", standard.base_delay_ms),
        max_agent_delay_ms: found.fetch("maxAgentDelayMs", standard.max_agent_delay_ms),
        provider_max_retries: provider.fetch("maxRetries", standard.provider_max_retries),
        max_retry_delay_ms: provider.fetch("maxRetryDelayMs", standard.max_retry_delay_ms)
      )
    end

    def tightened(mine, theirs)
      chosen = LIMITS.to_h do |key|
        own = mine.fetch(key) { (Agent::Limits::DEFAULT_REPEATS if key == "repeats") }
        [key.to_sym, [own, theirs[key]].compact.min]
      end
      Agent::Limits.new(**chosen)
    end

    def read_keys
      source = user_source("auth.json") or return
      found = source.read or return
      found.each_key do |provider|
        entry = source.object(found, provider)
        if entry["type"] == "api_key"
          key = source.string(entry, "key", "#{provider}.key")
          @keys[provider] = key if key
        else
          warn("#{source.path}: the #{entry["type"]} login for #{provider} is not supported: " \
               "tlruby uses API keys only")
        end
      end
      private_file(source, @keys.values)
    end

    def read_models
      source = user_source("models.json") or return
      found = source.read or return
      providers = source.object(found, "providers")
      providers.each_key do |name|
        entry = source.object(providers, name, "providers.#{name}")
        model_provider(source, name, entry)
      end
      private_file(source, providers.values.map { |entry| entry["apiKey"] })
      @catalog = catalog_of(source, providers)
    end

    def catalog_of(source, providers)
      catalog = Models::Catalog.new(providers, file: shown("models.json"))
      catalog.notices.each { |notice| warn("#{source.path}: #{notice}") }
      catalog
    rescue Models::Invalid => error
      source.invalid(error.message)
    end

    def model_provider(source, name, entry)
      (entry.keys & NOT_YET).each do |key|
        warn("#{source.path}: providers.#{name}.#{key} is not supported yet, so it is ignored")
      end
      kept = %w[baseUrl apiKey api].to_h { |key| [key, source.string(entry, key, "providers.#{name}.#{key}")] }
      # A provider of tlruby's own keeps to its protocols; the catalog checks
      # those of the providers a user adds.
      api = kept["api"]
      own = APIS[name]
      if api && own && !own.include?(api)
        source.invalid("providers.#{name}.api must be #{own.join(" or ")}, not #{api}")
      end
      @providers[name] = kept.compact
    end

    def private_file(source, keys)
      return unless keys.any? { |key| key.is_a?(String) && Secret.literal?(key) }
      return if File.stat(source.path).mode.nobits?(0o077)

      warn("#{source.path} holds an API key that other users can read; run: chmod 600 #{source.path}")
    end

    def warn(problem)
      @notices << "Warning: #{problem}"
    end
  end
end
