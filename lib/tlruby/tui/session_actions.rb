# frozen_string_literal: true

require_relative "picker"
require_relative "popup"
require_relative "windows"

module TLRuby
  module TUI
    # What the list of sessions asks for: a delete, after a question, and a
    # new name. Neither is done to a session that another tlruby holds.
    class App
      private

      def delete_asked(browser, wanted)
        return browser.say("Cannot delete the session that is open here") if open_here?(wanted.path)

        live = @live or return
        live.session_free(wanted.path)
        choices = [Picker::Item.new(value: false, title: "No", description: "Keep it"),
                   Picker::Item.new(value: true, title: "Yes", description: "Move it to tlruby's trash")]
        text = "Delete the session \"#{wanted.title}\"?\n#{wanted.about}"
        ask_popup("Delete session", text, choices, safe: false) do |yes|
          delete_session(browser, live, wanted.path) if yes == true
        end
      rescue Session::Error => error
        browser.say(error.message)
      end

      def delete_session(browser, live, path)
        moved = live.delete_session(path)
        browser.removed(path)
        browser.say("Moved to #{SessionDetails.folder(moved, @home)}")
      rescue Session::Error => error
        browser.say(error.message)
      end

      def rename_asked(browser, wanted)
        live = @live or return
        live.session_free(wanted.path) unless open_here?(wanted.path)
        ask_line("Rename session", wanted.name) do |line|
          name = Picker.safe(line).strip
          # An unchanged line saves nothing: what it shows may be less than the
          # name is, as with a key masked in it.
          kept = name.empty? || name == Picker.safe(wanted.name).strip
          name_session(browser, live, wanted.path, name) unless kept
        end
      rescue Session::Error => error
        browser.say(error.message)
      end

      # The open session is named as /name does it.
      def name_session(browser, live, path, name)
        if open_here?(path)
          session.rename(name)
          session_named(name)
          notice("Session name set: #{name}")
        else
          live.rename_session(path, name)
        end
        browser.renamed
        read_browser(browser)
      rescue Session::Error => error
        browser.say(error.message)
      end

      def open_here?(path)
        current = @session&.path
        !current.nil? && File.identical?(current, path)
      end
    end
  end
end
