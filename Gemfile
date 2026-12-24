# frozen_string_literal: true

source "https://rubygems.org"

gemspec

# The ratatui-rb checkout that has Ratatui::ImageData, built with
# `bundle exec rake compile`. It is looked for beside this folder; set
# TLRUBY_RATATUI_PATH when it is somewhere else.
gem "ratatui-rb", path: ENV.fetch("TLRUBY_RATATUI_PATH", "../ratatui-rb")

group :development do
  gem "minitest", "~> 6.0"
  gem "rbs", "~> 4.3"
  gem "steep", "~> 2.2"
  # Plays the editor in the ACP tests only; tlruby does not load it.
  gem "acp-sdk", "0.16.0", require: false
end
