# frozen_string_literal: true

require File.expand_path("bin/rbs_libraries", __dir__)

D = Steep::Diagnostic

target :lib do
  signature "sig"
  library(*RBS_LIBRARIES)
  check "lib"
  # Without this, Steep takes `Array#first` and `[]` to never return nil.
  implicitly_returns_nil!
  configure_code_diagnostics(D::Ruby.strict)
end
