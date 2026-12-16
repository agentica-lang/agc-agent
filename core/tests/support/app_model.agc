## A small model of the OpenCode app's reducer (`packages/client/src/solid/data.ts`, 2.5.1): what it makes of the frames
## of `GET /api/event` and of a read of the messages, for the user, assistant and idle messages and the inbox, so a
## test compares the whole list that the app shows after a stream with what it shows after a read. It does what the
## reducer does and no more: an event for a message that the app does not hold is dropped, a part is found as the
## reducer finds it, and a frame that finds its target in another state changes nothing.

## One part as the app holds it: `kind` is text, reasoning or tool; a tool has its `id`, `name`, `status`, `input` (the
## JSON text) and the `result` (its text or its error message); `done` is a reasoning that has ended.
struct Part
  kind: String
  text: String = ""
  id: String = ""
  name: String = ""
  status: String = ""
  input: String = ""
  result: String = ""
  done: Bool = false
end

## A message of the list: `kind` is user, assistant or idle. A user message has its `text`; an assistant one its parts,
## its `finish` and the `error` type; an idle one its `outcome`. `completed` is the time that closes an assistant one.
struct Message
  id: String
  kind: String
  text: String = ""
  parts: List[Part] = []
  finish: String = ""
  error: String = ""
  completed: Bool = false
  outcome: String = ""
end

## The app's messages, the parts whose stream it follows (`streaming`: the message, the kind and the ordinal) and the
## inbox items that wait (`pending`).
struct App
  messages: List[Message] = []
  streaming: List[String] = []
  pending: List[String] = []
end

def text_of(json: JSON.Value, key: String) -> String = JSON.string(field(json, key)).unwrap_or("")

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def items_of(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(items) -> items
    _ -> []
  end
end

## The app after it sent a prompt of its own: the row it shows at once and the item that waits.
def sent(app: App, id: String, text: String) -> App = admitted(app, id, text)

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
      tooled(app, id, data, "open", ->(p) { failed_part(p, text_of(field(data, "error"), "message")) })
    "session.inbox.enqueued" ->
      admitted(app, text_of(data, "inboxID"), text_of(field(field(data, "item"), "payload"), "text"))
    "session.inbox.delivered" -> delivered(app, text_of(data, "inboxID"))
    "session.inbox.cancelled" -> retracted(app, text_of(data, "inboxID"))
    "session.execution.succeeded" -> idle(app, text_of(event, "id"), "succeeded")
    "session.execution.failed" -> idle(app, text_of(event, "id"), "failed")
    "session.execution.interrupted" -> idle(app, text_of(event, "id"), "interrupted")
    _ -> app
  end
end

## The app after it read the messages of a session: they replace what it held, and it follows no stream.
def read(messages: JSON.Value) -> App
  App(
    messages: items_of(messages)
      .select { |item| ["user", "assistant", "idle"].include?(text_of(item, "type")) }
      .map { |item| message_of(item) },
  )
end

## The same messages as strings, to compare: kind, id and what the app shows of it.
def shown(app: App) -> List[String] = app.messages.map { |message| show(message) }

private

def show(message: Message) -> String
  return "user #{message.id} #{message.text}" if message.kind == "user"

  return "idle #{message.id} #{message.outcome}" if message.kind == "idle"

  parts = message.parts.map { |part| part_text(part) }.join("|")
  "assistant #{message.id} #{message.finish} #{message.error} [#{parts}]"
end

def part_text(part: Part) -> String
  return "#{part.kind}:#{part.text}" if part.kind != "tool"

  "tool:#{part.id}:#{part.name}:#{part.status}:#{part.input}:#{part.result}"
end

def content_text(data: JSON.Value) -> String
  items_of(field(data, "content")).map { |item| text_of(item, "text") }.join("")
end

def message_of(item: JSON.Value) -> Message
  kind = text_of(item, "type")
  id = text_of(item, "id")
  return Message(id: id, kind: "user", text: text_of(item, "text")) if kind == "user"

  return Message(id: id, kind: "idle", outcome: text_of(item, "outcome")) if kind == "idle"

  parts = items_of(field(item, "content")).map { |part| part_of(part) }
  Message(
    id: id,
    kind: "assistant",
    parts: parts,
    finish: text_of(item, "finish"),
    error: text_of(field(item, "error"), "type"),
    completed: true,
  )
end

def part_of(part: JSON.Value) -> Part
  kind = text_of(part, "type")
  closed = JSON.get(field(part, "time"), "completed").ok?
  return Part(kind: kind, text: text_of(part, "text"), done: closed) if kind != "tool"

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

# A call that failed: its input goes back to `{}` when it was only streaming, as the reducer does.
def failed_part(part: Part, message: String) -> Part
  input = part.input
  if part.status == "streaming"
    input = "{}"
  end

  part.with(status: "error", result: message, input: input)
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

# The message of the id when it is an assistant's: the only one that a frame of a step edits.
def edited(app: App, id: String, change: Fn[Message, Message]) -> App
  case position(app, id)
    some(at) if app.messages[at].kind == "assistant" ->
      app.with(messages: app.messages.set(at, change.call(app.messages[at])))
    _ -> app
  end
end

# A step that starts: a message that is there starts over and keeps its content; a new one closes the last assistant
# message that was not closed, and no other.
def started(app: App, id: String) -> App
  case position(app, id)
    some(at) if app.messages[at].kind == "assistant" ->
      edited(app, id, ->(m) { m.with(completed: false, finish: "", error: "") })
    some(_) -> app
    none ->
      closed = app.messages.map { |m| m }
      at = closed.size - 1
      while at >= 0
        if closed[at].kind == "assistant" and not closed[at].completed
          closed = closed.set(at, closed[at].with(completed: true))
          break
        end

        at = at - 1
      end

      app.with(messages: closed.push(Message(id: id, kind: "assistant")))
  end
end

def opened(app: App, id: String, kind: String, data: JSON.Value) -> App
  return app if position(app, id).none?

  edited(app, id, ->(m) { m.with(parts: m.parts.push(Part(kind: kind))) }).with(
    streaming: app.streaming.push(key_of(id, kind, data)),
  )
end

# The latest part of the kind; a reasoning is the latest that has not ended.
def last_of(message: Message, kind: String) -> Optional[Int]
  at = message.parts.size - 1
  while at >= 0
    part = message.parts[at]
    return some(at) if part.kind == kind and not (kind == "reasoning" and part.done)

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
        some(at) -> m.with(parts: m.parts.set(at, m.parts[at].with(text: full, done: true)))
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

# An inbox item that is admitted: it waits, and its row is the one that is there (the app's own prompt has one already)
# or a new one at the end.
def admitted(app: App, id: String, text: String) -> App
  row = Message(id: id, kind: "user", text: text)
  pending = app.pending
  if not pending.include?(id)
    pending = pending.push(id)
  end

  case position(app, id)
    some(at) -> app.with(messages: app.messages.set(at, row), pending: pending)
    none -> app.with(messages: app.messages.push(row), pending: pending)
  end
end

# An inbox item that the turn read: it no longer waits, and when it waited its row goes to the end.
def delivered(app: App, id: String) -> App
  waited = app.pending.include?(id)
  moved = app.with(pending: app.pending.select { |other| other != id })
  case position(app, id)
    some(at) if waited ->
      row = app.messages[at]
      kept = app.messages.select { |m| m.id != id }
      moved.with(messages: kept.push(row))
    _ -> moved
  end
end

# An inbox item that was withdrawn: neither it nor its row is there.
def retracted(app: App, id: String) -> App
  app.with(pending: app.pending.select { |other| other != id }, messages: app.messages.select { |m| m.id != id })
end

# The idle row that an end of execution makes, under the id of its event with `msg_` for `evt_`.
def idle(app: App, event_id: String, outcome: String) -> App
  id = event_id.replace("evt_", "msg_")
  return app if position(app, id).some?

  app.with(messages: app.messages.push(Message(id: id, kind: "idle", outcome: outcome)))
end
