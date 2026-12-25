# frozen_string_literal: true

module TLRuby
  # What a plugin is loaded with. Every registration keeps its own disposer, so
  # unloading the plugin takes back exactly what it added.
  module Plugin
    class Context
      # @dynamic provided
      attr_reader :provided

      # +owner+ is the plugin's name, which the error log is told with what one
      # of its hooks raises.
      def initialize(tools, hooks, services, owner: nil, reporter: nil)
        @tools = tools
        @hooks = hooks
        @services = services
        @owner = owner
        @reporter = reporter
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
      def tools = @tools.values

      # A copy, so a hook may load or unload plugins.
      def hooks(event) = @hooks.fetch(event, []).dup

      def hook(event, &block)
        # One lambda per registration, so the same block can be registered twice.
        entry = lambda do |payload|
          block.call(payload)
        rescue StandardError, ScriptError, SystemStackError => error
          @reporter&.report("plugin.hook", error, handled: "left it to whoever ran the hook", plugin: @owner,
                                                  data: { payload: payload })
          raise
        end
        list = (@hooks[event] ||= [])
        list << entry
        @disposers << -> { list.delete(entry) }
      end

      def service(name, object)
        raise ArgumentError, "a service named #{name} is already registered" if @services.key?(name)

        @services[name] = object
        @provided << name
        @disposers << -> { @services.delete(name) }
      end

      def inject(name)
        raise ArgumentError, "there is no service named #{name}" unless @services.key?(name)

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
