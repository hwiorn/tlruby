# frozen_string_literal: true

# The store, its file format and which folders need an answer are adapted from
# Pi (packages/coding-agent/src/core/trust-manager.ts and project-trust.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require "fileutils"
require "json"
require "securerandom"
require_relative "resource_files"
require_relative "skill_settings"

module TLRuby
  # Whether the user trusts a folder's own skills and prompt templates. The
  # answers are in the user's folder only, by the folder's real path, so nothing
  # a project holds can give one. A folder takes the answer of the nearest folder
  # above it that has one.
  class ProjectTrust
    LOCK_TRIES = 50
    LOCK_PAUSE = 0.02
    # What a trusted folder's project may give.
    KINDS = %i[skills templates].freeze

    # The trust file cannot be read or is not what it should be.
    class Unreadable < StandardError
    end

    class Unwritable < StandardError
    end

    class Answer
      # @dynamic notices
      attr_reader :notices

      def initialize(trusted, notices = [])
        @trusted = trusted
        @notices = notices
      end

      def trusted? = @trusted
    end

    # @dynamic path
    attr_reader :path

    # +user+ is whose folders may be used besides root's, and +agent_dir+ is
    # tlruby's folder of the user's, where the answers are kept.
    def initialize(home:, agent_dir:, user: Process.euid)
      @user = user
      @home = ResourceFiles.home(home)
      @path = ResourceFiles.user_folder(agent_dir, "trust.json")
    end

    # Whether +cwd+ holds anything of the +kinds+ that is loaded only from a
    # trusted folder.
    def required?(cwd, skills: SkillSettings.new, kinds: KINDS) = !used_folders(cwd, skills, kinds).empty?

    # true or false as saved for +cwd+, or nil when nothing was said.
    def decision(cwd)
      file = @path
      return unless file

      saved = read(file)
      folder = canonical(cwd)
      loop do
        answer = saved[folder]
        return answer unless answer.nil?
        return if folder == File.dirname(folder)

        folder = File.dirname(folder)
      end
    end

    # Saves +value+ for +cwd+; nil forgets what was said for it.
    def save(cwd, value)
      file = @path
      raise Unwritable, "there is no home folder to keep it in" unless file

      begin
        folder = File.dirname(file)
        FileUtils.mkdir_p(folder, mode: 0o700)
        File.chmod(0o700, folder)
        locked(file) do
          saved = read(file)
          value.nil? ? saved.delete(canonical(cwd)) : saved[canonical(cwd)] = value
          replace(file, saved)
        end
      rescue SystemCallError, EncodingError, JSON::GeneratorError => error
        raise Unwritable, "#{ResourceFiles.clean(file)}: cannot be written (#{error.class})"
      end
    end

    # What to do in +cwd+. The block asks the user: it is given the folder and
    # the folders that would be used, some of which may be above it, all fit to
    # show, and returns true, false, or nil for no answer. Without a block there
    # is no way to ask, and nothing new is trusted.
    def resolve(cwd, skills: SkillSettings.new)
      used = used_folders(cwd, skills)
      saved = decision(cwd)
      return Answer.new(saved != false) if used.empty?
      return Answer.new(saved) unless saved.nil?

      folder = ResourceFiles.clean(canonical(cwd))
      unless block_given?
        return Answer.new(false, ["Project skills and prompt templates in #{folder} are not used: " \
                                  "this folder is not trusted and there is no way to ask here."])
      end

      answer = yield(folder, used.map { |path| ResourceFiles.clean(path) })
      answer.nil? ? Answer.new(false) : remember(cwd, answer)
    rescue Unreadable => error
      Answer.new(false, ["Warning: #{error.message}. Project skills and prompt templates are not used."])
    end

    private

    # The folders of +cwd+'s project that are there and would be loaded from,
    # and what its settings list as skills, of the +kinds+ asked about.
    def used_folders(cwd, settings, kinds = KINDS)
      folders = [] #: Array[String]
      listed = [] #: Array[String]
      if kinds.include?(:skills)
        found = ResourceFiles.project_skill_folders(cwd, @home, user: @user, claude: settings.claude_folder)
        folders.concat(found.map(&:first))
        listed = settings.project_paths
      end
      folders << ResourceFiles.project_prompt_folder(cwd) if kinds.include?(:templates)
      folders.select { |folder| File.directory?(folder) } + listed.select { |path| File.exist?(path) }
    end

    def remember(cwd, value)
      save(cwd, value)
      Answer.new(value)
    rescue Unreadable, Unwritable => error
      Answer.new(value, ["Warning: the answer could not be saved and applies this time only (#{error.message})."])
    end

    # The message never quotes the content.
    def read(file)
      unless File.stat(file).file?
        raise Unreadable, "#{ResourceFiles.clean(file)}: cannot be read (not a regular file)"
      end

      parse(file, File.binread(file).force_encoding(Encoding::UTF_8))
    rescue Errno::ENOENT, Errno::ENOTDIR
      {}
    rescue SystemCallError => error
      raise Unreadable, "#{ResourceFiles.clean(file)}: cannot be read (#{error.class})"
    end

    def parse(file, text)
      raise Unreadable, "#{ResourceFiles.clean(file)}: not valid UTF-8" unless text.valid_encoding?

      # untyped: the file may hold any JSON value until it is checked here.
      found = JSON.parse(text.delete_prefix("\uFEFF")) #: untyped
      return found if found.is_a?(Hash) && found.each_value.all? { |value| [true, false, nil].include?(value) }

      raise Unreadable, "#{ResourceFiles.clean(file)}: must be a JSON object of folders with true, false or null"
    rescue JSON::ParserError
      raise Unreadable, "#{ResourceFiles.clean(file)}: not valid JSON"
    end

    def locked(file)
      File.open("#{file}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        tries = LOCK_TRIES
        until lock.flock(File::LOCK_EX | File::LOCK_NB)
          tries -= 1
          raise Unwritable, "#{ResourceFiles.clean(file)}: another process holds its lock" if tries.zero?

          sleep(LOCK_PAUSE)
        end
        yield
      end
    end

    # The whole file is put in place at once, readable by the user alone.
    def replace(file, data)
      staged = "#{file}.#{SecureRandom.hex(8)}.tmp"
      begin
        File.open(staged, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |out|
          out.write("#{JSON.pretty_generate(data.sort.to_h)}\n")
          out.fsync
        end
        File.rename(staged, file)
      ensure
        FileUtils.rm_f(staged)
      end
    end

    def canonical(cwd) = ResourceFiles.real(cwd)
  end
end
