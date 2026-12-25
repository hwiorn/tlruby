# frozen_string_literal: true

require "shellwords"
require_relative "../session/entry"
require_relative "../usage"

module TLRuby
  module TUI
    # Every way out of a run goes by Waiting. Here are those that change the
    # session or the branch, and the one taken when the session cannot be
    # written.
    class App
      # Another session or another branch is gone to: the run ends, what it and
      # the shell did goes into the session they were in, and what waited comes
      # back to the box, before anything takes the place of the session.
      def leave_run
        stop_run(@task)
        finish_shell(@task)
        give_back(@waiting.take_all(@agent))
      end

      # The history is that of the branch shown, so this is for after it is. A
      # box that another text is to take is kept in it.
      def shelve(draft)
        return if draft.strip.empty?

        @history.add(draft)
        notice("What was in the input box is in the input history")
      end

      private

      # A session is gone on with only in the folder it was held in: the tools,
      # the settings and the trust of this run are those of the folder tlruby
      # was started in.
      def of_another_folder?(store)
        there = store.cwd
        return false if !there || same_folder?(there, @cwd)

        unless File.directory?(there)
          notice("This session was held in #{there}, which is not there any more.", :error)
          return true
        end

        notice("This session was held in another folder and stays where it is. To open it there, run:")
        @transcript.copyable(TUI.clean(command_to_open(there, store.path.to_s)))
        changed
        true
      end

      def same_folder?(one, other)
        one == other || (File.exist?(one) && File.exist?(other) && File.identical?(one, other))
      end

      def command_to_open(folder, path)
        program = ["tlruby", @profile_option, "--session", Shellwords.escape(path)].compact.join(" ")
        "cd #{Shellwords.escape(folder)} && #{program}"
      end

      # A record could not be written. The run stops, what waited is back in the
      # box, and the next run is made with a loop built from what the session
      # holds, so that nothing is said to be kept that was not. A reply that was
      # paid for stays counted.
      def unsaved(error)
        @halted = true
        @mend = true
        @cancel&.abort!
        give_back(@waiting.take_all(@agent))
        session = @session
        @status.count(Usage.of_entries(session.branch)) if session
        notice("#{error.message}#{logged_at("session.write", error)}", :error)
      end

      # Whether the session takes records again and there is a loop to go on
      # with. What could not be written before is written now.
      def mended?
        return true unless @mend

        live = @live
        session = @session
        return false unless live && session

        attempt do
          session.check_writable
          @pending_shell.flush
          @agent = live.go_back(session.leaf_id).last
          @mend = false
        end
        !@mend
      end
    end
  end
end
