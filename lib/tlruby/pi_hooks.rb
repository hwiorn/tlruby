# frozen_string_literal: true

require_relative "hooks"
require_relative "watch"
require_relative "pi_hooks/events"
require_relative "pi_hooks/answers"
require_relative "pi_hooks/values"
require_relative "pi_hooks/calls"

module TLRuby
  # Plugin hooks under Pi's event names, on the kernel's wrapping hooks: each
  # is a wrapper around "on:<name>", so its order, its guard, its tool filter
  # and its removal are those of every other wrapping hook.
  #
  # A hook runs on a thread of its own, so that one that never comes back can be
  # given up. An event nothing is hooked to builds no value at all.
  class PiHooks
    include Calls

    # The seconds a hook may take unless it says otherwise.
    TIME_LIMIT = 5.0

    # What the hooks of one event left: the event as the last one saw it, and
    # what they decided.
    Outcome = Data.define(:event, :out)

    POINTS = Events::ALL.values.reject(&:feature).to_h { |spec| [spec.name, "on:#{spec.name}"] }.freeze

    # Hooks with nothing on them, for a loop or a pipeline built without plugins.
    def self.none = new(Hooks.new(Watch.new(->(*) {})))

    def initialize(hooks)
      @hooks = hooks
    end

    # Hooks +handler+ to the event +name+ for +plugin+, and returns what takes it
    # away again. Raises Unavailable for a name that cannot be hooked.
    def on(name, plugin:, tool: nil, guard: false, limit: TIME_LIMIT, &handler)
      spec = Events.fetch(name)
      raise ArgumentError, "#{spec.name} has no tool to filter by" if tool && !spec.tool
      # A finished message is already part of the run: there is nothing to stop.
      if guard && (spec.role == :observe || spec.name == "message_end")
        raise ArgumentError, "#{spec.name} has nothing to block"
      end

      @hooks.around(POINTS.fetch(spec.name), plugin: plugin, only: tool, limit: nil, at: handler.source_location,
                                             guard: guard || spec.guard) do |state, following|
        event = state.fetch(:event)
        answer = Hooks.within(limit) { handler.call(event) }
        taken, ended = Answers.apply(spec, state, answer)
        ended ? taken : following.call(taken)
      end
    end

    # Command guards run after Ruby input changes, on a separate channel:
    # neither the command nor its reply can change the arguments.
    def command(name, event, subject: nil, signal: nil, fields: {})
      point = "command:#{name}"
      return [] unless @hooks.hooked?(point)

      payload = JSON.generate(fields.merge(hook_event_name: event))
      Hooks.interrupted_by(signal) do
        @hooks.call(point, payload, subject: subject) { |_value| [] }
      end
    end

    # Whether anything is hooked to +name+. It allocates nothing.
    def heard?(name) = @hooks.hooked?(POINTS.fetch(name))

    # Raises the event +name+. The block gives its fields, and is asked only when
    # something is hooked, when it also returns the Outcome.
    def fire(name, subject: nil)
      return unless heard?(name)

      event = { type: name, **yield } #: fields
      out = {} #: fields
      answered = @hooks.call(POINTS.fetch(name), { event: event, out: out }, subject: subject) { |value| value }
      Outcome.new(event: answered.fetch(:event), out: answered.fetch(:out))
    end
  end
end
