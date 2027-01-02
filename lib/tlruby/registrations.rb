# frozen_string_literal: true

require_relative "hooks"
require_relative "watch"

module TLRuby
  # Everything plugins have put into the program, in one place for the kernel.
  # What holds the screen's part of it and what knows Pi's events is loaded
  # when first asked for, so that --help loads no more than it did and a run
  # without a screen loads no screen code of its own accord.
  class Registry
    # @dynamic hooks, pi
    attr_reader :hooks, :pi

    # +report+ is given where it went wrong, "plugin.hook" or "plugin.screen",
    # and what Watch tells of it. A drawing is judged by the processor time it
    # takes itself; an injected +clock+ stands for that and for the time passed.
    def initialize(report, clock: Watch::MONOTONIC)
      require_relative "pi_hooks"
      @report = report
      @clock = clock
      @processor = clock == Watch::MONOTONIC ? Watch::PROCESSOR : clock
      # tlruby's own plugins, whose drawings are not timed: a slow machine must
      # not take away what the program itself shows.
      @own = {} #: Hash[String, bool]
      @model_labels = {} #: Hash[String, String]
      # A record each: a place and an effect point may share a name.
      @watches = [] #: Array[Watch]
      @hooks = Hooks.new(watch("plugin.hook", clock))
      @pi = PiHooks.new(@hooks)
    end

    # What a plugin shows in place of the model's name, the newest one's, or nil.
    def model_label = @model_labels.values.last

    def label_model(plugin, text)
      # Replaced in one step: a frame may be drawn at any time.
      others = @model_labels.except(plugin)
      @model_labels = text ? { **others, plugin => text } : others
    end

    def commands
      @commands ||= begin
        require_relative "command_names"
        CommandNames::Plugins.new
      end
    end

    def slots
      @slots ||= begin
        require_relative "tui/slots"
        TUI::Slots.new(drawing_watch)
      end
    end

    def parts
      @parts ||= begin
        require_relative "tui/parts"
        TUI::Parts.new(drawing_watch)
      end
    end

    def effects
      @effects ||= begin
        require_relative "tui/effect_slots"
        TUI::EffectSlots.new(drawing_watch)
      end
    end

    # Names a plugin that is tlruby's own, which disableAllHooks leaves on.
    def built_in(plugin)
      @own[plugin] = true
      @hooks.built_in(plugin)
    end

    # What the setting disableAllHooks does.
    def disable_plugin_hooks = @hooks.disable

    # A plugin loaded again starts with a clean record.
    def forget(plugin)
      @own.delete(plugin)
      @hooks.unmark(plugin)
      @watches.each { |watch| watch.forget(plugin) }
    end

    # Which plugin fills what, as [place, part, effect point or hook, plugin,
    # order]. The built-in parts and effects, which stand under the plugins'
    # own, come first with :built_in for the plugin.
    def who
      screen = [slots.who, parts.who, effects.who].flatten(1)
      built_in = [*TUI::Parts::CONTRACTS.keys, *TUI::EffectSlots::POINTS].map do |at|
        [at, :built_in, 0] #: [Symbol, Symbol, Integer]
      end
      built_in + screen + hooks.list
    end

    private

    def watch(where, clock, waited: nil, spared: {})
      report = ->(owner, text, error, data) { @report.call(where, owner, text, error, data) }
      Watch.new(report, clock: clock, waited: waited, spared: spared).tap { |made| @watches << made }
    end

    def drawing_watch = watch("plugin.screen", @processor, waited: @clock, spared: @own)
  end

  module Plugin
    # What a plugin reaches the screen with. Every registration leaves its
    # disposer with the plugin's context.
    class Screen
      def initialize(plugin, context, registry)
        @plugin = plugin
        @context = context
        @registry = registry
        @labels = false
      end

      # A part of a place: draws rows from the state, a width and a room, and
      # under a tool result from the call as well (TUI::ToolShown). Returns a
      # handle whose +changed+ asks for it to be drawn again.
      def place(place, order: 0, &draw)
        handle = @registry.slots.add(place, plugin: @plugin, order: order, &draw)
        @context.on_dispose { @registry.slots.remove(handle) }
        handle
      end

      # A whole built-in part, written for contract +version+.
      def replace(part, version:, with:) = keep(@registry.parts.replace(part, plugin: @plugin, version: version, with: with))

      def effect(point, state: nil, &draw)
        keep(@registry.effects.effect(point, plugin: @plugin, state: state, &draw))
      end

      def restyle(point, colors: nil, period: nil)
        keep(@registry.effects.restyle(point, plugin: @plugin, colors: colors, period: period))
      end

      def without(point) = keep(@registry.effects.off(point, plugin: @plugin))

      def art(point, **picture) = keep(@registry.effects.art(point, plugin: @plugin, **picture))

      # Shows +text+ where the model in use is named, for a plugin that knows
      # better than the program which model answers; nil shows the model again.
      def label_model(text)
        @context.on_dispose { @registry.label_model(@plugin, nil) } unless @labels
        @labels = true
        @registry.label_model(@plugin, text)
        nil
      end

      private

      def keep(remover)
        @context.on_dispose { remover.call }
        nil
      end
    end
  end
end
