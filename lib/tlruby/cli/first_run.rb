# frozen_string_literal: true

require "digest"
require "fileutils"

module TLRuby
  module CLI
    # Says once how tools are permitted, and keeps a file that says it did.
    # Other notes that are said once are kept the same way.
    class FirstRun
      NOTICE = "tlruby runs what its rules know is safe without asking for approval and asks before the rest. " \
               "Commands of the model can write only in the project folder, or ask first where the system " \
               'cannot enforce that; "sandbox": false in your settings.json turns the confinement off.'

      # +folder+ is the profile's, nil when there is no HOME to keep the file in.
      def initialize(folder, name = "tools-notice-shown")
        @folder = folder
        @path = File.join(folder, name) if folder
      end

      # The same for a note about +subject+. Each has a file of its own, so that
      # two programs at once lose none of each other's.
      def about(subject)
        FirstRun.new(@folder, File.join("notes-shown", Digest::SHA256.hexdigest(subject.join("\0"))))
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
