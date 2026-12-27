# frozen_string_literal: true

require "open3"
require "rbconfig"

module TLRubyBench
  module Suites
    def self.register_startup(runner)
      root = File.expand_path("../..", __dir__)
      ruby = RbConfig.ruby
      exe = File.join(root, "exe/tlruby")

      runner.suite("startup") do |s|
        s.bench("require_tlruby_cold", iterations: 10, warmup: 2, quick_iterations: 4) do
          _out, err, status = Open3.capture3(
            { "BUNDLE_GEMFILE" => File.join(root, "Gemfile") },
            ruby, "-rbundler/setup", "-I#{File.join(root, "lib")}", "-e", 'require "tlruby"'
          )
          raise "require_tlruby_cold failed: #{err}" unless status.success?
        end

        s.bench("cli_version_e2e", iterations: 10, warmup: 2, quick_iterations: 4) do
          _out, err, status = Open3.capture3(
            { "BUNDLE_GEMFILE" => File.join(root, "Gemfile") },
            ruby, "-rbundler/setup", exe, "--version"
          )
          raise "cli_version_e2e failed: #{err}" unless status.success?
        end

        s.bench("cli_help_e2e", iterations: 10, warmup: 2, quick_iterations: 4) do
          _out, err, status = Open3.capture3(
            { "BUNDLE_GEMFILE" => File.join(root, "Gemfile") },
            ruby, "-rbundler/setup", exe, "--help"
          )
          raise "cli_help_e2e failed: #{err}" unless status.success?
        end
      end
    end
  end
end
