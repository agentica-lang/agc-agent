## The helpers the wires share: the request body, the JSON of a reply and a tool call's arguments. Pure.

import Types from "types"

## A bigger magnitude than this is not a number a provider takes in a schema: 2^53, the largest integer a double holds.
MAX_SCHEMA_BOUND = 9007199254740992
BOUND_KEYS = ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"]

## The schema of a tool's input as a provider takes it. An `Int` or `UInt64` field's schema has the 64-bit bounds, which
## providers refuse as too large, so a bound key past MAX_SCHEMA_BOUND is left out; every other key stays.
def provider_schema(schema: JSON.Value) -> JSON.Value
  case JSON.node(schema)
    JSON.Node.Object(fields) ->
      out: Map[String, JSON.Value] = {}
      for key in fields.keys
        value = fields[key]
        if not huge_bound?(key, value)
          out = out.put(key, provider_schema(value))
        end
      end

      JSON.object(out)
    JSON.Node.Array(items) -> JSON.array(items.map { |item| provider_schema(item) })
    _ -> schema
  end
end

## `body` with the fields of `extra` put in last. An object in `extra` whose key holds an object in `body` is merged
## into it, one level deep (its own keys win), so `reasoning: {summary: "auto"}` keeps the `effort` of the request.
def merge_extra(body: Map[String, JSON.Value], extra: Map[String, JSON.Value]) -> Map[String, JSON.Value]
  merged = body
  for key in extra.keys
    value = extra[key]
    case merged.get(key)
      some(old) -> merged = merged.put(key, merge_objects(old, value))
      none -> merged = merged.put(key, value)
    end
  end

  merged
end

## `result`, or its error as a bad reply of the API (`llm.protocol`).
def protocol[T](result: Result[T]) -> Result[T]
  case result
    ok(value) -> ok(value)
    error(e) -> error("llm: bad JSON from the API: #{e.message}", kind: "llm.protocol", cause: e)
  end
end

## The value at `key` of an object, none when it is missing or null.
def json_at(json: JSON.Value, key: String) -> Optional[JSON.Value]
  case JSON.get(json, key)
    ok(value) if not JSON.null?(value) -> some(value)
    _ -> none
  end
end

## The string at `key` of an object, empty when it is missing or not a string.
def text_at(json: JSON.Value, key: String) -> String
  case json_at(json, key)
    some(value) -> JSON.string(value).unwrap_or("")
    none -> ""
  end
end

## A call of a tool with its streamed `arguments` parsed as its input. No arguments is an empty object; arguments that
## are not a JSON object are kept, with `input_error` saying why.
def tool_call(id: String, name: String, arguments: String) -> Types.ToolCall
  call = Types.ToolCall(id: id, name: name, arguments: arguments, input: JSON.object({}))
  return call if arguments.strip.empty?

  case JSON.parse(arguments)
    ok(json) if JSON.kind(json) == "object" -> call.with(input: json)
    ok(json) -> call.with(input_error: some("the arguments are a JSON #{JSON.kind(json)}, not an object"))
    error(e) -> call.with(input_error: some("the arguments are not JSON: #{e.message}"))
  end
end

## An error (`llm.unsupported`) when `request` has a custom (freeform) tool or call, which the wire of `provider` cannot
## send.
def no_custom_tools(provider: String, request: Types.Request) -> Result[Void]
  for tool in request.tools
    return unsupported(provider, tool.name) if tool.kind == Types.ToolKind.Custom
  end

  for message in request.messages
    for block in message.content
      case block
        Types.Block.ToolUse(call) if call.kind == Types.ToolKind.Custom -> return unsupported(provider, call.name)
        _ -> nil
      end
    end
  end

  ok()
end

## The value of `value` as a list: itself when present, empty when absent.
def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

## A fold of `events` over the turn `turn`.
def fold[S](turn: S, events: List[Types.Event]) -> Types.Fold[S] = Types.Fold(state: turn, events: events)

private

def unsupported(provider: String, name: String) -> Result[Void]
  error("llm: #{provider} has no custom (freeform) tools: #{name}", kind: "llm.unsupported")
end

def huge_bound?(key: String, value: JSON.Value) -> Bool
  return false if not BOUND_KEYS.include?(key)

  case JSON.node(value)
    JSON.Node.Int(bound) -> bound > MAX_SCHEMA_BOUND or bound < -MAX_SCHEMA_BOUND
    JSON.Node.BigInt(_) -> true
    JSON.Node.Float(bound) -> bound > MAX_SCHEMA_BOUND.to_f or bound < -MAX_SCHEMA_BOUND.to_f
    _ -> false
  end
end

def merge_objects(old: JSON.Value, value: JSON.Value) -> JSON.Value
  case JSON.node(old)
    JSON.Node.Object(fields) ->
      case JSON.node(value)
        JSON.Node.Object(more) ->
          out = fields
          for key in more.keys
            out = out.put(key, more[key])
          end

          JSON.object(out)
        _ -> value
      end

    _ -> value
  end
end
