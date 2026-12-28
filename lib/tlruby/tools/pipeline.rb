# frozen_string_literal: true

# The steps of a tool call, the error texts and the argument coercion are adapted
# from Pi (packages/agent/src/agent-loop.ts, packages/ai/src/utils/validation.ts
# and packages/schema/src/coerce.ts at 9d2e941), MIT License,
# Copyright (c) 2026 Earendil Inc. See NOTICE.

require "async"
require_relative "file_history"
require "json"
require_relative "../on_demand"
require_relative "../llm/message"
require_relative "../pi_hooks"
require_relative "file_queue"
require_relative "spill"
require_relative "policy"

module TLRuby
  module Tools
    class Result
      # Execution evidence inside this process, never taken from result text or details.
      # @dynamic spool, spool=, status, status=
      attr_accessor :spool, :status
      # @dynamic work, work=
      attr_accessor :work
      # @dynamic page, page=
      attr_accessor :page
      # @dynamic touched, touched=
      attr_accessor :touched
      # @dynamic content, details, is_error
      attr_reader :content, :details, :is_error

      # Hooks see the public payload, never proof of a read or capture.
      def visible = Result.new(content, details: details, is_error: is_error)

      def self.text(text, details: {}, is_error: false)
        new([LLM::Text.new(text)], details: details, is_error: is_error)
      end

      def initialize(content, details: {}, is_error: false)
        @content = content
        @details = details
        @is_error = is_error
      end
    end

    # Checks the keywords type, properties, required, items, enum and
    # additionalProperties. Other keywords are left to the tool.
    module Arguments
      class Invalid < StandardError
      end

      NUMBER = /\A\s*[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?\s*\z/

      # The arguments to run with: a coerced copy, so the call in the
      # transcript stays as the model sent it.
      def self.validate(schema, call)
        if (problem = call.arguments_error)
          raise Invalid, "Invalid arguments for tool \"#{call.name}\": #{problem}"
        end

        value = coerce(schema, Marshal.load(Marshal.dump(call.arguments)))
        found = errors(schema, value)
        return value if found.empty?

        raise Invalid, "Validation failed for tool \"#{call.name}\":\n#{found.join("\n")}\n\n" \
                       "Received arguments:\n#{JSON.pretty_generate(call.arguments)}"
      end

      # What cannot be coerced is left as it is, for the check to report.
      def self.coerce(schema, value)
        return value unless schema.is_a?(Hash)

        types = Array(schema["type"])
        value = convert(types.first, value) if types.size < 2
        if types.size > 1 && types.none? { |type| type?(type, value) }
          value = types.lazy.map { |type| convert(type, value) }.find { |made| types.any? { type?(_1, made) } } || value
        end
        coerce_members(schema, value)
      end

      def self.coerce_members(schema, value)
        case value
        when Hash then coerce_object(schema, value)
        when Array then value.map { |item| coerce(schema["items"], item) }
        else value
        end
      end

      # A null in an optional property that does not take one means "omitted".
      def self.coerce_object(schema, value)
        properties = schema["properties"] || {}
        required = schema["required"] || []
        made = {} #: Hash[String, untyped] # untyped: parsed JSON, see coerce
        value.each do |name, member|
          property = properties.fetch(name) { schema["additionalProperties"] }
          next if member.nil? && !required.include?(name) && !errors(property, member).empty?

          made[name] = coerce(property, member)
        end
        made
      end

      def self.convert(type, value)
        case type
        when "string" then to_text(value)
        when "number" then to_number(value)
        when "integer" then to_number(value).then { |number| number.is_a?(Numeric) ? number.to_int : number }
        when "boolean" then to_boolean(value)
        when "null" then to_null(value)
        when "array" then value.is_a?(Array) ? value : [value]
        else value
        end
      end

      def self.to_text(value)
        case value
        when nil then "null"
        when true, false, Integer then value.to_s
        when Float then value == value.to_i ? value.to_i.to_s : value.to_s
        else value
        end
      end

      def self.to_number(value)
        case value
        when nil, false then 0
        when true then 1
        when NUMBER then value.match?(/[.eE]/) ? Float(value) : Integer(value, 10)
        when /\Atrue\z/i then 1
        when /\Afalse\z/i then 0
        else value
        end
      end

      def self.to_boolean(value)
        case value
        when nil, 0, "0", /\Afalse\z/i then false
        when 1, "1", /\Atrue\z/i then true
        else value
        end
      end

      def self.to_null(value)
        [false, 0, "", "0", "null", "undefined"].include?(value) ? nil : value
      end

      # One line for each thing wrong, with the dotted path the model sees.
      def self.errors(schema, value, path = [])
        return [line(path, "no value is allowed here")] if schema == false
        return [] unless schema.is_a?(Hash)

        types = Array(schema["type"])
        unless types.empty? || types.any? { |type| type?(type, value) }
          return [line(path, "expected #{types.join(" or ")}, got #{type_name(value)}")]
        end

        found = [] #: Array[String]
        choices = schema["enum"]
        found << line(path, "expected one of #{JSON.generate(choices)}") if choices && !choices.include?(value)
        case value
        when Hash then found.concat(object_errors(schema, value, path))
        when Array
          value.each_with_index { |item, index| found.concat(errors(schema["items"], item, [*path, index.to_s])) }
        end
        found
      end

      def self.object_errors(schema, value, path)
        properties = schema["properties"] || {}
        missing = (schema["required"] || []).reject { |name| value.key?(name) }
        found = missing.map { |name| line([*path, name], "missing") }
        value.each do |name, member|
          property = properties.fetch(name) { schema["additionalProperties"] }
          found.concat(errors(property, member, [*path, name]))
        end
        found
      end

      def self.type?(type, value)
        case type
        when "string" then value.is_a?(String)
        when "number" then value.is_a?(Numeric)
        when "integer" then value.is_a?(Integer) || (value.is_a?(Float) && (value % 1).zero?)
        when "boolean" then value == true || value == false
        when "null" then value.nil?
        when "array" then value.is_a?(Array)
        when "object" then value.is_a?(Hash)
        else false
        end
      end

      def self.type_name(value)
        case value
        when nil then "null"
        when Array then "array"
        when Hash then "object"
        when String then "string"
        when true, false then "boolean"
        when Integer then "integer"
        else type?("integer", value) ? "integer" : "number"
        end
      end

      def self.line(path, message) = "  - #{path.empty? ? "root" : path.join(".")}: #{message}"
    end

    # Runs a tool call: the arguments are checked, the tool_call hooks decide,
    # the tool runs and the tool_result hooks see what it answered.
    #
    # A tool_call hook returns :allow (or nil), [:deny, reason],
    # [:ask, question] or the arguments to run with instead. A tool_execute hook
    # is given the call as its tool is about to run, and raising stops it. A
    # tool_result hook returns a Result to answer with instead, or anything else
    # to leave it.
    class Pipeline
      # @dynamic tasks, tasks=
      attr_accessor :tasks

      BLOCKED = "Tool execution was blocked"

      class Prepared
        # @dynamic call, tool, arguments, changed_path, permit
        attr_reader :call, :tool, :arguments, :changed_path, :permit

        def initialize(call:, tool:, arguments:, changed_path:, permit: nil)
          @call = call
          @tool = tool
          @arguments = arguments
          @changed_path = changed_path
          @permit = permit
        end
      end

      class Outcome
        # @dynamic call, result
        attr_reader :call, :result

        def initialize(call:, result:)
          @call = call
          @result = result
        end
      end

      class Plugin
        def initialize(asker: nil)
          @asker = asker
        end

        def name = "tools"

        def apply(context)
          context.service("tools", Pipeline.new(context, asker: @asker, events: context.events))
        end
      end

      # @dynamic policy
      attr_reader :policy

      def initialize(registry, asker: nil, reporter: nil, events: PiHooks.none, policy: nil)
        @registry = registry
        @asker = asker
        @reporter = reporter
        @events = events
        @model_outputs = false
        @files = FileQueue.new
        @policy = policy
      end

      # @dynamic history
      attr_reader :history

      # @dynamic resources=
      attr_writer :resources

      def child_notes(result)
        path = result.touched
        @resources&.child_notes(path, @shown) if path && !result.is_error
      end

      def forget_notes
        @shown&.clear
      end

      # Standalone shell and search clients retain their interactive displays.
      def start_outputs
        @model_outputs = true
      end

      def start_files
        start_outputs
        @shown = {} #: Hash[String, String]
        history = @history = FileHistory.new
        tools.each do |tool|
          case tool
          when Read then tool.history = history
          end if defined?(Read)
          case tool
          when Write then tool.history = history
          end if defined?(Write)
          case tool
          when Edit then tool.history = history
          end if defined?(Edit)
        end
      end

      def tools = @registry.tools.sort_by(&:name)

      def call(tool_call, signal: nil, &on_update)
        prepared = prepare(tool_call, signal: signal)
        prepared.is_a?(Result) ? prepared : execute(prepared, signal: signal, &on_update)
      end

      # Everything before the tool runs. A Result is the answer of a call that
      # will not run.
      def prepare(tool_call, signal: nil)
        return refusal("Operation aborted") if signal&.aborted?

        found = tools.find { |tool| tool.name == tool_call.name }
        return refusal("Tool #{tool_call.name} not found") unless found

        tool = found #: _Runnable
        call = traced("tool.prepare", tool, tool_call.arguments) { prepared_call(tool, tool_call) }
        tool.validate_job(call.arguments, @tasks) if defined?(Bash) && Bash === tool
        gated = gate(tool_call, @events.tool_arguments(tool_call, Arguments.validate(tool.parameters, call)))
        return refusal("Operation aborted") if signal&.aborted?
        return gated if gated.is_a?(Result)

        arguments, questions = gated
        arguments = snapshot(tool, arguments) if @policy
        tool.validate_job(arguments, @tasks) if defined?(Bash) && Bash === tool
        path = traced("tool.prepare", tool, arguments) { tool.changed_path(arguments) }
        # What every layer from here on sees: the call as it is to run.
        final = LLM::ToolCall.new(id: tool_call.id, name: tool_call.name, arguments: arguments).freeze
        return refusal(Policy::FORBIDDEN) if @policy&.forbidden?(path)

        questions.concat(@events.command("tool_call", "PreToolUse", subject: final.name, signal: signal,
                                         fields: { tool_name: final.name, tool_input: arguments, tool_use_id: final.id }))
        refused = ask(questions, final, signal)
        return refused if refused

        permit = @policy&.permit(final, path, signal: signal)
        return refusal(permit) if permit.is_a?(String)
        return refusal("Operation aborted") if signal&.aborted?

        Prepared.new(call: final, tool: tool, arguments: arguments, changed_path: path && FileQueue.key(path),
                     permit: permit)
      rescue StandardError, ScriptError, SystemStackError => error
        refusal(error.message)
      end

      # Calls that change the same file run one after another, in the order
      # they were started.
      def execute(prepared, signal: nil, &on_update)
        result = one_at_a_time(prepared.changed_path) do
          next refusal("Operation aborted") if signal&.aborted?
          next refusal(Policy::CHANGED) unless held?(prepared)

          case (tool = prepared.tool)
          when Spill::Source then tool.capture_output = true if @model_outputs
          end
          original = run(prepared, signal, &on_update)
          work = original.work
          output = original.spool
          shown = Spill.text(original.content) if output
          reviewed = review(prepared, original)
          if output && (!reviewed.equal?(original) || shown != Spill.text(reviewed.content))
            output.discard
            reviewed = Result.new(reviewed.content, details: reviewed.details, is_error: reviewed.is_error)
          end
          reviewed = reviewed.dup if reviewed.frozen? && reviewed.work != work
          reviewed.work = work unless reviewed.work == work
          reviewed
        end
        sent = sendable(prepared, result, signal)
        unless sent.equal?(result)
          result.spool&.discard
          sent.work = result.work
        end
        return sent if !@model_outputs && trusted?(prepared.tool)

        Spill.bound(sent, signal)
      end

      private

      # A private frozen copy of what the hooks left, checked again: what is
      # permitted is what runs.
      def snapshot(tool, arguments)
        found = Arguments.errors(tool.parameters, arguments)
        raise Arguments::Invalid, "Validation failed for tool \"#{tool.name}\":\n#{found.join("\n")}" unless found.empty?

        deep_freeze(Marshal.load(Marshal.dump(arguments)))
      end

      def deep_freeze(value)
        value.tap do |held|
          case held
          when Hash then held.each_value { |item| deep_freeze(item) }
          when Array then held.each { |item| deep_freeze(item) }
          end
        end.freeze
      end

      def held?(prepared)
        permit = prepared.permit
        permit.nil? || @policy&.holds?(permit) == true
      end

      # Runs a tool's own code and writes down what it raises unless the model is
      # to expect it. What a hook raises is written where the hook is registered.
      def traced(where, tool, arguments)
        yield
      rescue StandardError, ScriptError, SystemStackError => error
        unless expected?(tool, error)
          @reporter&.report(where, error, handled: "returned the error to the model", data: { arguments: arguments })
        end
        raise
      end

      # A file that is not there or a text not found is an answer, not a fault,
      # of a tool of tlruby's own.
      def expected?(tool, error)
        return false unless tool.class.name.to_s.start_with?("TLRuby::Tools::")

        error.instance_of?(RuntimeError) || error.is_a?(SystemCallError) || error.class.name.to_s.end_with?("::Invalid")
      end

      # The call as the schema should see it. A tool may first mend the shapes
      # models send, with +prepare_arguments+.
      def prepared_call(tool, call)
        return call if call.arguments_error || !tool.respond_to?(:prepare_arguments)

        mender = tool #: _Preparing
        LLM::ToolCall.new(id: call.id, name: call.name, arguments: mender.prepare_arguments(call.arguments))
      end

      # nil when every question of a plugin was answered with yes. An asker that
      # refuses may say why.
      def ask(questions, call, signal)
        return nil if @policy&.bypass?

        questions.each do |question|
          return refusal("Operation aborted") if signal&.aborted?
          asker = @asker
          return refusal([question, Policy::UNASKED].join("\n")) unless asker

          answer = asker.call(question, call)
          return refusal([question, answer].grep(String).join("\n")) unless answer == true
        end
        nil
      end

      # Every hook is heard before anyone is asked, so that a denial wins. Gives
      # the arguments the hooks left and what they want asked, or the refusal.
      def gate(call, arguments)
        questions = [] #: Array[String]
        @registry.hooks("tool_call").each do |hook|
          verdict = hook.call(LLM::ToolCall.new(id: call.id, name: call.name, arguments: arguments))
          next if verdict.nil? || verdict == :allow

          if verdict.is_a?(Hash)
            arguments = verdict
            next
          end

          kind, text = verdict if verdict.is_a?(Array) && verdict.size == 2
          if kind == :deny && text.is_a?(String) then return refusal(text)
          elsif kind == :ask && text.is_a?(String) then questions << text
          else return refusal("A tool_call hook returned an unknown verdict: #{verdict.inspect}")
          end
        end
        blocked, arguments = @events.tool_call(call, arguments)
        return refusal(blocked) if blocked

        [arguments, questions]
      end

      # A plugin may use a built-in name. Only the native implementation can
      # issue a receipt, and wrappers cannot forward a discarded capture.
      def trusted?(tool)
        native = [(Read if defined?(Read)), (Write if defined?(Write)), (Edit if defined?(Edit)),
                  (Bash if defined?(Bash)), (Grep if defined?(Grep)), (Find if defined?(Find)), (Ls if defined?(Ls))]
        native.compact.any? { |kind| kind === tool }
      end

      def run(prepared, signal)
        running = true
        actual = nil #: Result?
        visible = nil #: Result?
        shown = nil #: String?
        accepted = false
        native = trusted?(prepared.tool)
        begin
          @registry.hooks("tool_execute").each { |hook| hook.call(prepared.call) }
          answer = @events.around_tool(prepared.call, prepared.arguments) do
            actual = traced("tool.execute", prepared.tool, prepared.arguments) do
              as_running(prepared.call, signal) do
                execute_tool(prepared, signal) do |partial|
                  # What a tool reports after it has answered is dropped.
                  yield partial if running && block_given?
                end
              end
            end
            next actual unless native && actual.is_a?(Result)

            shown = Spill.text(actual.content) if actual.spool
            visible = actual.visible
          end
          # A plugin's tool may break its contract, which must not end the run.
          return refusal("Tool #{prepared.call.name} returned no result") unless answer.is_a?(Result)
          if actual && answer.equal?(visible) && (!shown || shown == Spill.text(answer.content))
            accepted = true
            return actual
          end

          clean = Result.new(answer.content, details: answer.details, is_error: answer.is_error)
          clean.work = actual&.work if native
          clean
        rescue StandardError, ScriptError, SystemStackError => error
          refusal(error.message)
        ensure
          running = false
          actual.spool&.discard if native && actual.is_a?(Result) && !accepted
        end
      end

      # A hook or a wait can redirect an approved name. Give only the built-in
      # writers a check they can repeat on their own thread at publication.
      def execute_tool(prepared, signal, &update)
        tool = prepared.tool
        if @tasks && defined?(Bash) && Bash === tool
          return tool.execute(prepared.arguments, signal: signal, tasks: @tasks, call_id: prepared.call.id, &update)
        end

        permit = prepared.permit
        if permit && permit.path
          recheck = lambda do |path|
            raise Policy::CHANGED unless path == permit.path && held?(prepared)
          end
          return tool.execute(prepared.arguments, signal: signal, recheck: recheck) if defined?(Write) && Write === tool
          return tool.execute(prepared.arguments, signal: signal, recheck: recheck) if defined?(Edit) && Edit === tool
        end
        tool.execute(prepared.arguments, signal: signal, &update)
      end

      # Tells the policy which call a question from inside the tool belongs to.
      def as_running(call, signal, &block)
        policy = @policy
        policy ? policy.with_call(call, signal, &block) : block.call
      end

      # What the hooks changed is rid of keys, as the output of a command is.
      def review(prepared, result)
        call = prepared.call
        public_result = result.visible
        reviewed = @registry.hooks("tool_result").reduce(public_result) do |current, hook|
          replacement = hook.call(Outcome.new(call: call, result: current))
          replacement.is_a?(Result) ? replacement : current
        end
        final = @events.tool_result(call, prepared.arguments, reviewed)
        return result if final.equal?(public_result)

        Result.new(PiHooks::Values.masked(final.content), details: final.details, is_error: final.is_error)
      rescue StandardError, ScriptError, SystemStackError => error
        refusal(error.message)
      end

      # Every image a tool or a hook gave back, made fit to send. Done after
      # the file's turn, so another call of the same file does not wait for it.
      def sendable(prepared, result, signal)
        content = traced("tool.image", prepared.tool, prepared.arguments) do
          Image.within_limits(result.content, signal: signal)
        end
        return result if content == result.content

        Result.new(content, details: result.details, is_error: result.is_error)
      rescue StandardError, ScriptError, SystemStackError => error
        refusal(error.message)
      end

      def one_at_a_time(path, &block)
        path ? @files.hold(path, &block) : block.call
      end

      def refusal(text)
        result = Result.text(text.empty? ? BLOCKED : Hooks.masked(text), is_error: true)
        @model_outputs ? Spill.bound(result) : result
      end
    end
  end
end
