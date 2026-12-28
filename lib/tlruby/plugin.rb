# frozen_string_literal: true

require_relative "registrations"

module TLRuby
  # What a plugin is loaded with. Every registration keeps its own disposer, so
  # unloading the plugin takes back exactly what it added.
  module Plugin
    class MissingService < ArgumentError
      # @dynamic name
      attr_reader :name

      def initialize(name)
        @name = name
        super("there is no service named #{name}")
      end
    end

    class Context
      # @dynamic provided
      attr_reader :provided

      # +owner+ is the plugin's name, which the error log is told with what one
      # of its hooks raises.
      def initialize(tools, registry, services, owner:, reporter: nil)
        @tools = tools
        @registry = registry
        @services = services
        @owner = owner
        @reporter = reporter
        @drawings = {} #: Hash[Symbol, TUI::EffectSlots::drawer]
        @disposers = []
        @provided = []
        @injected = []
      end

      def tool(tool)
        name = tool.name
        raise ArgumentError, "a tool named #{name} is already registered" if @tools.key?(name)

        @tools[name] = tool
        @disposers << -> { @tools.delete(name) }
      end

      # Everything registered so far, by any plugin, for whoever runs tools.
      def tools = @tools.values.sort_by(&:name)

      # A copy, so a hook may load or unload plugins.
      def hooks(event) = @registry.hooks.observers(event)

      def hook(event, &block)
        # One lambda per registration, so the same block can be registered twice.
        entry = lambda do |payload|
          block.call(payload)
        rescue StandardError, ScriptError, SystemStackError => error
          @reporter&.report("plugin.hook", error, handled: "left it to whoever ran the hook", plugin: @owner,
                                                  data: { payload: payload })
          raise
        end
        # The pipeline takes a failure of either of these to stop the tool.
        remover = @registry.hooks.observe(event, entry, plugin: @owner, at: block.source_location,
                                                        blocks: %w[tool_call tool_execute].include?(event))
        @disposers << -> { remover.call }
      end

      def command(name, description:, &run)
        remove = @registry.commands.add(@owner, name, description, &run)
        on_dispose { remove.call }
      end

      # Names belong to this plugin. An attachment uses the screen's own clock.
      def effect(name, &draw)
        raise ArgumentError, "an effect needs a block" unless draw
        raise ArgumentError, "effect #{name} is already defined" if @drawings.key?(name)

        @drawings[name] = draw
      end

      def animate(point, effect:, state: nil)
        screen.effect(point, state: state, &@drawings.fetch(effect))
      end

      # What a plugin fills and replaces on the screen.
      def screen = @screen ||= Screen.new(@owner, self, @registry)

      # A wrapping hook: +handler+ gets the frozen value and what comes after,
      # which it may run at most once unless the point says otherwise. Without
      # +guard+ a failing or slow hook is passed over: for hooks that add or
      # adjust. With +guard+ it refuses the action: for hooks that stop
      # something, such as a permission check, a sandbox or the removal of
      # secrets. See Hooks#around.
      def around(point, order: 0, only: nil, limit: Hooks::LIMIT, guard: false, &handler)
        remover = @registry.hooks.around(point, plugin: @owner, order: order, only: only, limit: limit, guard: guard,
                                                &handler)
        on_dispose { remover.call }
      end

      # What raises the events under Pi's names.
      def events = @registry.pi

      # Pi's pi.on: hooks an event under Pi's name, with its value and answer.
      # +tool+ asks only for those tools, +guard+ makes a failure block, +limit+
      # is the seconds the hook may take.
      def on(name, tool: nil, guard: false, limit: PiHooks::TIME_LIMIT, &handler)
        remover = @registry.pi.on(name, plugin: @owner, tool: tool, guard: guard, limit: limit, &handler)
        on_dispose { remover.call }
        remover
      end

      def service(name, object)
        raise ArgumentError, "a service named #{name} is already registered" if @services.key?(name)

        @services[name] = object
        @provided << name
        @disposers << -> { @services.delete(name) }
      end

      def inject(name)
        raise MissingService.new(name) unless @services.key?(name)

        @injected << name
        @services[name]
      end

      def on_dispose(&block)
        @disposers << block
      end

      def injects?(names) = @injected.intersect?(names)

      # Runs the disposers, newest first. Returns the errors they raised.
      def dispose
        errors = [] #: Array[StandardError]
        @disposers.reverse_each do |disposer|
          disposer.call
        rescue StandardError => error
          errors << error
        end
        @disposers.clear
        errors
      end
    end
  end
end
