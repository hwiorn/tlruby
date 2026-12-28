# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "securerandom"
require_relative "../file_lock"
require_relative "../key_mask"
require_relative "../llm/message"
require_relative "bash"

module TLRuby
  module Tools
    # Decides whether a call of the model may run: the permanent denials first,
    # then what is plainly safe, then what the user has allowed, then the judge,
    # and last the user. Nothing to ask with refuses.
    class Policy
      # +path+ is what the call writes, +real+ where that leads; +fresh+ says
      # the call passed only because nothing stood there. +launch+ is what a
      # command was to start when it was permitted.
      Permit = Data.define(:path, :real, :identity, :fresh, :launch)

      # The call a tool is running, which Policy#outside is asked about.
      Running = Data.define(:policy, :call, :signal)

      class Unsaved < StandardError
      end

      READ_ONLY = %w[ask find grep ls read todo].freeze
      WRITERS = %w[edit write].freeze
      # Commands that change nothing, in safe single-command forms without shell
      # chaining, redirection, or command substitution.
      PLAIN_COMMAND = %r{\A(?:pwd|true|whoami|date|uname(?: -[a-zA-Z]+)*|ls(?: [A-Za-z0-9_.,:@/+=-]+)*|echo(?: [A-Za-z0-9_.,:@/+=-]+)*|(?:cat|head|tail|wc|stat|file|which)(?: [A-Za-z0-9_.,:@/+=-]+)+|git (?:status|log|diff|branch|rev-parse|show)(?: [A-Za-z0-9_.,:@/+=^~-]+)*)\z}
      MCP_FILES = %w[mcp.json mcp-auth.json].flat_map { |name| [name, "#{name}.lock"] }.freeze
      OWN_FILES = (%w[settings.json permissions.json auth.json models.json trust.json executable-trust.json]
                   .flat_map { |name| [name, "#{name}.lock"] } + MCP_FILES).freeze
      GRANTS = "permissions.json"
      LINKS = 40

      FORBIDDEN = "Refused: the model may not change TLRuby's own settings, permissions or credentials."
      UNASKED = "Not run: this needs permission, and there is no screen to ask on."
      UNCONFINED = "Not run: the sandbox is unavailable, so this command would run unrestricted, " \
                   "and there is no screen to ask on."
      DENIED = "Not run: permission was refused."
      ABORTED = "Operation aborted"
      UNREADABLE = "Not run: the shell or the work folder cannot be read."
      CHANGED = "Not run: the file changed after permission was given. Read it again before continuing."
      # Where the running call is kept, for each fiber.
      RUNNING = :tlruby_running_call

      # @dynamic judge, sandbox
      attr_reader :judge, :sandbox

      def bypass? = @bypass

      def bypass=(value)
        @bypass = !!value
      end

      # +folder+ is the user's agent folder. A nil +sandbox+ means the user
      # turned isolation off. +confirm+ answers :once, :session, :always or
      # :deny for a reason, the final call and whether only once is offered.
      def initialize(cwd:, folder:, session_id:, judge: nil, sandbox: nil, confirm: nil, bypass: nil)
        @cwd = cwd
        @folder = folder
        @session_id = session_id
        @judge = judge
        @sandbox = sandbox
        @confirm = confirm
        @bypass = if bypass.nil?
                    env_val = ENV["OMNIA_TLRUBY_BYPASS_PERMISSIONS"] || ENV["TLRUBY_BYPASS_PERMISSIONS"]
                    %w[1 true yes on].include?(env_val.to_s.strip.downcase)
                  else
                    !!bypass
                  end
        @session_grants = {} #: Hash[[String, String], bool]
        @asking = Thread::Mutex.new
      end

      # The permit for +call+, which writes +path+, or the text that refuses it.
      # A cancelled +signal+ neither asks nor saves.
      def permit(call, path, signal: nil)
        real = real_of(path)
        return FORBIDDEN if real && own?(real)

        permit = Permit.new(path: path, real: real, identity: identity_of(real), fresh: false, launch: nil)
        return permit if READ_ONLY.include?(call.name)

        isolated = isolated?(call)
        return permit.with(fresh: true) if real && call.name == "write" && new_project_file?(path.to_s, real)
        return permit if isolated && plain_command?(call)

        @asking.synchronize do
          launch = launch_of(call)
          return permit.with(launch: launch) if @bypass

          decide(call, real, signal, once_only: !isolated) || permit.with(launch: launch)
        end
      end

      # Whether +path+ is one the model may never write, whoever says otherwise.
      def forbidden?(path)
        real = real_of(path)
        !real.nil? && own?(real)
      end

      # Whether what was permitted is still what would be run or written.
      def holds?(permit)
        launch = permit.launch
        return false if launch && launch != Bash.launch(launch.argv.fetch(2), @cwd)

        real = real_of(permit.path) or return true
        real == permit.real && !own?(real) && !(permit.fresh && File.exist?(real)) &&
          identity_of(real) == permit.identity
      rescue SystemCallError
        false
      end

      # Runs the block as +call+, the only one #outside then answers for.
      def with_call(call, signal)
        # @type var before: Running?
        before = Thread.current[RUNNING]
        Thread.current[RUNNING] = Running.new(policy: self, call: call, signal: signal)
        yield
      ensure
        Thread.current[RUNNING] = before
      end

      # One leave for the running call, which is +command+, to run again outside
      # the sandbox. Nothing is kept of the answer.
      def outside(command)
        running = Thread.current[RUNNING]
        return false unless running && running.policy.equal?(self) && runs?(running.call, command)

        @asking.synchronize do
          next true if @bypass && !running.signal&.aborted?

          launch = Bash.launch(command, @cwd)
          next false if !launch || running.signal&.aborted?

          # The question stands on a line of its own, so that a window does not
          # break its words apart.
          reason = "Reason: the sandbox may have blocked this command.\nRun it again outside the sandbox?\n" \
                   "Whatever it already did may happen again.\n#{scope(true, launch)}"
          @confirm&.call(reason, running.call, true) == :once && !running.signal&.aborted?
        end
      end

      private

      # The path can stay the same while somebody replaces it with another
      # file, including a hard link to one the model has already read.
      def identity_of(real)
        return unless real

        stat = File.stat(real)
        [stat.dev, stat.ino]
      rescue Errno::ENOENT
        nil
      end

      def real_of(path) = path && resolve(File.expand_path(path, @cwd))

      def runs?(call, command) = call.name == "bash" && call.arguments["command"].to_s == command

      def isolated?(call)
        sandbox = @sandbox
        call.name != "bash" || sandbox.nil? || sandbox.available?
      end

      def plain_command?(call)
        command = call.arguments["command"]
        call.name == "bash" && command.is_a?(String) && command.match?(PLAIN_COMMAND)
      end

      def new_project_file?(path, real)
        inside = "#{resolve(@cwd)}/"
        return false unless real.start_with?(inside)
        return false if File.exist?(real) || File.symlink?(File.expand_path(path, @cwd))

        real.delete_prefix(inside).split("/").none? { |part| part.start_with?(".") }
      end

      # Where +path+ leads, through links, also links to nothing.
      def resolve(path, links = 0)
        File.realpath(path)
      rescue Errno::ENOENT
        raise Errno::ELOOP, path if links > LINKS

        if File.symlink?(path)
          resolve(File.expand_path(File.readlink(path), File.dirname(path)), links + 1)
        else
          parent = File.dirname(path)
          parent == path ? path : File.join(resolve(parent, links + 1), File.basename(path))
        end
      end

      def own?(real)
        # A project server definition can launch a command on the next connection.
        project = File.join(@cwd, ".tlruby")
        [project, @folder].compact.any? do |folder|
          names = folder == @folder ? OWN_FILES : MCP_FILES
          names.any? do |name|
            own = File.join(folder, name)
            resolve(own).casecmp?(real) || File.identical?(own, real)
          end
        end
      end

      # nil when the user or the judge lets +call+ run, else why it does not.
      def decide(call, real, signal, once_only:)
        return ABORTED if signal&.aborted?

        key = grant_key(call, real)
        session_id = @session_id
        grant = [session_id.is_a?(String) ? session_id : session_id.call, key] #: [String, String]
        return if !once_only && (@session_grants[grant] || granted?(key))

        judged = @judge&.action(call, signal: signal) unless once_only
        return ABORTED if signal&.aborted?
        return if judged&.verdict == "safe"

        confirm = @confirm or return once_only ? UNCONFINED : UNASKED
        launch = launch_of(call)
        return UNREADABLE if call.name == "bash" && !launch

        answer = confirm.call(reason(judged, once_only, launch), call, once_only)
        return ABORTED if signal&.aborted?
        return Bash::MOVED unless launch == launch_of(call)

        settle(answer, grant, signal, once_only)
      end

      # nil when +answer+ lets the call run, after keeping the grant it gives.
      def settle(answer, grant, signal, once_only)
        return if answer == :once
        return DENIED if once_only

        case answer
        when :session
          @session_grants[grant] = true
          nil
        when :always then save(grant.last, signal)
        else DENIED
        end
      end

      def reason(judged, once_only, launch)
        lines = ["Reason: this call can change something that the rules do not clear."]
        lines = ["Reason: the sandbox is unavailable, so this command would run unrestricted."] if once_only
        lines << judgment(judged) if judged
        [*lines, scope(once_only, launch)].join("\n")
      end

      # The judge's own line where it says more than the reason alone.
      def judgment(judged)
        return judged.description if judged.description != judged.reason

        "Judge: #{judged.verdict}. #{judged.reason}"
      end

      def scope(once_only, launch)
        offered = once_only ? "this one call" : "exactly this call; a longer grant covers no other arguments"
        lines = launch ? program(launch) : [] #: Array[String]
        [*lines, "Working folder: #{launch ? launch.cwd : @cwd}", "Scope: #{offered}."].join("\n")
      end

      # The program that runs and each argument it gets, as JSON strings, so
      # that where one ends and the next begins can be seen. Keys are hidden
      # before the quoting, which could otherwise break them up.
      def program(launch)
        program, *arguments = launch.argv.map { |word| JSON.generate(KeyMask::SHARED.conceal(word)) }
        ["Program: #{program}", *arguments.map { |word| "Argument: #{word}" },
         "Executable file: #{launch.executable.first}"]
      end

      def launch_of(call)
        Bash.launch(call.arguments["command"].to_s, @cwd) if call.name == "bash"
      end

      # One hash of the profile, the workspace and the whole final operation,
      # with what a command is launched by.
      def grant_key(call, real)
        operation = [@folder, resolve(@cwd), call.name, ordered(call.arguments), real, *shell_of(call)]
        Digest::SHA256.hexdigest(JSON.generate(operation))
      end

      # The shell, which file it is now, and whether the sandbox confines it.
      def shell_of(call)
        return [] unless call.name == "bash"

        [Bash::SHELL, launch_of(call)&.executable, @sandbox&.available? ? "sandbox" : "unrestricted"]
      end

      def ordered(value)
        case value
        when Hash then value.keys.sort_by(&:to_s).to_h { |name| [name, ordered(value[name])] }
        when Array then value.map { |item| ordered(item) }
        else value
        end
      end

      # A store that cannot be trusted grants nothing; saving into it says why.
      def granted?(key)
        folder = @folder or return false
        grants(File.join(folder, GRANTS)).include?(key)
      rescue Unsaved
        false
      end

      def grants(file)
        stat = File.lstat(file)
        raise Unsaved, "#{file} is not a regular file of yours" unless stat.file? && stat.owned?
        raise Unsaved, "#{file} can be written by others" unless stat.mode.nobits?(0o022)

        data = JSON.parse(File.read(file))
        list = data["grants"] if data.is_a?(Hash)
        raise Unsaved, "#{file} does not hold a list of grants" unless list.is_a?(Array)

        list
      rescue Errno::ENOENT
        []
      rescue SystemCallError, JSON::ParserError => error
        raise Unsaved, "#{file} cannot be read: #{error.class}"
      end

      # nil once the grant is kept, else why the call does not run.
      def save(key, signal)
        folder = @folder or return "Not run: there is no profile folder to keep #{GRANTS} in."
        file = File.join(folder, GRANTS)
        FileUtils.mkdir_p(folder, mode: 0o700)
        # Looked at before the lock too: the lock would follow a link.
        grants(file)
        # The wait for the lock can outlast the run.
        FileLock.hold(file) do
          next ABORTED if signal&.aborted?

          replace(file, JSON.generate("grants" => grants(file) | [key]))
          nil
        end
      rescue Unsaved, FileLock::Busy, SystemCallError => error
        "Not run: the grant was not saved in #{GRANTS}. #{error.message}"
      end

      def replace(file, text)
        staged = "#{file}.#{SecureRandom.hex(8)}.tmp"
        begin
          File.open(staged, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |io|
            io.write(text)
            io.fsync
          end
          File.rename(staged, file)
        ensure
          FileUtils.rm_f(staged)
        end
      end
    end
  end
end
