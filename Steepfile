# frozen_string_literal: true

D = Steep::Diagnostic

target :lib do
  signature "sig"
  check "lib"
  # Without this, Steep takes `Array#first` and `[]` to never return nil.
  implicitly_returns_nil!
  configure_code_diagnostics(D::Ruby.strict)
end
