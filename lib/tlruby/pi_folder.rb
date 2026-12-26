# frozen_string_literal: true

require "fileutils"
require_relative "profile"

module TLRuby
  # What a start asks about Pi's folder: where it is, and whether its things
  # were asked about before. Apart from FolderImport, which only an import
  # loads.
  module PiFolder
    ASKED = "pi-import-asked"

    # Pi's folder: what PI_CODING_AGENT_DIR names, else ~/.pi/agent; nil when
    # there is none.
    def self.find(home, env, cwd)
      moved = env["PI_CODING_AGENT_DIR"].to_s
      path = if !moved.empty? then Profile.expand(moved, home, cwd)
             elsif !home.empty? then File.join(home, ".pi", "agent")
             end
      path if path && File.directory?(path)
    end

    # Whether to ask, on a start, if Pi's things should be imported: once, and
    # only where there is a screen to ask on.
    def self.ask?(source:, target:, screen:)
      return false unless screen && source && target

      !File.exist?(File.join(target, ASKED))
    end

    # Keeps in mind that the question was answered. Returns nil, or a warning.
    def self.answered(target)
      FileUtils.mkdir_p(target, mode: 0o700)
      File.write(File.join(target, ASKED), "", perm: 0o600)
      nil
    rescue SystemCallError => error
      "Warning: the question about Pi will be asked again: #{Profile.reason(error)}."
    end
  end
end
