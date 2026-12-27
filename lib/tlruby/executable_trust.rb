# frozen_string_literal: true

require "digest"
require_relative "project_trust"
require_relative "profile"

module TLRuby
  # One current fingerprint per profile, exact project, executable kind and name.
  # A lookup with no question owner is read-only, even for a new fingerprint.
  class ExecutableTrust
    Scope = Data.define(:root, :kind, :identity, :digest)
    class Invalid < StandardError; end

    def initialize(home:, agent_dir:)
      @folder = Profile.expand(agent_dir, home, Dir.pwd) if agent_dir && !agent_dir.empty?
    end

    def resolve(cwd, kind:, identity:, digest:)
      folder = @folder
      return ProjectTrust::Answer.new(false) unless folder

      root = File.realpath(cwd)
      raise Invalid if identity.empty? || digest.empty? || !File.directory?(root)

      scope = Scope.new(root.freeze, kind, identity.dup.freeze, digest.dup.freeze)
      key = Digest::SHA256.hexdigest(JSON.generate([folder, root, kind, identity]))
      stamp = Digest::SHA256.hexdigest(digest)
      file = File.join(folder, "executable-trust.json")
      prior = read(file)[key]
      return ProjectTrust::Answer.new(true) if prior == stamp
      return ProjectTrust::Answer.new(false) unless block_given? && yield(scope) == true

      ProjectTrust::Answer.new(save(file, key, stamp, prior))
    rescue Invalid, FileLock::Busy, SystemCallError, EncodingError, JSON::JSONError, ArgumentError
      ProjectTrust::Answer.new(false, ["Executable trust is unavailable; no project code was approved."])
    end

    private

    def read(file)
      return {} unless File.exist?(file) || File.symlink?(file)

      raise Invalid unless File.realpath(file) == file
      data = File.open(file, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |io|
        stat = io.stat
        raise Invalid unless stat.file? && stat.owned? && stat.nlink == 1 && (stat.mode & 0o077).zero?

        bytes = io.read(1_048_577).to_s
        raise Invalid if bytes.bytesize > 1_048_576

        JSON.parse(bytes, allow_duplicate_key: false)
      end
      raise Invalid unless data.is_a?(Hash) && data.all? do |name, value|
        value.is_a?(String) && name.match?(/\A[0-9a-f]{64}\z/) && value.match?(/\A[0-9a-f]{64}\z/)
      end

      data
    end

    def save(file, key, stamp, prior)
      folder = File.dirname(file)
      FileUtils.mkdir_p(folder, mode: 0o700)
      raise Invalid unless File.realpath(folder) == folder && File.owned?(folder)
      raise Invalid if File.symlink?("#{file}.lock")

      FileLock.hold(file) do
        saved = read(file)
        next false unless saved[key] == prior || saved[key] == stamp

        saved[key] = stamp
        temp = "#{file}.#{SecureRandom.hex(12)}"
        begin
          bytes = JSON.generate(saved)
          raise Invalid if bytes.bytesize > 1_048_576

          File.open(temp, File::CREAT | File::EXCL | File::WRONLY, 0o600) do |out|
            out.write(bytes)
            out.flush
            out.fsync
          end
          File.rename(temp, file)
          true
        ensure
          File.unlink(temp) if File.exist?(temp)
        end
      end
    end
  end
end
