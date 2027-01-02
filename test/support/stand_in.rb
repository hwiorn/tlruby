# frozen_string_literal: true

# An object of a real class that was never set up and gives fixed answers, for
# code that asks it only those: the runtime type check takes it for what the
# signatures name, which it does not do for an Object or a Struct.
module StandIn
  def self.of(type, **answers)
    type.allocate.tap do |object|
      answers.each { |name, answer| object.define_singleton_method(name) { answer } }
    end
  end
end
