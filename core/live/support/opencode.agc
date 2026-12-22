## What `make smoke-opencode` runs besides its test: a fake OpenAI chat model that both servers use, an OpenCode
## server in its own folders, and the HTTP calls and event waits both servers answer.

import HTTP from "std/http"
import SSE from "pkg/sse/sse"
import Exchange from "../../src/providers/exchange"
import Fake from "../../tests/support/fake_llm"

VERSION = "2.5.1"
# Variables with which OpenCode would read files of its owner: the run refuses to start with one of them set.
OWNER_VARIABLES = ["OPENCODE_CONFIG", "OPENCODE_CONFIG_DIR", "OPENCODE_DB", "OPENCODE_CLI_CONFIG_CONTENT"]
START_MS = 60_000
GAP_MS = 300
HEAD = "\"id\":\"chatcmpl-smoke\",\"object\":\"chat.completion.chunk\",\"model\":\"fake-model\""

## The fake model: it answers by what the last user message says (`[tool]` calls a read tool, `[ask]` asks the user,
## `[slow]` streams for a few seconds, anything else is the text of a fixture), and a request with no tools is a title,
## as OpenCode makes.
struct Model
  server: HTTP.Server
  url: String
end

## An OpenCode server on its own port.
struct Oc
  process: Process
  url: String
  password: String
end

## What the OpenCode server is started with besides its folders.
struct Launch
  password: String
  hidden: List[String]
end

struct Job
  pieces: List[String]
  gap_ms: Int
  channel: Channel[Bytes]
end

struct Answer
  status: Int
  text: String
end

struct Feed
  stream: HTTP.Stream
  parser: SSE.Parser
  pending: List[SSE.Event]
end

struct Cut
  upto: List[SSE.Event]
  rest: List[SSE.Event]
end

struct Taken
  feed: Feed
  events: List[SSE.Event]
end

def start_model() -> Result[Model]
  server = try HTTP.serve("127.0.0.1", 0, &answer, HTTP.ServerOptions(max_body_bytes: 16_777_216))

  ok(Model(server: server, url: "http://127.0.0.1:#{HTTP.local_port(server)}/v1"))
end

def stop_model(model: Model) -> Void
  HTTP.close_server(model.server)
  _ = HTTP.wait(model.server)
end

def answer(request: HTTP.Request, body: HTTP.RequestBody) -> Result[HTTP.Answer]
  bytes = try HTTP.read_all(body, 16_777_216)
  asked = try JSON.parse(try String.from_bytes(bytes))
  messages = items(JSON.get(asked, "messages"))
  tools = items(JSON.get(asked, "tools"))
  names = tools.map { |tool| text_of(JSON.get(JSON.get(tool, "function").unwrap_or(JSON.null()), "name")) }
  asking = user_text(messages)
  after_tool = messages.any? { |m| text_of(JSON.get(m, "role")) == "tool" }
  return ok(streamed([chunk("{\"content\":\"Fake title\"}", "\"stop\"")], 0)) if names.empty?
  return ok(streamed(slow_pieces(), GAP_MS)) if asking.include?("[slow]")

  return ok(streamed(tool_pieces(names), 0)) if asking.include?("[tool]") and not after_tool

  asks = asking.include?("[ask]") and not after_tool
  plain = try Fake.fixture(if_asks(asks, "openai_chat/question.sse", "openai_chat/text.sse"))
  ok(HTTP.Answer.Whole(HTTP.Response(status: 200, headers: [type_of("text/event-stream")], body: plain)))
end

def if_asks(asks: Bool, then_text: String, else_text: String) -> String
  return then_text if asks

  else_text
end

def items(value: Result[JSON.Value]) -> List[JSON.Value]
  none_listed: List[JSON.Value] = []
  JSON.list(value.unwrap_or(JSON.null())).unwrap_or(none_listed)
end

def text_of(value: Result[JSON.Value]) -> String = JSON.string(value.unwrap_or(JSON.null())).unwrap_or("")

def user_text(messages: List[JSON.Value]) -> String
  for message in messages.reverse
    next if text_of(JSON.get(message, "role")) != "user"

    content = JSON.get(message, "content").unwrap_or(JSON.null())
    return JSON.string(content).unwrap_or("") if JSON.kind(content) == "string"

    return items(ok(content)).map { |part| text_of(JSON.get(part, "text")) }.join(" ")
  end

  ""
end

def type_of(value: String) -> HTTP.Header = HTTP.Header(name: "Content-Type", value: value)

def chunk(delta: String, finish: String) -> String
  choice = "{\"index\":0,\"delta\":#{delta},\"finish_reason\":#{finish}}"
  "data: {#{HEAD},\"choices\":[#{choice}]}\n\n"
end

def usage_chunk() -> String
  usage = "{\"prompt_tokens\":100,\"completion_tokens\":20,\"total_tokens\":120}"
  "data: {#{HEAD},\"choices\":[],\"usage\":#{usage}}\n\n"
end

def slow_pieces() -> List[String]
  words = (0...14).to_a.map { |n| chunk("{\"content\":\"w#{n} \"}", "null") }
  [chunk("{\"role\":\"assistant\",\"content\":\"\"}", "null")] + words + [chunk("{}", "\"stop\""), usage_chunk()]
end

# A call of the read tool that the server offers (Finn's `read_file`, OpenCode's `read`) for `note.txt`.
def tool_pieces(names: List[String]) -> List[String]
  name = "read"
  if names.include?("read_file")
    name = "read_file"
  end

  arguments = JSON.encode(JSON.encode(JSON.object({"path": JSON.from("note.txt")})))
  function = "{\"name\":\"#{name}\",\"arguments\":#{arguments}}"
  call = "{\"tool_calls\":[{\"index\":0,\"id\":\"call_smoke_1\",\"type\":\"function\",\"function\":#{function}}]}"
  [
    chunk("{\"role\":\"assistant\",\"content\":\"\"}", "null"),
    chunk(call, "null"),
    chunk("{}", "\"tool_calls\""),
    usage_chunk(),
  ]
end

# The answer goes out piece by piece, with `gap_ms` between: a slow one is how a turn is interrupted.
def streamed(pieces: List[String], gap_ms: Int) -> HTTP.Answer
  channel: Channel[Bytes] = Channel.new(4)
  _ = Task.spawn(&produce, Job(pieces: pieces, gap_ms: gap_ms, channel: channel))
  response = HTTP.StreamResponse(status: 200, headers: [type_of("text/event-stream")], body: channel)
  HTTP.Answer.Stream(response)
end

def produce(job: Job) -> Void
  for at in (0...job.pieces.size).to_a
    break if not job.channel.send(job.pieces[at].bytes, 10_000).ok?

    Task.sleep(job.gap_ms)
  end

  _ = job.channel.send("data: [DONE]\n\n".bytes, 10_000)
  job.channel.close
end

## The version of the OpenCode binary, or why there is none.
def oc_version(binary: String) -> Result[String]
  process = try Process.spawn_captured(binary, ["--version"], Process.Options(timeout_ms: 20_000))
  said = (try Process.output(process, 20_000)).stdout.strip
  return error("#{binary} --version said nothing") if said.empty?

  word = said.split(" ").last
  return ok(word.slice(1, word.length - 1)) if word.start_with?("v")

  ok(word)
end

## Starts OpenCode with its own HOME and XDG folders under `base`, in `work`, with `config` as its whole config. The
## password and the key (`FIREWORKS_API_KEY`, if the config names it) reach it by environment only; `hidden` names
## variables that it must not see.
def start_oc(binary: String, base: String, work: String, config: String, run: Launch) -> Result[Oc]
  for name in OWNER_VARIABLES
    return error("#{name} is set: the smoke would read the owner's OpenCode files, unset it") if System.env(name).ok?
  end

  home = "#{base}/oc-home"
  for folder in [home, "#{home}/config", "#{home}/data", "#{home}/state", "#{home}/cache"]
    try Dir.mkdir(folder)
  end

  env = {
    "HOME": home,
    "XDG_CONFIG_HOME": "#{home}/config",
    "XDG_DATA_HOME": "#{home}/data",
    "XDG_STATE_HOME": "#{home}/state",
    "XDG_CACHE_HOME": "#{home}/cache",
    "OPENCODE_PASSWORD": run.password,
    "OPENCODE_CONFIG_CONTENT": config,
  }

  # What it has no use for is blanked: the key of a fake run.
  for name in run.hidden
    env = env.put(name, "")
  end

  options = Process.Options(timeout_ms: START_MS, chdir: work, env: env, pgroup: true, err: "#{base}/oc.err")
  process = try Process.spawn(binary, ["serve", "--hostname", "127.0.0.1", "--port", "0"], options)
  line = Process.read_line(process, START_MS)
  oc = Oc(process: process, url: "", password: run.password)
  if not line.ok?
    stop_oc(oc)
    return error("opencode did not start: #{line.message}")
  end

  at = line.unwrap!.index_of("http://")
  if at.none?
    stop_oc(oc)
    return error("opencode said no address")
  end

  ok(oc.with(url: line.unwrap!.slice(at.unwrap!, line.unwrap!.length - at.unwrap!).strip))
end

def stop_oc(oc: Oc) -> Void
  _ = Process.signal_group(oc.process, System.Signal.Kill)
  Process.close(oc.process)
end

def basic(password: String) -> List[HTTP.Header]
  [HTTP.Header(name: "Authorization", value: "Basic #{Base64.strict_encode64("opencode:#{password}".bytes)}")]
end

## One call of the compat API (`/api`) of the server at `url`: its status and body.
def call(url: String, password: String, method: String, path: String, body: String) -> Result[Answer]
  headers = basic(password).push(type_of("application/json"))
  got = try Exchange.whole(method, "#{url}#{path}", body.bytes, headers, HTTP.ClientOptions(timeout_ms: 30_000))
  ok(Answer(status: got.status, text: try String.from_bytes(got.body)))
end

## An open event stream and what it read of it.
def open_feed(url: String, path: String, headers: List[HTTP.Header]) -> Result[Feed]
  stream = try HTTP.open("GET", "#{url}#{path}", "".bytes, headers, HTTP.ClientOptions(timeout_ms: 30_000))
  feed = Feed(stream: stream, parser: SSE.parser(), pending: [])
  if stream.status != 200
    close_feed(feed)
    return error("#{path}: #{stream.status}")
  end

  ok(feed)
end

def close_feed(feed: Feed) -> Void
  feed.stream.body.close
  Task.cancel(feed.stream.done)
end

## The events up to the first one for which `done` is true, that one included, and the rest of them.
def split_at(events: List[SSE.Event], done: Fn[SSE.Event, Bool]) -> Optional[Cut]
  for at in (0...events.size).to_a
    return some(Cut(upto: events.take(at + 1), rest: events.drop(at + 1))) if done.call(events[at])
  end

  none
end

## Reads the stream until an event for which `done` is true, within `ms`: the events it read, that one last, and the
## feed after it. What came after it in the same read is kept in the feed, for the next call.
def collect(feed: Feed, done: Fn[SSE.Event, Bool], ms: Int) -> Result[Taken]
  parser = feed.parser
  queued = feed.pending
  seen: List[SSE.Event] = []
  deadline = Time.monotonic_ms + ms
  while true
    case split_at(queued, done)
      some(cut) -> return ok(Taken(feed: feed.with(parser: parser, pending: cut.rest), events: seen + cut.upto))
      none -> seen = seen + queued
    end

    left = deadline - Time.monotonic_ms
    return error("no end of the turn within #{ms} ms") if left <= 0

    fed = try SSE.feed(parser, try feed.stream.body.recv(left))
    parser = fed.parser
    queued = fed.events
  end

  ok(Taken(feed: feed, events: seen))
end

## Reads the stream until an event for which `done` is true, within `ms`.
def until(feed: Feed, done: Fn[SSE.Event, Bool], ms: Int) -> Result[Feed]
  taken = try collect(feed, done, ms)
  ok(taken.feed)
end
