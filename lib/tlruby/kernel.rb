# frozen_string_literal: true

require_relative "plugin"

module TLRuby
  # The core that loads plugins. A plugin has a +name+ and an +apply(context)+;
  # the built-in features are plugins too.
  class Kernel
    class PluginError < StandardError
    end

    # @dynamic failures, reporter, registry
    attr_reader :failures
    # Takes errors to the error log, nil where there is none.
    attr_reader :reporter
    # The hooks, places, parts and effects that plugins registered.
    attr_reader :registry

    def initialize(warnings: $stderr, reporter: nil, registry: nil)
      @warnings = warnings
      @reporter = reporter
      @tools = {}
      @registry = registry || Registry.new(->(where, owner, text, error, data) { told(where, owner, text, error, data) })
      @services = {}
      @loaded = {}
      @failures = []
    end

    def load(plugin)
      name = plugin.name
      raise PluginError, "a plugin needs a name" if name.strip.empty?
      raise PluginError, "plugin #{name} is already loaded" if @loaded.key?(name)

      context = Plugin::Context.new(@tools, @registry, @services, owner: name, reporter: @reporter)
      @registry.built_in(name) if own?(plugin)
      apply(plugin, context)
      @loaded[name] = context
    end

    def dependents(name)
      context = @loaded[name] or return []

      @loaded.filter_map { |other, its| other if other != name && its.injects?(context.provided) }
    end

    # Returns whether the plugin was loaded.
    def unload(name)
      context = @loaded[name]
      return false unless context

      dependents = self.dependents(name)
      raise PluginError, "plugin #{name} is needed by #{dependents.join(", ")}" unless dependents.empty?

      @loaded.delete(name)
      release(name, context)
      @registry.forget(name)
      true
    end

    def service?(name) = @services.key?(name)

    def service(name)
      raise PluginError, "there is no service named #{name}" unless service?(name)

      @services[name]
    end

    def tools = @tools.values.sort_by(&:name)

    def plugins = @loaded.keys

    def emit(event, payload) = @registry.hooks.emit(event, payload)

    private

    def own?(plugin) = plugin.class.name.to_s.start_with?("TLRuby::")

    # What a hook, a place or an effect of a plugin did wrong, once.
    def told(where, owner, text, error, data)
      reporter = @reporter or return @warnings.puts("Plugin #{owner}: #{text}")

      problem = Watch::Problem.new(text)
      problem.set_backtrace(error&.backtrace || ["#{owner}: #{text}"])
      reporter.report(where, problem, handled: "did not use what the plugin gave", plugin: owner,
                                      data: data ? { given: data } : {})
    end

    # Writes down why a plugin did not load. Returns where, to go after the
    # reason: a built-in plugin's reason is what the user set, and says enough.
    def logged(plugin, error)
      reporter = @reporter or return ""

      entry = reporter.record("plugin.load", error, handled: "did not load the plugin", plugin: plugin.name)
      own?(plugin) || !entry.written ? "" : " (details in #{reporter.log.shown_path})"
    end

    # Takes back what a plugin registered when it does not finish loading.
    def apply(plugin, context)
      applied = false
      begin
        plugin.apply(context)
        applied = true
      rescue StandardError => error
        place = logged(plugin, error)
        raise PluginError, "plugin #{plugin.name} failed to load: #{error.message}#{place}"
      ensure
        release(plugin.name, context) unless applied
      end
    end

    def release(name, context)
      context.dispose.each do |error|
        @reporter&.record("plugin.release", error, handled: "kept releasing the rest", plugin: name)
        failure = "plugin #{name} did not release everything: #{error.class}: #{error.message}"
        @failures << failure
        @warnings.puts(failure)
      end
    end
  end
end
