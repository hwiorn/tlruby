# frozen_string_literal: true

# A clock that moves only when a test says so, called as App calls its own.
class FakeClock
  def initialize
    @now = 100.0
  end

  def call = @now

  def pass(seconds)
    @now += seconds
  end
end
