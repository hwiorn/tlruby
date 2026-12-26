# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "time"
require_relative "settings_edit"
require_relative "skills"

module TLRuby
  # What /skills shows and does, apart from its drawing: the skills and what was
  # left out of them, their states in the user's settings, and deleting one of
  # tlruby's own into the trash. Only the user's keys reach this; no tool of the
  # model does.
  class SkillManager
    ORIGINS = Skills::ORIGINS
    KEY = SkillSettings::OVERRIDES
    # Written beside what was moved to the trash.
    NOTE = "from.json"
    CHANGED = "Skills changed: the model gets the new list with the next message, " \
              "and the prompt cache is made anew once."

    # What was asked for is not done; the message says why.
    class Refused < StandardError
    end

    # A row: a skill, or what was left out of them.
    class Entry
      # @dynamic name, origin, path, reason, skill
      attr_reader :name, :origin, :path, :reason, :skill

      def initialize(name:, origin:, path:, reason: nil, skill: nil)
        @name = name
        @origin = origin
        @path = path
        @reason = reason
        @skill = skill
      end
    end

    # What a confirmed delete would move, as it was when the user was asked.
    class Removal
      # @dynamic entry, target, root, identity, tracked
      attr_reader :entry, :target, :root, :identity, :tracked

      def initialize(entry:, target:, root:, identity:, tracked:)
        @entry = entry
        @target = target
        @root = root
        @identity = identity
        @tracked = tracked
      end
    end

    # @dynamic skills, settings
    attr_reader :skills, :settings

    # +project_settings+ is the project's settings.json as it counts, and
    # +taken+ says whether a name is that of a command that is not a skill's.
    # +agent_dir+ is tlruby's folder of the user's: their settings, their skills
    # and the trash. +builtin+ is as Skills.load takes it.
    def initialize(home:, cwd:, trusted:, env:, agent_dir:, project_settings: nil, taken: ->(_) { false },
                   builtin: nil, rename: ->(from, to) { File.rename(from, to) }, clock: -> { Time.now })
      @home = home
      @cwd = cwd
      @trusted = trusted
      @env = env
      none = {} #: Hash[untyped, untyped] # untyped: what a settings file holds
      @project_settings = project_settings || none
      @taken = taken
      @builtin = builtin
      @agent_dir = agent_dir
      @rename = rename
      @clock = clock
      @user_settings = none
      reload
      # What the model has been told when this was opened.
      @given = @skills.prompt
    end

    # Reads the settings and every skill again.
    def reload
      read_settings
      @skills = Skills.load(home: @home, cwd: @cwd, trusted: @trusted, agent_dir: @agent_dir, settings: @settings,
                            builtin: @builtin)
      broken = @broken
      @skills.leave(broken, :listed) if broken
    end

    def settings_path = File.join(@agent_dir, "settings.json")

    def trash = File.join(@agent_dir, "trash")

    def entries
      found = @skills.skills.map do |skill|
        Entry.new(name: skill.name, origin: skill.origin, path: skill.path, skill: skill)
      end
      left = @skills.left_out.map do |one|
        Entry.new(name: one.name, origin: one.origin, path: one.path, reason: one.reason)
      end
      (found + left).sort_by { |one| [ORIGINS.index(one.origin).to_i, one.name, one.skill ? 0 : 1, one.path] }
    end

    def chars(entry)
      skill = entry.skill
      skill ? @skills.chars(skill) : 0
    end

    # Whether "/name" is another command's.
    def shadowed?(entry) = entry.skill && @taken.call(entry.name) ? true : false

    # A path, or a message that names paths, with the home folder as "~".
    def short(text) = text.gsub(%r{(?<=\A| )#{Regexp.escape(@home)}/}, "~/")

    # Gives the skill the next state and notes it in the user's settings. Where
    # the project restricts it, the states go round from that one on.
    def cycle(entry)
      skill = entry.skill
      raise Refused, "#{entry.name} is left out, so it has no state" unless skill

      states = SkillSettings::STATES
      floor = @settings.project_state(skill.name)
      raise Refused, "#{skill.name} is off: the project's settings keep it so" if floor == SkillSettings::OFF

      default = skill.hidden? ? SkillSettings::USER_ONLY : SkillSettings::ON
      following = skill.state == SkillSettings::OFF ? floor : states.fetch(states.index(skill.state).to_i + 1)
      # Coming round to the project's limit leaves nothing of the user's own.
      back = following == floor && states.index(floor).to_i > states.index(default).to_i
      SettingsEdit.set(settings_path, KEY, skill.name, back ? default : following)
      read_settings
      @skills.restate(@settings)
    rescue SettingsEdit::Failed => error
      raise Refused, "#{short(settings_path)}: #{error.message}"
    end

    # What a delete of +entry+ would move; raises Refused when it may not.
    def removal(entry)
      path = entry.path
      unless path.end_with?(".md") && File.file?(path)
        raise Refused, "#{entry.name} is not a skill file that can be removed"
      end

      root = roots.find { |folder| under?(path, folder) }
      unless root
        raise Refused, "#{entry.name} is not deleted here: only skills in tlruby's own folders are. " \
                       "Space switches it off."
      end

      alone = File.basename(path) != Skills::FILE || File.dirname(path) == root
      target = alone ? path : File.dirname(path)
      check(entry.name, target, root)
      Removal.new(entry: entry, target: target, root: root, identity: identity(target), tracked: tracked?(target))
    rescue SystemCallError => error
      raise Refused, "#{entry.name} cannot be removed (#{error.class})"
    end

    # Moves it to the trash, after looking once more that it is what the user
    # was asked about, and says where it went.
    def delete(removal)
      name = removal.entry.name
      target = removal.target
      unless File.exist?(target) && identity(target) == removal.identity
        raise Refused, "#{name} has changed since you were asked: nothing was moved"
      end

      check(name, target, removal.root)
      folder = trash_folder(name)
      kept = File.join(folder, File.basename(target))
      begin
        note = { "from" => target, "deleted" => @clock.call.iso8601 }
        File.write(File.join(folder, NOTE), "#{JSON.pretty_generate(note)}\n")
        move(target, kept)
      rescue SystemCallError, Refused
        FileUtils.remove_entry(folder, true) unless File.exist?(kept) || File.symlink?(kept)
        raise
      end
      reload
      "Moved to #{short(folder)}; #{NOTE} there says where it came from."
    rescue SystemCallError => error
      raise Refused, "#{removal.entry.name} could not be moved (#{error.class})"
    end

    # The lines of the skill's file, as far as anyone reads. A note can be about
    # any file, settings.json with its keys among them; only markdown is shown.
    def text(entry)
      return ["(not a skill file)"] unless entry.path.end_with?(".md") && File.file?(entry.path)

      File.binread(entry.path, 200_000).to_s.force_encoding(Encoding::UTF_8).scrub.lines(chomp: true)
    rescue SystemCallError => error
      ["(cannot be read: #{error.class})"]
    end

    def changed? = @skills.prompt != @given

    def notice = (CHANGED if changed?)

    private

    # A settings file that cannot be used leaves the settings as they were.
    def read_settings
      found = JSON.parse(File.file?(settings_path) ? File.read(settings_path, encoding: Encoding::UTF_8) : "{}")
      problem = found.is_a?(Hash) ? SkillSettings.problem(found) : "must hold a JSON object"
      @broken = problem && ResourceFiles::Note.new(settings_path, problem)
      @user_settings = found unless problem
    rescue JSON::ParserError, EncodingError, SystemCallError
      @broken = ResourceFiles::Note.new(settings_path, "cannot be read, so its skill settings do not count")
    ensure
      @settings = SkillSettings.read(@user_settings, @project_settings, home: @home, cwd: @cwd, env: @env,
                                                                        agent_dir: @agent_dir)
    end

    # The folders whose skills are tlruby's to delete.
    def roots
      found = [File.join(@agent_dir, "skills")]
      home = ResourceFiles.home(@home)
      if home
        found << File.join(home, ".tlruby", "agent", "skills")
        profiles = File.join(home, ".tlruby", "profiles")
        Dir.glob("*/skills", base: profiles).each { |name| found << File.join(profiles, name) }
      end
      found << File.join(ResourceFiles.real(@cwd), ".tlruby", "skills") if @trusted
      found.uniq
    end

    # The real paths of the folders that other tools use, or that were only
    # listed: nothing in them is deleted.
    def shared
      claude = @settings.claude_folder
      project = ResourceFiles.project_skill_folders(@cwd, @home, claude: claude)
      others = project.reject { |_, markdown| markdown == :top }.map(&:first)
      home = ResourceFiles.home(@home)
      others.push(File.join(home, ".claude", "skills"), File.join(home, ".agents", "skills")) if home
      others << claude if claude
      own = roots
      listed = @settings.user_paths + @settings.project_paths
      others.concat(listed.reject { |path| own.any? { |root| path == root || under?(path, root) } })
      others.map { |folder| ResourceFiles.real(folder) }
    end

    def under?(path, folder) = path.start_with?("#{folder}/")

    # Every link on the way to +target+ is followed; +target+ itself is not, as
    # a link is moved as a link.
    def check(name, target, root)
      real_root = File.realpath(root)
      parent = File.realpath(File.dirname(target))
      unless parent == real_root || under?(parent, real_root)
        raise Refused, "#{name} is reached through a link that leads out of its skill folder: " \
                       "nothing is deleted. Space switches it off."
      end

      project = ResourceFiles.real(@cwd)
      if root == File.join(project, ".tlruby", "skills") && !under?(real_root, project)
        raise Refused, "#{name} is reached through a link that leads out of the project: " \
                       "nothing is deleted. Space switches it off."
      end

      real = File.join(parent, File.basename(target))
      if shared.any? { |folder| real == folder || under?(real, folder) }
        raise Refused, "#{name} is in a folder that other tools use: nothing is deleted. Space switches it off."
      end
      raise Refused, "#{name} cannot be removed: no permission" unless File.writable?(parent)
    end

    def identity(target)
      stat = File.lstat(target)
      [stat.dev, stat.ino, stat.ftype, File.realpath(File.dirname(target))]
    end

    # git runs no program of the repository's choosing for this question.
    def tracked?(target)
      # A nil value unsets the variable, which the library's signature leaves out.
      environment = ENV.keys.grep(/\AGIT_/).to_h { |name| [name, nil] } #: untyped # untyped: see above
      output, _, status = Open3.capture3(environment, "git", "-c", "core.fsmonitor=false", "--literal-pathspecs",
                                         "-C", File.dirname(target), "ls-files", "--", File.basename(target))
      status.success? == true && !output.empty?
    rescue SystemCallError
      false
    end

    # A folder of its own for each delete: <time>-<name>, with a number when
    # that is there.
    def trash_folder(name)
      stamp = "#{@clock.call.strftime("%Y%m%d-%H%M%S")}-#{name.gsub(/[^\p{Alnum}._-]+/, "-")[0, 60]}"
      FileUtils.mkdir_p(trash, mode: 0o700)
      folder = File.join(trash, stamp)
      number = 1
      begin
        Dir.mkdir(folder, 0o700)
      rescue Errno::EEXIST
        number += 1
        folder = File.join(trash, "#{stamp}-#{number}")
        retry
      end
      folder
    end

    # Across file systems: copied, compared, and only then removed.
    def move(from, to)
      @rename.call(from, to)
    rescue Errno::EXDEV
      begin
        copy(from, to)
        raise Refused, "the copy in the trash differs: nothing was removed" unless same?(from, to)
      rescue SystemCallError, Refused
        FileUtils.remove_entry(to, true)
        raise
      end
      begin
        FileUtils.remove_entry(from)
      rescue SystemCallError => error
        raise Refused, "#{short(from)} is copied to the trash but could not be removed (#{error.class})"
      end
    end

    # A link is made again as a link; what it leads to is not read.
    def copy(from, to)
      stat = File.lstat(from)
      if stat.symlink?
        File.symlink(File.readlink(from), to)
      elsif stat.directory?
        Dir.mkdir(to, 0o700)
        Dir.each_child(from) { |name| copy(File.join(from, name), File.join(to, name)) }
        File.chmod(stat.mode & 0o7777, to)
      elsif stat.file?
        File.open(to, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| IO.copy_stream(from, file) }
        File.chmod(stat.mode & 0o7777, to)
      else
        raise Refused, "#{short(from)} is neither a file, a folder nor a link: nothing was removed"
      end
    end

    def same?(one, other)
      first = File.lstat(one)
      return false unless first.ftype == File.lstat(other).ftype

      case first.ftype
      when "link" then File.readlink(one) == File.readlink(other)
      when "directory"
        names = Dir.children(one).sort
        names == Dir.children(other).sort &&
          names.all? { |name| same?(File.join(one, name), File.join(other, name)) }
      else FileUtils.compare_file(one, other)
      end
    end
  end
end
