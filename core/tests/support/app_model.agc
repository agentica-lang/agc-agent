## A small model of the OpenCode app's reducer (`packages/client/src/solid/data.ts`, 2.5.1): what it makes of the frames
## of `GET /api/event` and of a read of the messages, for the assistant messages and their parts, so a test compares
## what the app shows after a stream with what it shows after a read. Only what the app does with the frames of a turn:
## the rest is dropped.

## One part as the app holds it: `kind` is text, reasoning or tool; a tool has its `id`, `name`, `status`, `input` (the
## JSON text) and the `result` (its text or its error message).
struct Part
  kind: String
  text: String = ""
  id: String = ""
  name: String = ""
  status: String = ""
  input: String = ""
  result: String = ""
end

struct Message
  id: String
  parts: List[Part] = []
  finish: String = ""
  error: String = ""
  completed: Bool = false
end

## The app's messages and the parts whose stream it follows (`streaming`: the message, the kind and the ordinal).
struct App
  messages: List[Message] = []
  streaming: List[String] = []
end

def text_of(json: JSON.Value, key: String) -> String = JSON.string(field(json, key)).unwrap_or("")

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def items_of(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(items) -> items
    _ -> []
  end
end

## The app after a frame (the whole envelope of the event).
def apply(app: App, event: JSON.Value) -> App
  data = field(event, "data")
  id = text_of(data, "assistantMessageID")
  case text_of(event, "type")
    "session.step.started" -> started(app, id)
    "session.step.ended" -> edited(app, id, ->(m) { m.with(completed: true, finish: text_of(data, "finish")) })
    "session.step.failed" ->
      error_type = text_of(field(data, "error"), "type")
      edited(app, id, ->(m) { m.with(completed: true, finish: "error", error: error_type) })
    "session.text.started" -> opened(app, id, "text", data)
    "session.reasoning.started" -> opened(app, id, "reasoning", data)
    "session.text.delta" -> extended(app, id, "text", data)
    "session.reasoning.delta" -> extended(app, id, "reasoning", data)
    "session.text.ended" -> ended(app, id, "text", data)
    "session.reasoning.ended" -> ended(app, id, "reasoning", data)
    "session.tool.input.started" ->
      tool = Part(kind: "tool", id: text_of(data, "id"), name: text_of(data, "name"), status: "streaming")
      edited(app, id, ->(m) { m.with(parts: m.parts.push(tool)) })
    "session.tool.input.ended" -> tooled(app, id, data, "streaming", ->(p) { p.with(input: text_of(data, "text")) })
    "session.tool.called" ->
      tooled(app, id, data, "", ->(p) { p.with(status: "running", input: JSON.encode(field(data, "input"))) })
    "session.tool.success" ->
      tooled(app, id, data, "running", ->(p) { p.with(status: "completed", result: content_text(data)) })
    "session.tool.failed" ->
      tooled(
        app,
        id,
        data,
        "open",
        ->(p) { p.with(status: "error", result: text_of(field(data, "error"), "message")) },
      )
    _ -> app
  end
end

## The app after it read the messages of a session: they replace what it held, and it follows no stream.
def read(messages: JSON.Value) -> App
  App(
    messages: items_of(messages)
      .select { |item| text_of(item, "type") == "assistant" }
      .map { |item| message_of(item) },
  )
end

## The same parts as strings, to compare: `kind` and what the app shows of it.
def shown(app: App) -> List[String] = app.messages.map { |message| show(message) }

private

def show(message: Message) -> String
  parts = message.parts.map { |part| part_text(part) }.join("|")
  "#{message.id} #{message.finish} #{message.error} [#{parts}]"
end

def part_text(part: Part) -> String
  return "#{part.kind}:#{part.text}" if part.kind != "tool"

  "tool:#{part.id}:#{part.name}:#{part.status}:#{part.input}:#{part.result}"
end

def content_text(data: JSON.Value) -> String
  items_of(field(data, "content")).map { |item| text_of(item, "text") }.join("")
end

def message_of(item: JSON.Value) -> Message
  parts = items_of(field(item, "content")).map { |part| part_of(part) }
  Message(
    id: text_of(item, "id"),
    parts: parts,
    finish: text_of(item, "finish"),
    error: text_of(field(item, "error"), "type"),
    completed: true,
  )
end

def part_of(part: JSON.Value) -> Part
  kind = text_of(part, "type")
  return Part(kind: kind, text: text_of(part, "text")) if kind != "tool"

  state = field(part, "state")
  status = text_of(state, "status")
  result = text_of(field(state, "error"), "message")
  if status == "completed"
    result = content_text(state)
  end

  Part(
    kind: "tool",
    id: text_of(part, "id"),
    name: text_of(part, "name"),
    status: status,
    input: JSON.encode(field(state, "input")),
    result: result,
  )
end

def key_of(id: String, kind: String, data: JSON.Value) -> String
  "#{id}:#{kind}:#{JSON.int(field(data, "ordinal")).unwrap_or(0)}"
end

def position(app: App, id: String) -> Optional[Int]
  for at in (0...app.messages.size).to_a
    return some(at) if app.messages[at].id == id
  end

  none
end

def edited(app: App, id: String, change: Fn[Message, Message]) -> App
  case position(app, id)
    some(at) -> app.with(messages: app.messages.set(at, change.call(app.messages[at])))
    none -> app
  end
end

def started(app: App, id: String) -> App
  case position(app, id)
    some(at) -> app.with(messages: app.messages.set(at, Message(id: id)))
    none ->
      closed = app.messages.map { |m| m }
      for at in (0...closed.size).to_a
        if closed[at].id != id and not closed[at].completed
          closed = closed.set(at, closed[at].with(completed: true))
        end
      end

      app.with(messages: closed.push(Message(id: id)))
  end
end

def opened(app: App, id: String, kind: String, data: JSON.Value) -> App
  return app if position(app, id).none?

  edited(app, id, ->(m) { m.with(parts: m.parts.push(Part(kind: kind))) }).with(
    streaming: app.streaming.push(key_of(id, kind, data)),
  )
end

# The latest part of the kind.
def last_of(message: Message, kind: String) -> Optional[Int]
  at = message.parts.size - 1
  while at >= 0
    return some(at) if message.parts[at].kind == kind

    at = at - 1
  end

  none
end

def extended(app: App, id: String, kind: String, data: JSON.Value) -> App
  following = app.streaming.include?(key_of(id, kind, data))
  piece = text_of(data, "delta")
  edited(
    app,
    id,
    ->(m) {
      case last_of(m, kind)
        some(at) if following or not m.parts[at].text.empty? ->
          m.with(parts: m.parts.set(at, m.parts[at].with(text: "#{m.parts[at].text}#{piece}")))
        _ -> m
      end
    },
  )
end

def ended(app: App, id: String, kind: String, data: JSON.Value) -> App
  key = key_of(id, kind, data)
  full = text_of(data, "text")
  edited(
    app,
    id,
    ->(m) {
      case last_of(m, kind)
        some(at) -> m.with(parts: m.parts.set(at, m.parts[at].with(text: full)))
        none -> m
      end
    },
  ).with(streaming: app.streaming.select { |open| open != key })
end

# The call with the id of the frame, when its status is `needs` ("" any, "open" streaming or running).
def tooled(app: App, id: String, data: JSON.Value, needs: String, change: Fn[Part, Part]) -> App
  call = text_of(data, "id")
  edited(app, id, ->(m) { changed_call(m, call, needs, change) })
end

def changed_call(message: Message, call: String, needs: String, change: Fn[Part, Part]) -> Message
  at = message.parts.size - 1
  while at >= 0
    part = message.parts[at]
    if part.kind == "tool" and part.id == call
      return message if not ready?(part, needs)

      return message.with(parts: message.parts.set(at, change.call(part)))
    end

    at = at - 1
  end

  message
end

def ready?(part: Part, needs: String) -> Bool
  return part.status == "streaming" or part.status == "running" if needs == "open"

  needs.empty? or part.status == needs
end
