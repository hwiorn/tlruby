# frozen_string_literal: true

Gem::Specification.new do |spec|
  spec.name = "tlruby"
  # Read, not required: the runtime type check must see TLRuby being defined,
  # so Bundler must not load it while it reads this file.
  spec.version = File.read("#{__dir__}/lib/tlruby.rb")[/VERSION = "([^"]+)"/, 1]
  spec.authors = ["Tim Lee"]
  spec.summary = "A terminal coding agent written in Ruby"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 4.0"
  spec.files = Dir["LICENSE", "NOTICE", "exe/*","lib/**/*.rb", "lib/tlruby/models/*.json", "sig/**/*.rbs", base: __dir__].grep_v(%r{\Asig/vendor/})
  spec.bindir = "exe"
  spec.executables = ["tlruby"]
  spec.add_dependency "async", "~> 2.46"
  # Resizes images with Ratatui::ImageData.fit. The published 0.3.0 does not
  # have it yet although the branch that does is still numbered 0.3.0: raise
  # this requirement once a new version is published.
  spec.add_dependency "ratatui-rb", "~> 0.3"
end
