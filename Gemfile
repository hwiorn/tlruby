# frozen_string_literal: true

source "https://rubygems.org"

gemspec

# A checkout of ratatui-rb, built with `bundle exec rake compile`, instead of
# the published gem: only to try a change of the gem with tlruby.
checkout = ENV.fetch("TLRUBY_RATATUI_PATH", nil)
gem "ratatui-rb", path: checkout if checkout

group :development do
  gem "minitest", "~> 6.0"
  gem "rbs", "~> 4.3"
  gem "steep", "~> 2.2"
  # Plays the editor in the ACP tests only; tlruby does not load it.
  gem "acp-sdk", "0.16.0", require: false
end
