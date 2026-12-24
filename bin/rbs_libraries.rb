# frozen_string_literal: true

# The standard libraries whose signatures lib/ relies on. The Steepfile,
# `rbs validate` in bin/typecheck and the runtime check in bin/test all read
# this list, so they cannot drift apart. RBS loads what each of them needs.
RBS_LIBRARIES = %w[fileutils json net-http openssl securerandom stringio strscan time tmpdir uri].freeze
RBS_LIBRARY_OPTIONS = RBS_LIBRARIES.flat_map { |name| ["-r", name] }.freeze
