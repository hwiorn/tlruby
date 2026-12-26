# frozen_string_literal: true

require_relative "../session/details"
require_relative "../session/store"
require_relative "../trash"

module TLRuby
  module CLI
    # The saved sessions as the list of sessions changes them.
    class Live
      # Raises Session::Error when the session at +path+ cannot be changed now:
      # it is gone, or another tlruby holds it.
      def session_free(path)
        Fiber.blocking { holding(path) { path } }
      end

      # Moves the session at +path+ to tlruby's trash and returns its folder
      # there.
      def delete_session(path)
        agent = @profile_folder or raise Session::Error, "tlruby has no folder to move it to"
        Fiber.blocking do
          holding(path) { Trash.new(agent).take(path, "session-#{File.basename(path, ".jsonl")}") }
        end
      rescue Trash::Refused, SystemCallError => error
        raise Session::Error, "The session was not moved: #{error.message}"
      end

      # Names a saved session as /name names the open one.
      def rename_session(path, name)
        Fiber.blocking do
          raise Session::Error, Session::Details::GONE unless File.file?(path)

          store = Session::Store.open(path, cwd: @cwd, warnings: @warnings)
          begin
            store.rename(name)
          ensure
            store.close
          end
        end
      end

      private

      # Runs the block while no other tlruby can open the session at +path+.
      def holding(path)
        raise Session::Error, Session::Details::GONE unless File.file?(path)

        lock = lock_of(path)
        begin
          yield
        ensure
          lock.release
        end
      end

      # As in a folder that cannot be written, or on a full disk.
      def lock_of(path)
        Session::Lock.acquire(File.realdirpath(path), warnings: @warnings)
      rescue SystemCallError => error
        raise Session::Error, "The session cannot be changed: #{CLI.text(error.message)}"
      end
    end
  end
end
