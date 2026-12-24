# frozen_string_literal: true

# Loaded into a real exe/tlruby with RUBYOPT, so that a test can end or break
# the process at one exact moment. KILL_AT names the moment.

require_relative "../../lib/tlruby"

module KillAt
  def self.now = Process.kill(:KILL, Process.pid)

  # The call is on disk and the write tool has not been marked as started.
  module BeforeStart
    def tool_started(call)
      KillAt.now
      super
    end
  end

  # The call is marked as started and the file has not been written.
  module BeforeExecute
    def execute(arguments, **options)
      KillAt.now
      super
    end
  end

  # The file has been written and the result is not on disk.
  module AfterExecute
    def execute(arguments, **options)
      super.tap { KillAt.now }
    end
  end

  # A file system that cannot lock.
  module NoLocks
    def flock(_operation) = raise(Errno::ENOTSUP)
  end
end

case ENV.fetch("KILL_AT")
when "before-start"
  require_relative "../../lib/tlruby/session/store"
  TLRuby::Session::Store.prepend(KillAt::BeforeStart)
when "before-execute", "after-execute"
  require_relative "../../lib/tlruby/tools/write"
  moment = ENV.fetch("KILL_AT") == "before-execute" ? KillAt::BeforeExecute : KillAt::AfterExecute
  TLRuby::Tools::Write.prepend(moment)
when "no-locks"
  File.prepend(KillAt::NoLocks)
when "file-size-limit"
  # A write past the limit then fails with EFBIG, as one on a full disk does
  # with ENOSPC, in place of ending the process.
  Signal.trap("XFSZ", "IGNORE")
end
