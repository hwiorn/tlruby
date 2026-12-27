# frozen_string_literal: true

require "json"

# Checks a message against the official ACP v1 schema (test/fixtures/acp).
# It covers the JSON Schema keywords that file uses and raises on any other,
# so a keyword is never passed over. It is stricter than the schema in one way:
# a field the schema does not declare is a failure, which catches a misspelled
# optional field.
class ACPSchema
  PATH = File.expand_path("../fixtures/acp/schema-v1.json", __dir__)
  # Say nothing about whether a value is valid.
  ANNOTATIONS = %w[$schema $defs title description default format discriminator deprecated].freeze
  KEYWORDS = %w[$ref type properties required additionalProperties const enum anyOf oneOf allOf items
                minimum maximum minLength not unevaluatedProperties].freeze
  # What each method tlruby sends or answers must look like.
  SENT = { "session/update" => "SessionNotification",
           "session/request_permission" => "RequestPermissionRequest" }.freeze
  ANSWERED = { "initialize" => "InitializeResponse", "session/new" => "NewSessionResponse",
               "session/load" => "LoadSessionResponse",
               "session/set_config_option" => "SetSessionConfigOptionResponse",
               "session/prompt" => "PromptResponse" }.freeze

  def initialize(schema = JSON.parse(File.read(PATH)))
    @definitions = schema.fetch("$defs")
  end

  # What is wrong with +message+, a message tlruby sent. +asked+ is the method
  # of the request it answers, if it answers one.
  def problems(message, asked: nil)
    return ["not a JSON-RPC 2.0 object"] unless message.is_a?(Hash) && message["jsonrpc"] == "2.0"
    return sent_problems(message) if message.key?("method")

    answer_problems(message, asked)
  end

  def errors(name, value) = check(@definitions.fetch(name), value, name)

  private

  def sent_problems(message)
    name = SENT[message["method"]]
    return ["tlruby may not send #{message["method"]}"] unless name

    expected = message["method"] == "session/request_permission" ? %w[id jsonrpc method params] : %w[jsonrpc method params]
    return ["keys #{message.keys.sort}"] unless message.keys.sort == expected

    errors(name, message["params"])
  end

  def answer_problems(message, asked)
    return ["a response without an id"] unless message.key?("id")

    case message.keys.sort
    when %w[error id jsonrpc] then errors("Error", message["error"])
    when %w[id jsonrpc result]
      name = ANSWERED[asked]
      name ? errors(name, message["result"]) : ["a result for #{asked.inspect}, which has none"]
    else ["keys #{message.keys.sort}"]
    end
  end

  def check(schema, value, path)
    failures = plain(schema, value, path)
    failures.concat(undeclared(schema, value, path)) if failures.empty?
    failures
  end

  def plain(schema, value, path)
    return [] if schema == true
    return ["#{path}: nothing is allowed here"] if schema == false

    unknown = schema.keys - KEYWORDS - ANNOTATIONS - schema.keys.grep(/\Ax-/)
    raise "the schema uses #{unknown.join(", ")}, which this checker does not know" unless unknown.empty?

    [*reference(schema, value, path), *kind(schema, value, path), *equality(schema, value, path),
     *bounds(schema, value, path), *members(schema, value, path), *combined(schema, value, path)]
  end

  def reference(schema, value, path)
    schema["$ref"] ? plain(@definitions.fetch(schema["$ref"].delete_prefix("#/$defs/")), value, path) : []
  end

  def kind(schema, value, path)
    types = Array(schema["type"])
    return [] if types.empty? || types.any? { |type| type?(type, value) }

    ["#{path}: #{value.inspect[0, 80]} is not #{types.join(" or ")}"]
  end

  def type?(type, value)
    case type
    when "object" then value.is_a?(Hash)
    when "array" then value.is_a?(Array)
    when "string" then value.is_a?(String)
    when "integer" then value.is_a?(Integer)
    when "number" then value.is_a?(Numeric)
    when "boolean" then [true, false].include?(value)
    when "null" then value.nil?
    else raise "unknown type #{type}"
    end
  end

  def equality(schema, value, path)
    failures = []
    failures << "#{path}: #{value.inspect} is not #{schema["const"].inspect}" if schema.key?("const") && value != schema["const"]
    failures << "#{path}: #{value.inspect} is not one of #{schema["enum"]}" if schema["enum"] && !schema["enum"].include?(value)
    failures
  end

  def bounds(schema, value, path)
    failures = []
    if value.is_a?(Numeric)
      failures << "#{path}: below #{schema["minimum"]}" if schema["minimum"] && value < schema["minimum"]
      failures << "#{path}: above #{schema["maximum"]}" if schema["maximum"] && value > schema["maximum"]
    end
    failures << "#{path}: too short" if value.is_a?(String) && value.length < schema.fetch("minLength", 0)
    failures
  end

  def members(schema, value, path)
    case value
    when Hash then object(schema, value, path)
    when Array
      return [] unless schema["items"]

      value.each_with_index.flat_map { |item, index| plain(schema["items"], item, "#{path}[#{index}]") }
    else []
    end
  end

  def object(schema, value, path)
    failures = (schema.fetch("required", []) - value.keys).map { |name| "#{path}: #{name} is missing" }
    properties = schema.fetch("properties", {})
    value.each do |name, member|
      if properties.key?(name)
        failures.concat(plain(properties[name], member, "#{path}.#{name}"))
      elsif schema.key?("additionalProperties")
        failures.concat(plain(schema["additionalProperties"], member, "#{path}.#{name}"))
      end
    end
    failures
  end

  def combined(schema, value, path)
    failures = schema.fetch("allOf", []).flat_map { |part| plain(part, value, path) }
    failures << "#{path}: matches what it must not" if schema.key?("not") && plain(schema["not"], value, path).empty?
    failures.concat(any_of(schema["anyOf"], value, path)) if schema["anyOf"]
    failures.concat(one_of(schema["oneOf"], value, path)) if schema["oneOf"]
    failures
  end

  def any_of(branches, value, path)
    tried = branches.map { |branch| plain(branch, value, path) }
    tried.any?(&:empty?) ? [] : ["#{path}: matches no alternative (#{tried.min_by(&:size).join("; ")})"]
  end

  def one_of(branches, value, path)
    tried = branches.map { |branch| plain(branch, value, path) }
    matched = tried.count(&:empty?)
    return [] if matched == 1

    ["#{path}: matches #{matched} of the alternatives (#{tried.min_by(&:size).join("; ")})"]
  end

  # The fields no part of the schema that applies to +value+ declares.
  def undeclared(schema, value, path)
    case value
    when Array
      items = parts(schema, value).filter_map { |part| part["items"] }
      value.each_with_index.flat_map do |item, index|
        items.flat_map { |one| undeclared(one, item, "#{path}[#{index}]") }
      end
    when Hash then undeclared_members(parts(schema, value), value, path)
    else []
    end
  end

  def undeclared_members(applying, value, path)
    declared = applying.flat_map { |part| part.fetch("properties", {}).keys }.uniq
    # An object the schema describes no field of, such as rawInput, is free.
    return [] if declared.empty?

    value.flat_map do |name, member|
      next ["#{path}: #{name} is not a field of the schema"] unless declared.include?(name)

      applying.filter_map { |part| part.dig("properties", name) }
              .flat_map { |one| undeclared(one, member, "#{path}.#{name}") }
    end
  end

  # +schema+ and every schema it pulls in that +value+ matches.
  def parts(schema, value)
    return [] unless schema.is_a?(Hash)

    nested = schema.fetch("allOf", []) +
             (schema.fetch("anyOf", []) + schema.fetch("oneOf", [])).select { |branch| plain(branch, value, "").empty? }
    nested << @definitions.fetch(schema["$ref"].delete_prefix("#/$defs/")) if schema["$ref"]
    [schema, *nested.flat_map { |part| parts(part, value) }]
  end
end
