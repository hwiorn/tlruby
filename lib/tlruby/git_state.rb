# frozen_string_literal: true

require_relative "session/git_branch"

module TLRuby
  # The branch of a directory and the lines its working tree adds and removes,
  # read apart from whoever asks. A repository is not trusted: its
  # configuration is kept from naming any command that would run. Without git
  # or an answer in time the lines are not told, and outside a repository there
  # is nothing to tell.
  class GitState
    # +branch+ is nil when the head is on no branch, and +commit+ then says
    # where it is. The counts are nil when they could not be read.
    Snapshot = Data.define(:branch, :commit, :added, :removed)

    TIMEOUT = 2.0
    OUTPUT_LIMIT = 1024 * 1024
    READ_BYTES = 64 * 1024
    # Before the command: nothing of the repository that names a program, and no
    # way out to a remote.
    SAFE = %w[--no-pager -c core.fsmonitor=false -c core.hooksPath=/dev/null -c protocol.allow=never
              -c submodule.recurse=false].freeze
    DIFF = %w[diff --numstat -z --no-renames --no-ext-diff --no-textconv --ignore-submodules=all].freeze
    # An empty list of protocols allows none, whatever the repository allows.
    ENVIRONMENT = { "GIT_OPTIONAL_LOCKS" => "0", "GIT_ALLOW_PROTOCOL" => "", "GIT_NO_LAZY_FETCH" => "1",
                    "GIT_TERMINAL_PROMPT" => "0", "LC_ALL" => "C" }.freeze
    # What a filter can be told to run, and whether git fails without it.
    FILTER_OFF = { "clean" => "", "smudge" => "", "process" => "", "required" => "false" }.freeze
    # Whose configuration is the user's own, and may name a filter.
    OWN_SCOPES = %w[system global].freeze
    # The variables of git that stay: which configuration is the user's, and
    # where the search for a repository ends. The others could move the read
    # elsewhere or name a program.
    KEPT = %w[GIT_CONFIG_NOSYSTEM GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CEILING_DIRECTORIES].freeze

    # The newest read, nil before the first and where there was nothing to tell.
    # @dynamic snapshot
    attr_reader :snapshot

    def initialize(cwd, env: ENV.to_h, timeout: TIMEOUT)
      @cwd = cwd
      @env = env.reject { |name, _| name.start_with?("GIT_") && !KEPT.include?(name) }.merge(ENVIRONMENT)
      @timeout = timeout
      @git = program(env["PATH"].to_s)
      @lock = Thread::Mutex.new
      @thread = nil #: Thread?
      @pid = nil #: Integer?
      @asked = @closed = false
      @snapshot = nil #: Snapshot?
    end

    # Reads in a thread of its own. Asked during a read, it reads once more
    # after it.
    def refresh
      @lock.synchronize do
        next if @closed

        @asked = true
        @thread ||= Thread.new { work }
      end
    end

    def busy? = @lock.synchronize { !@thread.nil? }

    # Kills a read under way, and reads no more.
    def close
      thread = @lock.synchronize do
        @closed = true
        @pid&.then { kill(_1) }
        @thread
      end
      thread&.join
    end

    # One read, in the thread that asks. The branch comes from the repository's
    # own files; git is asked for what they do not say.
    def read
      return unless File.directory?(@cwd)

      deadline = now + @timeout
      named = Session::GitBranch.of(@cwd)
      # A repository that keeps its references in tables leaves a name no branch can have.
      branch, commit = named && !named.start_with?(".") ? [named, nil] : head(deadline)
      return unless branch || commit

      added, removed = counted(deadline)
      Snapshot.new(branch: branch, commit: commit, added: added, removed: removed)
    end

    # How many files differ from the last commit, untracked ones among them, or
    # nil where git does not say in time.
    def changed_files
      return unless @git

      deadline = now + @timeout
      off = filters_off(deadline) or return
      code, out = git(deadline, *off, "status", "--porcelain", "-z", "--no-renames", "--ignore-submodules=all")
      out.to_s.split("\0").size if code == 0
    rescue SystemCallError, IOError
      # git cannot be started: the count is not told.
      nil
    end

    private

    # The head as [branch, commit] where the files name no branch: a detached
    # head, or a repository with no working tree.
    def head(deadline)
      code, out = (git(deadline, "symbolic-ref", "--quiet", "HEAD") if @git)
      case code
      when 0 then [out.to_s.lines.first.to_s.chomp.delete_prefix("refs/heads/"), nil]
      # A head that is no reference is a commit.
      when 1 then [nil, commit_of(deadline)]
      end
    rescue SystemCallError, IOError
      # git cannot be started: the head is not told.
      nil
    end

    def counted(deadline)
      changes(deadline) if @git
    rescue SystemCallError, IOError
      # git cannot be started: the lines are not told, the branch still is.
      nil
    end

    # git from the absolute directories of PATH only, so that one lying in the
    # repository is never run.
    def program(path)
      path.split(File::PATH_SEPARATOR).select { File.absolute_path?(_1) }.map { File.join(_1, "git") }
          .find { File.file?(_1) && File.executable?(_1) }
    end

    def work
      @snapshot = read while wanted?
    ensure
      @lock.synchronize { @thread = nil if @thread == Thread.current }
    end

    # Takes the request. With none the thread is given up under the same lock,
    # so that no request falls between the two.
    def wanted?
      @lock.synchronize do
        wanted = @asked && !@closed
        @asked = false
        @thread = nil unless wanted
        wanted
      end
    end

    def commit_of(deadline)
      code, out = git(deadline, "rev-parse", "--short", "HEAD")
      out.to_s.strip if code == 0
    end

    # The added and removed lines against the last commit, or nil.
    def changes(deadline)
      off = filters_off(deadline) or return
      counted = diff(deadline, off, "HEAD")
      # With no commit yet: what is staged, and what changed since.
      counted ||= both(diff(deadline, off, "--cached"), diff(deadline, off))
      counted
    end

    def both(staged, changed)
      [staged.fetch(0) + changed.fetch(0), staged.fetch(1) + changed.fetch(1)] if staged && changed
    end

    def diff(deadline, off, *revisions)
      code, out = git(deadline, *off, *DIFF, *revisions, "--")
      return unless code == 0

      added = removed = 0
      # A file that is no text has "-" for both and is not counted.
      out.to_s.split("\0").each do |record|
        more, less = record.match(/\A(\d+)\t(\d+)\t/)&.captures
        added += more.to_i
        removed += less.to_i
      end
      [added, removed]
    end

    # The options that switch off every filter the repository defines, or nil
    # when that cannot be done: a diff reads files through them.
    def filters_off(deadline)
      code, out = git(deadline, "config", "--show-scope", "--name-only", "-z", "--get-regexp", "^filter\\.")
      return [] if code == 1
      return unless code == 0

      names = out.to_s.split("\0").each_slice(2).filter_map do |scope, key|
        key.to_s[/\Afilter\.(.*)\.[^.]+\z/m, 1] unless OWN_SCOPES.include?(scope)
      end
      # -c takes the name up to the first "=", so such a filter stays on.
      return if names.any? { _1.include?("=") }

      names.uniq.flat_map { |name| FILTER_OFF.flat_map { |key, value| ["-c", "filter.#{name}.#{key}=#{value}"] } }
    end

    # The exit status and output of one git command, or nil when it did not end
    # in time or wrote too much. It is then killed with all it started.
    def git(deadline, *args)
      reader, writer = IO.pipe
      begin
        pid = spawn(@env, @git.to_s, *SAFE, *args, chdir: @cwd, unsetenv_others: true, in: File::NULL,
                                                   out: writer, err: File::NULL, pgroup: true, close_others: true)
        writer.close
        finish(pid, reader, deadline)
      ensure
        writer.close
        reader.close
      end
    end

    def finish(pid, reader, deadline)
      waiter = Process.detach(pid)
      begin
        @lock.synchronize do
          @pid = pid
          kill(pid) if @closed
        end
        output = collect(reader, deadline)
        output = nil unless output && waiter.join(left(deadline))
        [waiter.value.exitstatus, output.force_encoding(Encoding::UTF_8).scrub] if output #: [Integer?, String]?
      ensure
        kill(pid) if waiter.alive?
        waiter.join
        @lock.synchronize { @pid = nil }
      end
    end

    def collect(reader, deadline)
      output = "".b
      while output.bytesize <= OUTPUT_LIMIT && reader.wait_readable(left(deadline))
        case (chunk = reader.read_nonblock(READ_BYTES, exception: false))
        when String then output << chunk
        when nil then return output
        end
      end
    end

    def left(deadline)
      seconds = deadline - now
      seconds.positive? ? seconds : 0.0
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def kill(pid)
      Process.kill(:KILL, -pid)
    rescue Errno::ESRCH, Errno::EPERM
      # Nothing is left in the group that may be signalled.
    end
  end
end
