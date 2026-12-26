# frozen_string_literal: true

require "open3"
require_relative "npm_package"

# What script/release_files writes, built once for the tests of a process, and
# the surroundings a command that installs from it runs in.
module ReleaseFiles
  SCRIPT = File.join(NpmPackage::ROOT, "script/release_files")
  VERSION = File.read(File.join(NpmPackage::ROOT, "lib/tlruby.rb"))[/VERSION = "([^"]+)"/, 1]
  GEM_FILE = "tlruby-#{VERSION}.gem"
  PACKAGE_FILE = "tlruby-#{VERSION}.tgz"
  ASSETS = ["SHA256SUMS", GEM_FILE, PACKAGE_FILE].freeze
  REPOSITORY = "https://github.com/hwiorn/tlruby"
  # What npm is not to ask anyone about.
  QUIET = { "npm_config_update_notifier" => "false", "npm_config_audit" => "false",
            "npm_config_fund" => "false" }.freeze

  class << self
    def built
      @built ||= NpmPackage.temporary("release").tap { |folder| write(folder) }
    end

    # Runs the script on +folder+, without the network.
    def write(folder)
      NpmPackage.temporary("releasing").then do |home|
        env = environment(home, "npm_config_offline" => "true")
        out, status = Open3.capture2e(env, SCRIPT, folder, chdir: home, unsetenv_others: true)
        raise "script/release_files: #{out}" unless status.success?
      end
    end

    def environment(home, own = {}) = NpmPackage.environment(home, QUIET.merge(own))
  end
end
