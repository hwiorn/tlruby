# frozen_string_literal: true

source "https://rubygems.org"

gemspec

group :development do
  gem "minitest", "~> 6.0"
  gem "rbs", "~> 4.3"
  gem "steep", "~> 2.2"
  # Plays the editor in the ACP tests only; tlruby does not load it.
  gem "acp-sdk", "0.16.0", require: false
end
