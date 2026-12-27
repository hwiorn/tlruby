# frozen_string_literal: true

require "digest/sha2"
require "json"
require "securerandom"
require_relative "../file_lock"
require_relative "../key_mask"
require_relative "errors"

module TLRuby
  module MCP
    # One record per server in the active profile. The binding, not the raw
    # URL or headers, is stored alongside the grant. Do not keep the token in
    # the transport: every call must see a logout in another process.
    class Credentials
      MAX_BYTES = 1_048_576
      MAX_TOKEN = 4096
      BEARER = %r{\A[A-Za-z0-9._~+/-]+=*\z}

      def initialize(name:, folder:, definition:, project: nil)
        @path = File.join(folder, "mcp-auth.json")
        @name = name
        # A trusted workspace may sign in separately. Its key cannot collide
        # with a profile server name, nor does it reveal the project path.
        @key = project ? "project:#{Digest::SHA256.hexdigest(File.realpath(project))}:#{name}" : name
        binding = [File.expand_path(folder), @key, *definition.values_at("url", "headers", "oauth", "clientId")]
        @scope = Digest::SHA256.hexdigest(JSON.generate(binding))
      rescue SystemCallError, ArgumentError
        raise Failure, "Cannot resolve the MCP credential scope.", cause: nil
      end

      def token
        record = read[@key]
        return unless record && record["resource"] == @scope

        expiry = record["expires_at"]
        if expiry.is_a?(Integer) && expiry <= Time.now.to_i
          raise LoginRequired, "Run tlruby mcp login #{@name} to log in again."
        end

        value = record.fetch("access_token").to_s
        KeyMask::SHARED.add(value)
        value
      end

      # Take this before starting a browser. Never hold the file lock while
      # the person decides, nor revive a grant another command has removed.
      def revision = digest(read[@key])

      def save(token, expires_at:, expected:)
        raise Failure, "Invalid OAuth bearer token." unless valid?(token)

        update do |saved|
          raise Failure, "Login changed during authorization. Try again." unless digest(saved[@key]) == expected

          saved[@key] = { "resource" => @scope, "access_token" => token, "expires_at" => expires_at }
        end
      end

      # An empty slot would look just like the start of a first login still
      # in flight. Keep a fresh, non-secret version in place of the token.
      def logout = update { |saved| saved[@key] = { "revoked" => SecureRandom.hex(16) } }

      private

      def digest(record) = (Digest::SHA256.hexdigest(JSON.generate(record)) if record)

      def valid?(value) = value.bytesize <= MAX_TOKEN && BEARER.match?(value)

      def read
        raise Failure, "MCP credentials require an unlinked profile." if File.symlink?(File.dirname(@path))

        File.open(@path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          stat = file.stat
          unless stat.file? && stat.owned? && stat.nlink == 1 && (stat.mode & 0o077).zero?
            raise Failure, "MCP credentials must be a private, owner-only file."
          end

          bytes = file.read(MAX_BYTES + 1).to_s
          raise Failure, "MCP credentials file is too large." if bytes.bytesize > MAX_BYTES

          parse(bytes)
        end
      rescue Errno::ENOENT
        {}
      rescue SystemCallError, IOError
        raise Failure, "Cannot read private MCP credentials.", cause: nil
      end

      def parse(bytes)
        # The private file can contain arbitrary JSON until checked here.
        saved = JSON.parse(bytes, allow_duplicate_key: false) #: untyped
        invalid = "Invalid MCP credentials file."
        raise Failure, invalid unless saved.is_a?(Hash)

        saved.each_value do |record|
          raise Failure, invalid unless record.is_a?(Hash)
          next if record.keys == ["revoked"] && record["revoked"].is_a?(String) && record["revoked"].match?(/\A\h{32}\z/)
          raise Failure, invalid unless record.keys.sort == %w[access_token expires_at resource]

          value, expiry, scope = record.values_at("access_token", "expires_at", "resource")
          unless value.is_a?(String) && valid?(value) && (expiry.nil? || expiry.is_a?(Integer)) &&
                 scope.is_a?(String) && scope.match?(/\A\h{64}\z/)
            raise Failure, invalid
          end
        end
        saved
      rescue JSON::ParserError, EncodingError
        raise Failure, "Invalid MCP credentials file.", cause: nil
      end

      def update
        folder = File.lstat(File.dirname(@path))
        unless folder.directory? && folder.owned? && !File.symlink?(@path) && !File.symlink?("#{@path}.lock")
          raise Failure, "MCP credentials require a private profile without links."
        end

        FileLock.hold(@path) do
          saved = read
          yield saved
          replace("#{JSON.generate(saved)}\n")
        end
      rescue FileLock::Busy
        raise Failure, "MCP credentials are locked by another process."
      rescue SystemCallError, IOError, JSON::GeneratorError
        raise Failure, "Cannot write private MCP credentials.", cause: nil
      end

      def replace(bytes)
        raise Failure, "MCP credentials file is too large." if bytes.bytesize > MAX_BYTES

        staged = "#{@path}.#{SecureRandom.hex(12)}.tmp"
        created = false
        begin
          File.open(staged, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
            created = true
            file.chmod(0o600)
            file.write(bytes)
            file.fsync
          end
          File.rename(staged, @path)
        ensure
          File.unlink(staged) if created && File.exist?(staged)
        end
      end
    end
  end
end
