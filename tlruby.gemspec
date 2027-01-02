# frozen_string_literal: true

Gem::Specification.new do |spec|
  spec.name = "tlruby"
  # Read, not required: the runtime type check must see TLRuby being defined,
  # so Bundler must not load it while it reads this file.
  spec.version = File.read("#{__dir__}/lib/tlruby.rb")[/VERSION = "([^"]+)"/, 1]
  spec.authors = ["Tim Lee"]
  spec.summary = "A terminal coding agent written in Ruby"
  spec.license = "MIT"
  spec.homepage = "https://github.com/hwiorn/tlruby"
  spec.metadata["source_code_uri"] = spec.homepage
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["LICENSE", "NOTICE", "README.md", "docs/guide/*.md", "exe/*", "lib/**/*.rb",
                   "lib/tlruby/models/*.json", "lib/tlruby/skills/*/SKILL.md", "sig/**/*.rbs",
                   base: __dir__].grep_v(%r{\Asig/vendor/})
  spec.bindir = "exe"
  spec.executables = ["tlruby"]
  spec.add_dependency "async", "~> 2.46"
  # 0.4.1 is the first that keeps the keys typed after a report of the terminal,
  # gives a change of the colour scheme as an event and shows the cursor again
  # before what is printed after the screen is closed.
  spec.add_dependency "ratatui-rb", ">= 0.6.4", "< 0.7"
  spec.add_dependency "ratatui-spinner", ">= 0.1.0", "< 0.2"
  spec.add_dependency "ratatui-textarea", ">= 0.1.2", "< 0.2"
  spec.add_dependency "ratatui-tui-widgets", ">= 0.1.2", "< 0.2"
  spec.add_dependency "ratatui-interact", ">= 0.1.1", "< 0.2"
  spec.add_dependency "ratatui-tachyonfx", ">= 0.1.2", "< 0.2"
  spec.add_dependency "ratatui-image", ">= 0.1.2", "< 0.2"
end
