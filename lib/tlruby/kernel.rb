# frozen_string_literal: true

require_relative "plugin"

module TLRuby
  # The core that loads plugins. A plugin has a +name+ and an +apply(context)+;
  # the built-in features are plugins too.
  class Kernel
    class PluginError < StandardError
    end

    # @dynamic failures, reporter
    attr_reader :failures
    # Takes errors to the error log, nil where there is none.
    attr_reader :reporter

    def initialize(warnings: $stderr, reporter: nil)
      @warnings = warnings
      @reporter = reporter
      @tools = {}
      @hooks = {}
      @services = {}
      @loaded = {}
      @failures = []
    end

    def load(plugin)
      name = plugin.name
      raise PluginError, "a plugin needs a name" if name.strip.empty?
      raise PluginError, "plugin #{name} is already loaded" if @loaded.key?(name)

      context = Plugin::Context.new(@tools, @hooks, @services, owner: name, reporter: @reporter)
      apply(plugin, context)
      @loaded[name] = context
    end

    # Returns whether the plugin was loaded.
    def unload(name)
      context = @loaded[name]
      return false unless context

      dependents = @loaded.filter_map { |other, its| other if other != name && its.injects?(context.provided) }
      raise PluginError, "plugin #{name} is needed by #{dependents.join(", ")}" unless dependents.empty?

      @loaded.delete(name)
      release(name, context)
      true
    end

    def service(name)
      raise PluginError, "there is no service named #{name}" unless @services.key?(name)

      @services[name]
    end

    def tools = @tools.values

    def plugins = @loaded.keys

    def emit(event, payload)
      # A copy, so a hook may load or unload plugins.
      @hooks.fetch(event, []).dup.each { |hook| hook.call(payload) }
    end

    private

    # Writes down why a plugin did not load. Returns where, to go after the
    # reason: a built-in plugin's reason is what the user set, and says enough.
    def logged(plugin, error)
      reporter = @reporter or return ""

      entry = reporter.record("plugin.load", error, handled: "did not load the plugin", plugin: plugin.name)
      own = plugin.class.name.to_s.start_with?("TLRuby::")
      own || !entry.written ? "" : " (details in #{reporter.log.shown_path})"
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
