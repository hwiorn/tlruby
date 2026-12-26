# frozen_string_literal: true

# Ruby says once in a process that IO::Buffer is experimental, when the first
# one is made. The reactor makes one for a read of its own, in a plain run on
# macOS, and the warning would be on the user's terminal. A buffer made here
# while that category is off uses the one warning up. The category is then as it
# was: every other warning is given, and commands are started as before.
experimental = Warning[:experimental]
begin
  Warning[:experimental] = false
  IO::Buffer.new(1)
ensure
  Warning[:experimental] = experimental
end
