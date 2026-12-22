## `make smoke-opencode`: the same few turns on a real OpenCode 2.5.1 server and on Finn's compat listener, read back
## through `/api` and compared. Local only, never in CI. It runs on a fake model (free, compared field by field), and
## with `FIREWORKS_API_KEY` on a real one (compared by shape: types, order, outcome, never text). The key reaches the
## servers through the environment only, and every message printed here has it cut out.

import Regex from "std/regex"
import LLM from "pkg/llm/llm"
import SSE from "pkg/sse/sse"
import Config from "../src/config/config"
import Server from "../src/http/server"
import Offered from "../src/providers/offered"
import Fake from "../tests/support/fake_llm"
import H from "../tests/support/harness"
import Oc from "support/opencode"

ENDS = ["session.execution.succeeded", "session.execution.failed", "session.execution.interrupted"]
FIREWORKS_URL = "https://api.fireworks.ai/inference/v1"
FIREWORKS_MODEL = "accounts/fireworks/models/glm-5p3-flash"
MAX_TOKENS = 400
# The strings that a real model's shape comparison keeps: what the servers say about a turn, not what the model said.
VARIES = "\nA real model may vary (skip the tool, answer at length): run it again before blaming Finn."
USAGE = "session.usage.updated"
ENUMS = ["type", "finish", "outcome", "status", "_tag", "name", "role", "agent", "kind"]

struct Prompts
  plain: String
  tool: String
  slow: String
end

## The servers and the model of one run. A real run has no fake model.
struct Run
  real: Bool
  base: String
  key: String
  password: String
  model_url: String
  model: String
  prompts: Prompts
  turn_ms: Int
end

## What one server does for the script: its writes.
struct Driver
  name: String
  url: String
  password: String
  create: Fn[Result[String]]
  turn: Fn[String, String, String, Result[List[String]]]
  interrupt: Fn[String, String, String, Result[List[String]]]
  ## Whether a repeated prompt id starts an (empty) execution, which the next read must wait for to see the same.
  runs_repeats: Bool = false
end

struct Turn
  user: JSON.Value
  assistants: List[JSON.Value]
  idle: JSON.Value
end

struct Step
  name: String
  status: Int
  body: JSON.Value
end

struct Cell
  path: String
  text: String
end

def prompts(real: Bool) -> Prompts
  if real
    return Prompts(
      plain: "Reply with the single word hello.",
      tool: "Read the file note.txt with your file tool, then reply with its first word.",
      slow: "Count from 1 to 150, one number per line, nothing else.",
    )
  end

  Prompts(plain: "Say hello [plain]", tool: "Read note.txt [tool]", slow: "Go on slowly [slow]")
end

def test_the_same_turns_read_the_same_on_a_fake_model() -> Result[Void]
  return error("smoke-opencode: refused in CI") if System.env("CI").ok?

  run(false)
end

def test_the_same_turns_read_the_same_on_a_real_model() -> Result[Void]
  return error("smoke-opencode: refused in CI") if System.env("CI").ok?

  if System.env("FIREWORKS_API_KEY").unwrap_or("").empty?
    say("smoke-opencode: FIREWORKS_API_KEY is unset, the real model is skipped")
    return ok()
  end

  run(true)
end

def run(real: Bool) -> Result[Void]
  binary = System.env("OPENCODE_BIN").unwrap_or("opencode")
  version = Oc.oc_version(binary)
  if not version.ok? and version.message.include?("unavailable")
    say("smoke-opencode: no OpenCode (#{binary}), skipped")
    return ok()
  end

  return error("smoke-opencode: #{binary} --version failed: #{version.message}") if not version.ok?

  return error("smoke-opencode: OpenCode #{version.unwrap!} is not #{Oc.VERSION}") if version.unwrap! != Oc.VERSION

  base = "#{System.env("TMPDIR").unwrap_or("/tmp")}/finn-smoke-oc-#{Random.int(0, 999_999_999)}"
  try Dir.mkdir_private(base)
  key = System.env("FIREWORKS_API_KEY").unwrap_or("")
  result = with_model(real, binary, try Path.real(base), key)
  _ = Path.remove(base)
  case result
    error(e) -> error(redacted("#{e.message}#{if_text(real, VARIES, "")}", key))
    ok(_) -> ok()
  end
end

# What the target shows after the run: the report file of the Makefile, else the output.
def say(text: String) -> Void
  report = System.env("SMOKE_OPENCODE_REPORT").unwrap_or("")
  if report.empty?
    puts(text)
  else
    _ = File.append_text(report, "#{text}\n")
  end
end

def redacted(text: String, key: String) -> String
  return text if key.empty?

  text.replace(key, "***")
end

def with_model(real: Bool, binary: String, base: String, key: String) -> Result[Void]
  run = Run(
    real: real,
    base: base,
    key: key,
    password: OpenSSL.Random.hex(16),
    model_url: FIREWORKS_URL,
    model: System.env("FIREWORKS_MODEL").unwrap_or(FIREWORKS_MODEL),
    prompts: prompts(real),
    turn_ms: if_real(real, 120_000, 20_000),
  )

  return servers(binary, run) if real

  model = try Oc.start_model()
  result = servers(binary, run.with(model_url: model.url, model: "fake-model"))
  Oc.stop_model(model)
  result
end

def if_real(real: Bool, then_ms: Int, else_ms: Int) -> Int
  return then_ms if real

  else_ms
end

def servers(binary: String, run: Run) -> Result[Void]
  try Dir.mkdir("#{run.base}/finn")
  try Dir.mkdir("#{run.base}/oc")
  for work in ["#{run.base}/finn/work", "#{run.base}/oc/work"]
    try Dir.mkdir(work)
    try File.write_text("#{work}/note.txt", "pelican is the secret word\n")
  end

  oc = try Oc.start_oc(
    binary,
    "#{run.base}/oc",
    "#{run.base}/oc/work",
    oc_config(run),
    Oc.Launch(password: run.password, hidden: hidden(run)),
  )

  result = with_finn(oc, run)
  Oc.stop_oc(oc)
  result
end

def with_finn(oc: Oc.Oc, run: Run) -> Result[Void]
  h = try finn(run)
  result = both(h, oc, run)
  Server.stop(h.server)
  _ = Fake.stop(h.fake)
  result
end

def hidden(run: Run) -> List[String]
  return [] if run.real

  ["FIREWORKS_API_KEY"]
end

def oc_config(run: Run) -> String
  provider = "local"
  key = if_text(run.real, "{env:FIREWORKS_API_KEY}", "fake-key")
  limits = "\"limit\":{\"context\":32000,\"output\":#{MAX_TOKENS}}"
  capabilities = "\"capabilities\":{\"tools\":true,\"reasoning\":{\"supported\":true}}"
  settings = "{\"baseURL\":\"#{run.model_url}\",\"apiKey\":\"#{key}\"}"
  models = "{\"#{run.model}\":{\"name\":\"Smoke\",#{capabilities},#{limits}}}"
  package = "\"package\":\"@opencode/ai/providers/openai-compatible\""
  entry = "{\"name\":\"Smoke\",#{package},\"settings\":#{settings},\"models\":#{models}}"
  head = "\"model\":\"#{provider}/#{run.model}\",\"autoupdate\":false,\"share\":\"disabled\""
  "{#{head},\"providers\":{\"#{provider}\":#{entry}}}"
end

def if_text(real: Bool, then_text: String, else_text: String) -> String
  return then_text if real

  else_text
end

# Finn's core in this process, with its compat listener, on the model of the run.
def finn(run: Run) -> Result[H.Harness]
  base = "#{run.base}/finn"
  key = if_text(run.real, run.key, "test-key")
  apis = Offered.apis(run.model_url, key, LLM.Options(timeout_ms: 60_000))
  options = Config.Options(
    state_dir: "#{base}/state",
    data_dir: "#{base}/data",
    providers: Offered.builtin(apis, "openai"),
    provider: "local",
    model: run.model,
    env: ->(_name: String) { error("not set") },
    context_window: some(32_000),
    questions: true,
    max_tokens: some(MAX_TOKENS),
    compat_password: some(run.password),
    compat_port: 0,
  )

  fake = try Fake.start([])
  started = Server.start(options)
  if not started.ok?
    _ = Fake.stop(fake)
    return error(started.message)
  end

  server = started.unwrap!
  ok(
    H.Harness(
      server: server,
      fake: fake,
      base: base,
      work: "#{base}/work",
      state_dir: options.state_dir,
      data_dir: options.data_dir,
      url: "http://127.0.0.1:#{server.port}",
      token: server.token,
      compat_url: "http://127.0.0.1:#{server.compat_port}",
      providers: options.providers,
      provider: options.provider,
    ),
  )
end

def both(h: H.Harness, oc: Oc.Oc, run: Run) -> Result[Void]
  if not run.real
    try Test.eq(try questions(finn_driver(h, run), run), try questions(oc_driver(oc, run), run))
  end

  mine = try script(finn_driver(h, run), run)
  theirs = try script(oc_driver(oc, run), run)
  try compare(mine, theirs, run)
  say("smoke-opencode: tokens of the session, finn #{tokens(mine)}, opencode #{tokens(theirs)}")
  say("smoke-opencode #{if_text(run.real, "real", "fake")}: #{mine.size} steps compared")
  ok()
end

# --- the writes, through `/api` on both servers; the turns end on each server's `/api/event` ---

def finn_driver(h: H.Harness, run: Run) -> Driver
  Driver(
    name: "finn",
    url: h.compat_url,
    password: run.password,
    create: -> { api_create(h.compat_url, run.password, h.work) },
    turn: ->(sid: String, id: String, text: String) { turn_events(h.compat_url, run, sid, id, text, false) },
    interrupt: ->(sid: String, id: String, text: String) { turn_events(h.compat_url, run, sid, id, text, true) },
  )
end

def api_create(url: String, password: String, work: String) -> Result[String]
  body = JSON.encode(JSON.object({"location": JSON.object({"directory": JSON.from(work)})}))
  made = try Oc.call(url, password, "POST", "/api/session", body)
  return error("create answered #{made.status}") if made.status != 200

  data = try JSON.get(try JSON.parse(made.text), "data")
  JSON.string(try JSON.get(data, "id"))
end

def api_prompt(url: String, password: String, sid: String, id: String, text: String) -> Result[Void]
  body = JSON.encode(JSON.object({"id": JSON.from(id), "text": JSON.from(text)}))
  sent = try Oc.call(url, password, "POST", "/api/session/#{sid}/prompt", body)
  return error("prompt answered #{sent.status}") if sent.status != 200

  ok()
end

def api_interrupt(url: String, password: String, sid: String) -> Result[Void]
  stopped = try Oc.call(url, password, "POST", "/api/session/#{sid}/interrupt", "")
  return error("interrupt answered #{stopped.status}") if stopped.status != 200

  ok()
end

# --- OpenCode ---

def oc_driver(oc: Oc.Oc, run: Run) -> Driver
  work = "#{run.base}/oc/work"
  Driver(
    name: "opencode",
    url: oc.url,
    password: oc.password,
    create: -> { api_create(oc.url, oc.password, work) },
    turn: ->(sid: String, id: String, text: String) { turn_events(oc.url, run, sid, id, text, false) },
    interrupt: ->(sid: String, id: String, text: String) { turn_events(oc.url, run, sid, id, text, true) },
    runs_repeats: true,
  )
end

# --- a turn on a server's `/api/event`: the events from the connection to the end of the execution ---

# The type of an event frame, found in its text: a turn streams many of them, and parsing each is slow.
def type_in?(event: SSE.Event, names: List[String]) -> Bool
  names.any? { |name| event.data.include?("\"type\":\"#{name}\"") }
end

def type_of_event(event: SSE.Event) -> String
  Oc.text_of(JSON.get(JSON.parse(event.data).unwrap_or(JSON.null()), "type"))
end

# The types of the events that a prompt makes, in order; an interrupt comes after the first text of the answer.
def turn_events(url: String, run: Run, sid: String, id: String, text: String, interrupt: Bool) -> Result[List[String]]
  feed = try Oc.open_feed(url, "/api/event", Oc.basic(run.password))
  result = events_of(url, run, feed, sid, id, text, interrupt)
  Oc.close_feed(feed)
  result
end

def events_of(
  url: String,
  run: Run,
  feed: Oc.Feed,
  sid: String,
  id: String,
  text: String,
  interrupt: Bool,
) -> Result[List[String]]
  connected = try Oc.until(feed, ->(e: SSE.Event) { type_in?(e, ["server.connected"]) }, run.turn_ms)
  try api_prompt(url, run.password, sid, id, text)
  seen: List[SSE.Event] = []
  next = connected
  if interrupt
    first = try Oc.collect(next, ->(e: SSE.Event) { type_in?(e, ["session.text.delta"]) }, run.turn_ms)
    try api_interrupt(url, run.password, sid)
    seen = first.events
    next = first.feed
  end

  rest = try Oc.collect(next, ->(e: SSE.Event) { type_in?(e, ENDS) }, run.turn_ms)
  ok((seen + rest.events).map { |event| type_of_event(event) })
end

# --- the questions of the model, as forms ---

# What a client sees of a question that it answers and of one that it dismisses: the form, the answers to its
# calls, the
# events of the form and the end, and the call as the messages show it.
def questions(d: Driver, run: Run) -> Result[List[String]]
  ok(try question(d, run, false) + try question(d, run, true))
end

def question(d: Driver, run: Run, dismiss: Bool) -> Result[List[String]]
  sid = try d.create.call()
  feed = try Oc.open_feed(d.url, "/api/event", Oc.basic(d.password))
  result = question_in(d, run, feed, sid, dismiss)
  Oc.close_feed(feed)
  result
end

# The text of a JSON value with the keys of its objects in order.
def canonical(text: String) -> String
  case JSON.parse(text)
    ok(value) -> in_order(value)
    error(_) -> text
  end
end

def in_order(value: JSON.Value) -> String
  case JSON.node(value)
    JSON.Node.Object(fields) ->
      "{#{fields.keys.sort.map { |key| "#{key}:#{in_order(fields.get(key).unwrap!)}" }.join(",")}}"
    JSON.Node.Array(list) -> "[#{list.map { |one| in_order(one) }.join(",")}]"
    _ -> JSON.encode(value)
  end
end

def question_in(d: Driver, run: Run, feed: Oc.Feed, sid: String, dismiss: Bool) -> Result[List[String]]
  connected = try Oc.until(feed, ->(e: SSE.Event) { type_in?(e, ["server.connected"]) }, run.turn_ms)
  try api_prompt(d.url, d.password, sid, message_id(1), "Ask me [ask]")
  asked = try Oc.collect(connected, ->(e: SSE.Event) { type_in?(e, ["form.created"]) }, run.turn_ms)
  form = try JSON.get(try JSON.get(try JSON.parse(asked.events.last.data), "data"), "form")
  id = Oc.text_of(JSON.get(form, "id"))
  forms = "/api/session/#{sid}/form"
  # The id of the message is OpenCode's alone: no client reads it.
  shown = ->(text: String) {
    named = text.replace(id, "FORM").replace(sid, "SESSION")
    Regex.replace(named, /"messageID":"[^"]*",?/, "").unwrap_or(named)
  }

  seen = [canonical(shown.call(JSON.encode(form)))]
  for path in [forms, "#{forms}/#{id}"]
    listed = try Oc.call(d.url, d.password, "GET", path, "")
    seen = seen.push("#{listed.status} #{canonical(shown.call(listed.text))}")
  end

  reply = "#{forms}/#{id}/reply"
  given = "{\"answer\":{\"q0\":\"MySQL\",\"q1\":[\"Lint\"]}}"
  calls = [["POST", reply, "{\"answer\":{\"q9\":\"A\"}}"], ["POST", reply, "{\"answer\":{\"q0\":[\"A\"]}}"]]
  last = ["POST", reply, given]
  if dismiss
    last = ["DELETE", "#{forms}/#{id}", ""]
  end

  for call in calls + [last, ["POST", reply, given], ["DELETE", "#{forms}/#{id}", ""]]
    said = try Oc.call(d.url, d.password, call[0], call[1], call[2])
    seen = seen.push("#{said.status} #{canonical(shown.call(said.text))}")
  end

  rest = try Oc.collect(asked.feed, ->(e: SSE.Event) { type_in?(e, ENDS) }, run.turn_ms)
  for event in rest.events
    if type_in?(event, ["form.replied", "form.cancelled"])
      data = JSON.encode(try JSON.get(try JSON.parse(event.data), "data"))
      seen = seen.push("#{type_of_event(event)} #{canonical(shown.call(data))}")
    end
  end

  seen = seen.push(type_of_event(rest.events.last))
  messages = try JSON.parse((try Oc.call(d.url, d.password, "GET", "/api/session/#{sid}/message", "")).text)
  for message in Oc.items(JSON.get(messages, "data"))
    for part in Oc.items(JSON.get(message, "content"))
      next if Oc.text_of(JSON.get(part, "name")) != "question"

      state = try JSON.get(part, "state")
      answers = JSON.get(JSON.get(state, "metadata").unwrap_or(JSON.null()), "answers").unwrap_or(JSON.null())
      problem = JSON.get(JSON.get(state, "error").unwrap_or(JSON.null()), "message").unwrap_or(JSON.null())
      status = Oc.text_of(JSON.get(state, "status"))
      seen = seen.push("#{status} #{JSON.encode(answers)} #{JSON.encode(problem)}")
    end
  end

  ok(seen)
end

# --- the script and the reads ---

def script(d: Driver, run: Run) -> Result[List[Step]]
  info = try read(d, "info", "/api/info")
  sid = try during_id(d, d.create.call())
  first = message_id(1)
  plain = try during(d, "the plain turn", d.turn.call(sid, first, run.prompts.plain))
  tool = try during(d, "the tool turn", d.turn.call(sid, message_id(2), run.prompts.tool))
  stopped = try during(d, "the interrupted turn", d.interrupt.call(sid, message_id(3), run.prompts.slow))
  repeated = try repeated_prompt(d, run, sid, first)
  renamed = try act(d, "rename", "PATCH", "/api/session/#{sid}", "{\"title\":\"Smoke renamed\"}")
  session = try read(d, "session", "/api/session/#{sid}")
  messages = try read(d, "messages", "/api/session/#{sid}/message?order=asc")
  ids = message_ids(messages.body)
  try check_ids(d, ids)
  second = ids[[1, ids.size - 1].min.unwrap!]
  one = try read(d, "one message", "/api/session/#{sid}/message/#{second}")
  missing = try read(d, "missing message", "/api/session/#{sid}/message/msg_missing0000000000")
  inbox = try read(d, "inbox", "/api/session/#{sid}/inbox")
  turns = Step(name: "messages", status: messages.status, body: turns_of(messages.body, run.real))
  deleted = try act(d, "delete", "DELETE", "/api/session/#{sid}", "")
  gone = try read(d, "deleted session", "/api/session/#{sid}")
  sequences = [
    sequence_step("plain", plain, run),
    sequence_step("tool", tool, run),
    sequence_step("interrupt", stopped, run),
  ]

  ok(sequences + [info, repeated, renamed, session, turns, one, missing, inbox, deleted, gone])
end

# An id as the app makes them: the time and a count in 12 hex digits (the low 48 bits, as OpenCode's
# `Identifier` keeps)
# and 14 characters, so that the ids of one server sort in the order they were made.
def message_id(count: Int) -> String
  stamp = (Time.now_ms * 4096 + count) % 281_474_976_710_656
  "msg_#{format("%012x", stamp)}smokesmoke#{format("%04d", count)}"
end

# The first prompt's id again, with other words: the answer is the first one's, and no turn starts.
# OpenCode ends the last turn's idle row as succeeded when the empty execution of a repeated prompt id ends, which
# happens after the answer: the read waits for that end, as a client does, so both servers are read in one state.
def repeated_prompt(d: Driver, run: Run, sid: String, first: String) -> Result[Step]
  path = "/api/session/#{sid}/prompt"
  return act(d, "repeated prompt", "POST", path, repeat_body(first)) if not d.runs_repeats

  feed = try Oc.open_feed(d.url, "/api/event", Oc.basic(d.password))
  connected = try Oc.until(feed, ->(e: SSE.Event) { type_in?(e, ["server.connected"]) }, run.turn_ms)
  step = act(d, "repeated prompt", "POST", path, repeat_body(first))
  if step.ok?
    _ = try Oc.until(connected, ->(e: SSE.Event) { type_in?(e, ENDS) }, run.turn_ms)
  end

  Oc.close_feed(feed)
  step
end

def repeat_body(first: String) -> String
  JSON.encode(JSON.object({"id": JSON.from(first), "text": JSON.from("Another word, same id")}))
end

def during_id(d: Driver, result: Result[String]) -> Result[String]
  return result if result.ok?

  error("#{d.name}, create: #{result.message}")
end

def during(d: Driver, what: String, result: Result[List[String]]) -> Result[List[String]]
  return result if result.ok?

  error("#{d.name}, #{what}: #{result.message}")
end

# The types of a turn's events as a step: only the session's (OpenCode also tells that its agents, models, skills and
# the rest were refreshed, which the turn does not make), the deltas of a part fold into one, and a real model's
# reasoning, which it does by chance, is left out.
def sequence_step(turn: String, types: List[String], run: Run) -> Step
  kept = types.select { |type| type.start_with?("session.") }
  kept = kept.select { |type| not run.real or not type.start_with?("session.reasoning") }
  folded: List[String] = []
  for type in kept
    if folded.empty? or folded[folded.size - 1] != type
      folded = folded.push(type)
    end
  end

  Step(name: "events of #{turn}", status: 200, body: JSON.from(folded))
end

def read(d: Driver, name: String, path: String) -> Result[Step] = act(d, name, "GET", path, "")

def act(d: Driver, name: String, method: String, path: String, body: String) -> Result[Step]
  got = try Oc.call(d.url, d.password, method, path, body)
  parsed = JSON.null()
  if not got.text.empty?
    parsed = try JSON.parse(got.text)
  end

  ok(Step(name: name, status: got.status, body: parsed))
end

def message_ids(body: JSON.Value) -> List[String]
  Oc.items(JSON.get(body, "data")).map { |entry| Oc.text_of(JSON.get(entry, "id")) }
end

def kind_of(message: JSON.Value) -> String = Oc.text_of(JSON.get(message, "type"))

# The messages as the turns they make, so that a server with one assistant message per step and one with one per turn
# compare by what the turn did: its text, its tools, its last assistant message and how it ended.
def turns_of(body: JSON.Value, real: Bool) -> JSON.Value
  turns: List[Turn] = []
  for message in Oc.items(JSON.get(body, "data"))
    kind = kind_of(message)
    if kind == "user"
      turns = turns.push(Turn(user: message, assistants: [], idle: JSON.null()))
    elsif not turns.empty? and kind == "assistant"
      last = turns.size - 1
      turns = turns.set(last, turns[last].with(assistants: turns[last].assistants.push(message)))
    elsif not turns.empty? and kind == "idle"
      turns = turns.set(turns.size - 1, turns[turns.size - 1].with(idle: message))
    end
  end

  named: Map[String, JSON.Value] = {}
  for at in (0...turns.size).to_a
    names = ["plain", "tool", "interrupt"]
    named = named.put(if_name(names, at), turn_json(turns[at], real))
  end

  JSON.object({"turns": JSON.object(named)})
end

def if_name(names: List[String], at: Int) -> String
  return names[at] if at < names.size

  "turn#{at}"
end

def turn_json(turn: Turn, real: Bool) -> JSON.Value
  parts = turn.assistants.flat_map { |assistant| Oc.items(JSON.get(assistant, "content")) }
  said = ->(kind: String) { parts.select { |part| Oc.text_of(JSON.get(part, "type")) == kind } }

  texts = said.call("text").map { |part| Oc.text_of(JSON.get(part, "text")) }.join("")
  last = JSON.null()
  if not turn.assistants.empty?
    last = without_content(turn.assistants[turn.assistants.size - 1])
  end

  JSON.object({
    "user": turn.user,
    "idle": turn.idle,
    "assistants": JSON.from(turn.assistants.size.to_s),
    "assistant": last,
    "text": JSON.from(texts),
    "parts": JSON.from(types_of(parts, real)),
    "tools": JSON.array(said.call("tool")),
  })
end

def without_content(message: JSON.Value) -> JSON.Value
  case JSON.node(message)
    JSON.Node.Object(fields) -> JSON.object(fields.delete("content"))
    _ -> message
  end
end

# The app orders messages by id: they must differ, begin with `msg_` and ascend with the history.
def check_ids(d: Driver, ids: List[String]) -> Result[Void]
  return error("#{d.name}: no message") if ids.empty?
  return error("#{d.name}: ids do not ascend: #{ids.join(" ")}") if ids != ids.sort or ids.uniq.size != ids.size
  return error("#{d.name}: an id is not msg_...") if ids.any? { |id| not id.start_with?("msg_") }

  ok()
end

# --- the comparison ---

def flat(value: JSON.Value, path: String, run: Run) -> List[Cell]
  case JSON.node(value)
    JSON.Node.Object(fields) -> fields.keys.flat_map { |key| flat(fields[key], "#{path}.#{key}", run) }
    JSON.Node.Array(items) ->
      return [Cell(path: path, text: types_of(items, run.real))] if run.real and path.end_with?(".content")

      (0...items.size).to_a.flat_map { |at| flat(items[at], "#{path}[#{at}]", run) }
    JSON.Node.String(text) -> [Cell(path: path, text: plain(text, path, run))]
    JSON.Node.Bool(on) -> [Cell(path: path, text: on.to_s)]
    JSON.Node.Null -> [Cell(path: path, text: "null")]
    _ -> [Cell(path: path, text: "<n>")]
  end
end

# A real model reasons or not by chance, so its reasoning parts are left out of the shape.
def types_of(items: List[JSON.Value], real: Bool) -> String
  kinds = items.map { |item| Oc.text_of(JSON.get(item, "type")) }
  kinds.select { |kind| not real or kind != "reasoning" }.uniq.sort.join(",")
end

# Ids, folders and (on a real model) every text but the enums become placeholders.
def plain(text: String, path: String, run: Run) -> String
  key = path.split(".").last.split("[")[0]
  return "<s>" if run.real and not ENUMS.include?(key)

  return "<host>" if key == "hostname"

  ids = Regex.replace(text, /(ses|msg|evt|prj|call)_[A-Za-z0-9_.-]+/, "<$1>").unwrap_or(text)
  ids = Regex.replace(ids, /127\.0\.0\.1:[0-9]+/, "127.0.0.1:<port>").unwrap_or(ids)
  ids.replace("#{run.base}/finn/work", "<work>").replace("#{run.base}/oc/work", "<work>").replace(run.base, "<tmp>")
end

def cells(step: Step, run: Run) -> Map[String, String]
  all = flat(step.body, "", run).push(Cell(path: ".status", text: step.status.to_s))
  seen: Map[String, String] = {}
  for cell in all
    seen = seen.put(cell.path, cell.text)
  end

  seen
end

def shape(path: String) -> String = Regex.replace(path, /\[[0-9]+\]/, "[]").unwrap_or(path)

# The differences of a step as `step:path|kind` with a short text of both sides.
def differences(mine: Step, theirs: Step, run: Run) -> Map[String, String]
  return sequence_differences(mine, theirs) if mine.name.start_with?("events of ")

  a = cells(mine, run)
  b = cells(theirs, run)
  found: Map[String, String] = {}
  for path in a.keys + b.keys
    key = "#{mine.name}:#{shape(path)}"
    if not b.has_key?(path)
      found = found.put("#{key}|finn", a[path])
    elsif not a.has_key?(path)
      found = found.put("#{key}|opencode", b[path])
    elsif a[path] != b[path]
      found = found.put("#{key}|differs", "finn #{a[path]}, opencode #{b[path]}")
    end
  end

  found
end

# The event types only one server sends (`events of turn:type|finn` or `|opencode`), and `:order|differs` when the
# types that both send come in another order.
def sequence_differences(mine: Step, theirs: Step) -> Map[String, String]
  a = names_of(mine.body)
  b = names_of(theirs.body)
  found: Map[String, String] = {}
  for type in a.select { |name| not b.include?(name) }.uniq
    found = found.put("#{mine.name}:#{type}|finn", "only finn")
  end

  for type in b.select { |name| not a.include?(name) }.uniq
    found = found.put("#{mine.name}:#{type}|opencode", "only opencode")
  end

  common_a = a.select { |name| b.include?(name) and name != USAGE }
  common_b = b.select { |name| a.include?(name) and name != USAGE }
  if common_a != common_b
    found = found.put("#{mine.name}:order|differs", "finn #{common_a.join(" ")}\n opencode #{common_b.join(" ")}")
  end

  found
end

def names_of(body: JSON.Value) -> List[String] = Oc.items(ok(body)).map { |item| JSON.string(item).unwrap_or("") }

# What Finn and OpenCode still do differently, as `step:path|kind` (`kind`: `finn` or `opencode` for a field only that
# server has, `differs` for another value). A difference that is not here fails the run; an entry that no longer
# occurs fails the fake run too, so this list shrinks as the compat work lands (3b-2 writes, 3c events).
def known() -> Map[String, String]
  sums = ["cost", "rawFinish", "time.firstToken", "time.streamed", "tokens.input", "tokens.output", "tokens.reasoning"]
  sums = sums + ["tokens.cache.read", "tokens.cache.write"]
  repeated = "OpenCode runs an empty execution for a repeated prompt id, which ends the last turn as succeeded"
  none_made = "Finn's assistant message has no cost, tokens, raw finish, first token or stream time"
  entries = [
    ["info:.capabilities.persistentPty|differs", "Finn has no persistent pty"],
    ["info:.hostname|opencode", "Finn does not say its host name"],
    ["info:.paths.tmp|differs", "OpenCode's tmp is its own folder, Finn's the system's"],
    ["info:.version|differs", "Finn answers its own version"],
    ["session:.data.model.id|finn", "Finn's session names its model, OpenCode's does not"],
    ["session:.data.model.providerID|finn", "Finn's session names its model, OpenCode's does not"],
    ["session:.data.projectID|differs", "Finn makes a prj_ id of the folder, OpenCode takes the git root commit"],
    ["session:.data.time.busy|opencode", "Finn does not say when the session was busy or idle"],
    ["session:.data.time.idle|opencode", "Finn does not say when the session was busy or idle"],
    ["messages:.turns.interrupt.idle.outcome|differs", repeated],
    ["session:.data.outcome|differs", repeated],
    ["messages:.turns.interrupt.assistant.time.firstToken|opencode", none_made],
    ["messages:.turns.interrupt.assistant.time.streamed|opencode", none_made],
    ["messages:.turns.tool.assistants|differs", "Finn has one assistant message per turn, OpenCode one per step"],
    ["messages:.turns.tool.tools[].executed|opencode", "Finn's tool part has no executed flag"],
    ["messages:.turns.tool.tools[].time.ran|opencode", "Finn's tool part has no start and end times"],
    ["messages:.turns.tool.tools[].time.completed|opencode", "Finn's tool part has no start and end times"],
    ["messages:.turns.tool.tools[].state.metadata.truncated|opencode", "Finn's tool metadata is a summary"],
    ["messages:.turns.tool.tools[].state.metadata.summary|finn", "Finn's tool metadata is a summary"],
    [
      "messages:.turns.tool.tools[].state.content[].text|differs",
      "OpenCode's read result has a header and line numbers",
    ],
  ]

  found: Map[String, String] = {}
  for entry in entries + event_entries()
    found = found.put(entry[0], entry[1])
  end

  for name in sums
    found = found.put("one message:.data.#{name}|opencode", none_made)
    for turn in ["plain", "tool"]
      found = found.put("messages:.turns.#{turn}.assistant.#{name}|opencode", none_made)
    end
  end

  found
end

# The events of a turn that differ: the types one server sends, and the order of the rest.
def event_entries() -> List[List[String]]
  steps = (
    "Finn has one assistant message (one `step.started`) for the messages the turn read, OpenCode one for each call"
  )

  entries = [
    ["events of tool:order|differs", steps],
    [
      "events of tool:session.tool.progress|finn",
      "Finn tells a call's progress for every tool, OpenCode for the shell's",
    ],
  ]

  titled = "OpenCode names the session after its first turn; Finn keeps the title it has"
  entries = entries.push(["events of plain:session.renamed|opencode", titled])
  entries.push(["events of plain:session.instructions.updated|opencode", "Finn has no instructions to refresh"])
end

def tokens(steps: List[Step]) -> Int
  for step in steps.select { |s| s.name == "session" }
    usage = JSON.get(JSON.get(step.body, "data").unwrap_or(JSON.null()), "tokens").unwrap_or(JSON.null())
    return ["input", "output", "reasoning"].map { |k|
      JSON.int(JSON.get(usage, k).unwrap_or(JSON.null())).unwrap_or(0)
    }.sum
  end

  0
end

def compare(mine: List[Step], theirs: List[Step], run: Run) -> Result[Void]
  seen: Map[String, String] = {}
  for at in (0...mine.size).to_a
    found = differences(mine[at], theirs[at], run)
    for key in found.keys
      seen = seen.put(key, found[key])
    end
  end

  expected = known()
  unknown = seen.keys.sort.select { |key| not expected.has_key?(key) }
  if not unknown.empty?
    lines = unknown.map { |key| "step #{key.replace("|", ", field ")}: #{seen[key]}" }
    return error("smoke-opencode: #{unknown.size} differences:\n#{lines.join("\n")}")
  end

  # A real model does not always do what makes a difference, so only the fake run knows what must still occur.
  for key in expected.keys.sort.select { |k| not run.real and not seen.has_key?(k) }
    return error("smoke-opencode: known difference no longer occurs: #{key} (#{expected[key]})")
  end

  ok()
end
