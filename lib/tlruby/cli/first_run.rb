# frozen_string_literal: true

require "fileutils"

module TLRuby
  module CLI
    # Says once that tools run without asking, and keeps a file that says it
    # did.
    class FirstRun
      NOTICE = "tlruby runs tools without asking for approval: commands run and files change at once."

      # +home+ is empty when there is no HOME to keep the file in.
      def initialize(home)
        @path = File.join(home, ".tlruby", "agent", "tools-notice-shown") unless home.empty?
      end

      def due?
        path = @path
        !path || !File.file?(path)
      end

      # Records that the notice was shown. Returns what to say when that cannot
      # be done, else nil.
      def record
        path = @path or return "Warning: could not record that this notice was shown: HOME is not set"
        FileUtils.mkdir_p(File.dirname(path), mode: 0o700)
        File.write(path, "", perm: 0o600)
        nil
      rescue SystemCallError => error
        "Warning: could not record that this notice was shown, so it will be shown again: #{error.message}"
      end
    end
  end
end
