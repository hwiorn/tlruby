# frozen_string_literal: true

# --export is adapted from Pi (packages/coding-agent/src/main.ts at 9d2e941),
# MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../config"
require_relative "../session/export"
require_relative "../session/store"
require_relative "onboarding"

module TLRuby
  module CLI
    # tlruby --export <session> [path]: a saved session into a file, with no
    # screen, no key and no model, and nothing sent anywhere.
    module ExportFile
      # Returns the exit status. Raises CLI::Refused.
      def self.run(args, env:, input:, out:, err:)
        home = env["HOME"].to_s
        profile = Onboarding.profile(args, home: home, env: env, input: input, screen: false, say: err)
        # Loading the settings is what learns the keys to take out.
        config = Config.load(home: home, cwd: Dir.pwd, env: env, folder: profile.folder, project: !args.no_approve?)
        KeyMask::SHARED.add(args.api_key)
        config.notices.each { |notice| err.puts(Modes::Print.clean(notice)) }
        source = saved(args, config, profile, home: home, err: err)
        path = Session::Export.target(args.messages.first, cwd: Dir.pwd, home: home, id: source.header["id"])
        Session::Export.write(source, path)
        out.puts(Session::Export.advice(path))
        0
      rescue Session::Error => error
        raise Refused, error.message
      end

      # What --session would open, only read.
      def self.saved(args, config, profile, home:, err:)
        given = args.session_dir
        folder = given ? File.expand_path(given) : config.session_dir
        path = Session::Store.find(args.export.to_s, home: home, cwd: Dir.pwd, folder: folder, agent: profile.folder)
        Session::Export.read(path, warnings: err)
      end

      private_class_method :saved
    end
  end
end
