# frozen_string_literal: true

# The libraries whose signatures lib/ relies on: standard ones, and the
# ratatui-rb gem with the signatures it ships. The Steepfile,
# `rbs validate` in bin/typecheck and the runtime check in bin/test all read
# this list, so they cannot drift apart. RBS loads what each of them needs.
RBS_LIBRARIES = %w[date fileutils io-console json net-http open3 openssl psych ratatui-image ratatui-interact
                   ratatui-rb ratatui-tachyonfx ratatui-textarea ratatui-tui-widgets securerandom
                   shellwords stringio strscan time tmpdir uri zlib].freeze
RBS_LIBRARY_OPTIONS = RBS_LIBRARIES.flat_map { |name| ["-r", name] }.freeze
