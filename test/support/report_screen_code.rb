# frozen_string_literal: true

# Required ahead of exe/tlruby: says on stderr how much screen code was loaded.

at_exit { warn "screen code: #{$LOADED_FEATURES.grep(%r{tlruby/tui/|ratatui_rb|/lib/ratatui\.rb\z}).size}" }
