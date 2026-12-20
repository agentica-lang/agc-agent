import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Extensions from "../src/config/registry"
import Events from "../src/http/opencode_events"
import Translate from "../src/http/opencode_sessions"
import Hub from "../src/http/opencode_hub"
import Turn from "../src/http/opencode_turn"
import Server from "../src/http/server"
import H from "support/harness"

AUTH = HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")
JSON_TYPE = HTTP.Header(name: "Content-Type", value: "application/json")
WAIT_MS = 10_000

# An open stream: the answer, and what was read of it that no frame has used yet.
struct Feed
  stream: HTTP.Stream
  buffer: String
end

struct Read
  feed: Feed
  events: List[JSON.Value]
end

struct Compared
  frame: Turn.Frame
  file: String
end

struct Taken
  feed: Feed
  frame: String
end

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def text_of(json: JSON.Value, key: String) -> String = JSON.string(field(json, key)).unwrap_or("")

def keys_of(json: JSON.Value) -> List[String]
  case JSON.node(json)
    JSON.Node.Object(map) -> map.keys.sort
    _ -> []
  end
end

def items_of(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(items) -> items
    _ -> []
  end
end

def api(h: H.Harness, method: String, path: String, body: String) -> Result[HTTP.Response]
  options = HTTP.ClientOptions(timeout_ms: 10_000)
  Exchange.whole(method, "#{h.compat_url}#{path}", body.bytes, [AUTH, JSON_TYPE], options)
end

def opened(h: H.Harness, path: String) -> Result[Feed]
  stream = try HTTP.open("GET", "#{h.compat_url}#{path}", "".bytes, [AUTH], HTTP.ClientOptions(timeout_ms: 30_000))
  try Test.eq(stream.status, 200)
  ok(Feed(stream: stream, buffer: ""))
end

def left(feed: Feed) -> Void
  feed.stream.body.close
  Task.cancel(feed.stream.done)
end

# The next frame, an event or a comment, as its text; an error when the stream ended first.
def next_frame(feed: Feed) -> Result[Taken]
  buffer = feed.buffer
  while not buffer.include?("\n\n")
    buffer = "#{buffer}#{try String.from_bytes(try feed.stream.body.recv(WAIT_MS))}"
  end

  cut = buffer.index_of("\n\n").unwrap_or(0)
  ok(Taken(feed: feed.with(buffer: buffer.slice(cut + 2, buffer.length - cut - 2)), frame: buffer.slice(0, cut)))
end

def event_of(frame: String) -> Result[JSON.Value]
  try Test.assert(frame.start_with?("data: "), "not an event: #{frame}")
  JSON.parse(frame.slice(6, frame.length - 6))
end

# The events up to the first of the type `last` (its own included), the comments left out.
def read_until(feed: Feed, last: String) -> Result[Read]
  events: List[JSON.Value] = []
  current = feed
  done = false
  while not done
    taken = try next_frame(current)
    current = taken.feed
    if not taken.frame.start_with?(":")
      event = try event_of(taken.frame)
      events = events.push(event)
      done = text_of(event, "type") == last
    end
  end

  ok(Read(feed: current, events: events))
end

def types_of(read: Read) -> List[String] = read.events.map { |event| text_of(event, "type") }

def recorded(file: String) -> Result[List[JSON.Value]]
  document = try JSON.parse(try File.read_text("tests/fixtures/opencode/events/#{file}"))
  ok(items_of(field(document, "timeline")))
end

# The frames of a recording of OpenCode of the type, as the `data` objects.
def recorded_data(file: String, type: String) -> Result[List[JSON.Value]]
  frames = try recorded(file)
  ok(
    frames.select { |item| text_of(field(item, "event"), "type") == type }
      .map { |item| field(field(item, "event"), "data") },
  )
end

# What the machine makes of the Finn events of a recording, the frames it gives.
def translated(file: String, version: String) -> Result[List[Turn.Frame]]
  track = Events.Track()
  out: List[Turn.Frame] = []
  for item in try recorded(file)
    seen = Extensions.Seen(
      session: "s1-fx",
      root: "/fixture-work",
      name: text_of(item, "event"),
      data: field(item, "data"),
    )

    stepped = Events.step(track, seen, version)
    track = stepped.track
    out = out + stepped.frames
  end

  ok(out)
end

# The recorded events of Finn become the events of OpenCode that the recordings of OpenCode show: a turn that is
# stopped, one that fails and one that ends are the executions that start and end as interrupted, failed and
# succeeded, with the data keys of the recordings, and the usage of a call the session's.
def test_finn_events_become_the_events_of_opencode() -> Result[Void]
  stop = try translated("finn.stop.json", "9")
  try Test.eq(
    stop.map { |frame| frame.type },
    [
      "session.execution.started",
      "session.execution.interrupted",
      "session.execution.started",
      "session.usage.updated",
      "session.execution.interrupted",
    ],
  )

  failure = try translated("finn.failure.json", "9")
  try Test.eq(failure.map { |frame| frame.type }, ["session.execution.started", "session.execution.failed"])

  tool = try translated("finn.tool.json", "9")
  try Test.eq(
    tool.map { |frame| frame.type },
    ["session.execution.started", "session.usage.updated", "session.usage.updated", "session.execution.succeeded"],
  )

  for pair in [
    Compared(frame: stop[1], file: "oc.interrupt.json"),
    Compared(frame: failure[1], file: "oc.failure.json"),
    Compared(frame: tool[3], file: "oc.session.json"),
    Compared(frame: tool[0], file: "oc.interrupt.json"),
    Compared(frame: tool[1], file: "oc.session.json"),
  ]
    wanted = try recorded_data(pair.file, pair.frame.type)
    try Test.assert(not wanted.empty?, "no recorded #{pair.frame.type} in #{pair.file}")
    try Test.eq(keys_of(try JSON.parse(pair.frame.data)), keys_of(wanted[0]))
  end

  try Test.eq(text_of(try JSON.parse(stop[1].data), "reason"), "user")
  try Test.eq(
    text_of(field(try JSON.parse(failure[1].data), "error"), "message"),
    "llm: HTTP 500: fake provider exploded",
  )

  ok()
end

# A chat as the app's other clients see it: the stream says it is connected, then a session made through either API,
# its rename, a turn (it starts, tokens count, it ends: the event that ends it is named as the read names the idle
# row, so the row the app makes from it is the one a read gives) and its delete, in the same order to every client.
def test_the_stream_tells_what_happens_to_sessions() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"], compat_password: "secret")) do |h|
    one = try opened(h, "/api/event")
    two = try opened(h, "/api/event")
    body = "{\"id\":\"ses_ev1\",\"location\":{\"directory\":\"#{h.work}\"}}"
    _ = try api(h, "POST", "/api/session", body)
    _ = try H.new_session(h)
    _ = try api(h, "PATCH", "/api/session/ses_ev1", "{\"title\":\"Named\"}")
    _ = try api(h, "POST", "/api/session/ses_ev1/prompt", "{\"id\":\"msg_ev000001\",\"text\":\"Hi\"}")
    _ = try H.idle(h, "ses_ev1")
    read = try api(h, "GET", "/api/session/ses_ev1/message?order=asc", "")
    idle_ids = items_of(field(try JSON.parse(try String.from_bytes(read.body)), "data")).select { |m|
      text_of(m, "type") == "idle"
    }

    _ = try api(h, "DELETE", "/api/session/ses_ev1", "")
    words = ["session.text.delta", "session.text.delta", "session.text.delta", "session.text.delta"]
    wanted = [
      "server.connected",
      "session.created",
      "session.created",
      "session.renamed",
      "session.inbox.enqueued",
      "session.execution.started",
      "session.inbox.delivered",
      "session.step.started",
      "session.step.first-token",
      "session.text.started",
    ]

    wanted = wanted + words + words + ["session.text.delta", "session.text.delta"]
    wanted = (
      wanted +
      [
        "session.usage.updated",
        "session.text.ended",
        "session.step.streamed",
        "session.step.ended",
        "session.execution.succeeded",
        "session.deleted",
      ]
    )

    first = try read_until(one, "session.deleted")
    try Test.eq(types_of(first), wanted)
    second = try read_until(two, "session.deleted")
    try Test.eq(types_of(second), wanted)
    connected = first.events[0]
    try Test.assert(text_of(connected, "id").start_with?("evt_"), "id of server.connected")
    try Test.assert(not text_of(field(connected, "data"), "stream").empty?, "no stream id")
    created = first.events[1]
    recorded_created = try recorded_data("oc.session.json", "session.created")
    wanted_keys = keys_of(recorded_created[0])
    try Test.eq(keys_of(field(created, "data")), wanted_keys)
    try Test.eq(text_of(field(created, "data"), "sessionID"), "ses_ev1")
    try Test.eq(text_of(field(field(created, "data"), "location"), "directory"), h.work)
    try Test.eq(text_of(field(first.events[3], "data"), "title"), "Named")
    # The app makes the idle row of an execution's end from its event id by `evt_` to `msg_`
    # (packages/schema/src/session-message.ts:26): the row a read gives has that id.
    try Test.eq(idle_ids.size, 1)
    try Test.eq(text_of(first.events[first.events.size - 2], "id").replace("evt_", "msg_"), text_of(idle_ids[0], "id"))
    try Test.eq(text_of(idle_ids[0], "id"), "msg_ev000001.idle")
    # The envelopes carry what OpenCode's do, `durable` apart: no `location` on an execution, a usage or a delete.
    recorded_events = try recorded("oc.session.json") + try recorded("oc.turn.json")
    for at in [0, 1, 4, 5, 6, 7, 8, 9, 10, 20, 21, 22, 23, 24, 25]
      shown = recorded_events.select { |r| text_of(field(r, "event"), "type") == text_of(first.events[at], "type") }
      try Test.assert(not shown.empty?, "no recorded #{text_of(first.events[at], "type")}")
      try Test.eq(keys_of(first.events[at]), keys_of(field(shown[0], "event")).select { |k| k != "durable" })
    end

    left(first.feed)
    left(second.feed)
    ok()
  end
end

def listed_ids(h: H.Harness, query: String) -> Result[List[String]]
  answer = try api(h, "GET", "/api/session?#{query}", "")
  ok(items_of(field(try JSON.parse(try String.from_bytes(answer.body)), "data")).map { |s| text_of(s, "id") }.sort)
end

def archived_time(h: H.Harness, sid: String) -> Result[Optional[Int]]
  answer = try api(h, "GET", "/api/session/#{sid}", "")
  time = field(field(try JSON.parse(try String.from_bytes(answer.body)), "data"), "time")
  case JSON.int(field(time, "archived"))
    ok(at) -> ok(some(at))
    error(_) -> ok(none)
  end
end

# An archive during a turn leaves the turn running, is told once to the other clients, moves the session between the
# filters of the list (page by page too), stays after a restart and not in a fork, and is undone by a restore. A
# refused body changes nothing.
def test_a_session_is_archived_and_restored() -> Result[Void]
  setup = H.Setup(replies: ["text.sse@part"], compat_password: "secret")
  H.using(setup) do |h|
    feed = try opened(h, "/api/event?types=session.renamed&types=session.archived&types=session.unarchived")
    for sid in ["ses_a", "ses_b", "ses_c"]
      _ = try made(h, sid)
    end

    sub = try H.subscribe(h, "ses_a")
    _ = try prompt(h, "ses_a", "msg_a0000001", "Hi")
    sub = try H.until(sub, Protocol.EventKind.TextDelta)
    for refused in ["{\"title\":\"No\",\"archived\":1}", "{\"archived\":true,\"permissions\":[]}"]
      try Test.eq((try api(h, "PATCH", "/api/session/ses_a", refused)).status, 400)
    end

    both = "{\"title\":\"Done\",\"archived\":true}"
    for body in [both, "{\"archived\":true}"]
      try Test.eq((try api(h, "PATCH", "/api/session/ses_a", body)).status, 204)
    end

    try Test.eq((try H.session(h, "ses_a")).turn_id.some?, true)
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    try Test.assert((try archived_time(h, "ses_a")).some?, "time.archived")
    try Test.eq(try listed_ids(h, "archived=true"), ["ses_a"])
    try Test.eq(try listed_ids(h, "archived=false"), ["ses_b", "ses_c"])
    try Test.eq(try listed_ids(h, ""), ["ses_a", "ses_b", "ses_c"])
    first = try JSON.parse(try String.from_bytes((try api(h, "GET", "/api/session?archived=false&limit=1", "")).body))
    cursor = text_of(field(first, "cursor"), "next").replace("%", "%25").replace("|", "%7C")
    paged = items_of(field(first, "data")).map { |s| text_of(s, "id") }
    try Test.eq((paged + try listed_ids(h, "limit=1&cursor=#{cursor}")).sort, ["ses_b", "ses_c"])

    fork = try Protocol.decode_branched((try H.post(h, Protocol.fork_path("ses_a"), "{}")).text)
    native = (try Protocol.decode_session_list((try H.get(h, Protocol.SESSIONS_PATH)).text)).sessions
    try Test.eq(native.select { |s| s.archived_ms.some? }.map { |s| s.id }, ["ses_a"])
    try Test.eq((try H.session(h, fork.id)).archived_ms, none)

    H.restarted(h, setup, "") do |r|
      try Test.eq(try listed_ids(r, "archived=true"), ["ses_a"])
      again = try opened(r, "/api/event?types=session.archived&types=session.unarchived")
      for _try in 1..2
        try Test.eq((try api(r, "PATCH", "/api/session/ses_a", "{\"archived\":false}")).status, 204)
      end

      try Test.eq(try listed_ids(r, "archived=true"), [])
      try Test.eq(try archived_time(r, "ses_a"), none)
      _ = try api(r, "PATCH", "/api/session/ses_b", "{\"archived\":true}")
      told = try read_until(again, "session.archived")
      left(told.feed)
      try Test.eq(types_of(told), ["server.connected", "session.unarchived", "session.archived"])
      read = try read_until(feed, "session.archived")
      left(read.feed)
      try Test.eq(types_of(read), ["server.connected", "session.renamed", "session.archived"])
      data = field(read.events.last, "data")
      Test.eq([keys_of(data), [text_of(data, "sessionID")]], [["sessionID"], ["ses_a"]])
    end
  end
end

# A turn that is stopped and one that fails end their executions as interrupted (by the user) and failed (with what the
# model's server said), each with the event id that names its idle row; a stream that asked for those types gets them
# and nothing else, the first frame apart.
def test_stopped_and_failed_turns_end_their_executions() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse@part", "400:bad_request.json"], compat_password: "secret")) do |h|
    feed = try opened(h, "/api/event?types=session.execution.interrupted&types=session.execution.failed")
    _ = try api(h, "POST", "/api/session", "{\"id\":\"ses_out1\",\"location\":{\"directory\":\"#{h.work}\"}}")
    watch = try H.subscribe(h, "ses_out1")
    _ = try api(h, "POST", "/api/session/ses_out1/prompt", "{\"id\":\"msg_stop0001\",\"text\":\"Go\"}")
    watch = try H.until(try H.until(watch, Protocol.EventKind.TextDelta), Protocol.EventKind.TextDelta)
    _ = try api(h, "POST", "/api/session/ses_out1/interrupt", "")
    watch = try H.until(watch, Protocol.EventKind.TurnFinished)
    H.close(watch)
    H.release(h)
    _ = try H.idle(h, "ses_out1")
    _ = try api(h, "POST", "/api/session/ses_out1/prompt", "{\"id\":\"msg_fail0002\",\"text\":\"Again\"}")
    read = try read_until(feed, "session.execution.failed")
    try Test.eq(types_of(read), ["server.connected", "session.execution.interrupted", "session.execution.failed"])
    stopped = read.events[1]
    try Test.eq([text_of(stopped, "id"), text_of(field(stopped, "data"), "reason")], ["evt_stop0001.idle", "user"])
    failed = read.events[2]
    try Test.eq(text_of(failed, "id"), "evt_fail0002.idle")
    problem = field(field(failed, "data"), "error")
    try Test.assert(not text_of(problem, "type").empty?, "no error type: #{JSON.encode(failed)}")
    try Test.assert(text_of(problem, "message").include?("400"), "the model's answer is lost: #{JSON.encode(failed)}")
    left(read.feed)
    ok()
  end
end

def prompt(h: H.Harness, sid: String, id: String, text: String) -> Result[HTTP.Response]
  api(h, "POST", "/api/session/#{sid}/prompt", "{\"id\":\"#{id}\",\"text\":\"#{text}\"}")
end

def made(h: H.Harness, sid: String) -> Result[HTTP.Response]
  api(h, "POST", "/api/session", "{\"id\":\"#{sid}\",\"location\":{\"directory\":\"#{h.work}\"}}")
end

# The ids of the idle rows that a read of the session's messages gives.
def idle_rows(h: H.Harness, sid: String) -> Result[List[String]]
  read = try api(h, "GET", "/api/session/#{sid}/message?order=asc", "")
  rows = items_of(field(try JSON.parse(try String.from_bytes(read.body)), "data"))
  ok(rows.select { |m| text_of(m, "type") == "idle" }.map { |m| text_of(m, "id") })
end

# The ids that the app makes the idle rows of the ends of the executions from (`evt_` to `msg_`), `count` of them.
def ended_ids(feed: Feed, count: Int) -> Result[List[String]]
  ids: List[String] = []
  current = feed
  while ids.size < count
    taken = try next_frame(current)
    current = taken.feed
    if not taken.frame.start_with?(":")
      event = try event_of(taken.frame)
      if text_of(event, "type") != "server.connected"
        ids = ids.push(text_of(event, "id").replace("evt_", "msg_"))
      end
    end
  end

  left(current)
  ok(ids)
end

def ends_only() -> String
  "/api/event?types=session.execution.succeeded&types=session.execution.failed&types=session.execution.interrupted"
end

# The end of a turn is named as the read names its idle row, which hangs on the last user message that the turn read:
# a message steered into it, when it read one (and not one that was queued and never read, as the stop dropped it), or
# the last of the messages that the turn started from together. Each case checks the id of the end event, under the
# app's `evt_` to `msg_` rule, against the idle row of the read.
def test_the_end_of_a_turn_is_named_after_the_last_message_it_read() -> Result[Void]
  setup = H.Setup(replies: ["text.sse"], compat_password: "secret")
  H.using(setup) do |h|
    feed = try opened(h, ends_only())
    _ = try made(h, "ses_idle1")
    _ = try prompt(h, "ses_idle1", "msg_plain001", "Hi")
    _ = try H.idle(h, "ses_idle1")
    try Test.eq(try ended_ids(feed, 1), try idle_rows(h, "ses_idle1"))
    ok()
  end
end

def test_the_end_of_a_steered_turn_is_named_after_the_steered_message() -> Result[Void]
  setup = H.Setup(replies: ["write_file.sse", "text.sse"], compat_password: "secret")
  H.using(setup) do |h|
    feed = try opened(h, ends_only())
    _ = try made(h, "ses_idle2")
    watch = try H.subscribe(h, "ses_idle2")
    _ = try prompt(h, "ses_idle2", "msg_steer001", "Write it")
    watch = try H.until(watch, Protocol.EventKind.ApprovalRequested)
    _ = try prompt(h, "ses_idle2", "msg_steer002", "Also hi")
    _ = try H.approve(h, "ses_idle2", (try H.approval(watch)).approval_id, Protocol.Decision.Allow)
    watch = try H.until(watch, Protocol.EventKind.TurnFinished)
    H.close(watch)
    _ = try H.idle(h, "ses_idle2")
    ended = try ended_ids(feed, 1)
    try Test.eq(ended, ["msg_steer002.idle"])
    try Test.eq(ended, try idle_rows(h, "ses_idle2"))
    ok()
  end
end

def test_the_end_of_a_merged_turn_is_named_after_its_last_message() -> Result[Void]
  # The first turn fails with two messages unread, which the next turn starts from together.
  setup = H.Setup(replies: ["400:bad_request.json@hold", "text.sse"], compat_password: "secret")
  H.using(setup) do |h|
    feed = try opened(h, ends_only())
    _ = try made(h, "ses_idle3")
    watch = try H.subscribe(h, "ses_idle3")
    _ = try prompt(h, "ses_idle3", "msg_merge001", "First")
    watch = try H.until(watch, Protocol.EventKind.TurnStarted)
    _ = try prompt(h, "ses_idle3", "msg_merge002", "Second")
    _ = try prompt(h, "ses_idle3", "msg_merge003", "Third")
    H.release(h)
    watch = try H.until(try H.until(watch, Protocol.EventKind.TurnFinished), Protocol.EventKind.TurnFinished)
    H.close(watch)
    _ = try H.idle(h, "ses_idle3")
    rows = try idle_rows(h, "ses_idle3")
    try Test.eq(rows, ["msg_merge001.idle", "msg_merge003.idle"])
    try Test.eq(try ended_ids(feed, 2), rows)
    ok()
  end
end

def test_the_end_of_a_stopped_turn_is_named_after_the_last_message_it_read() -> Result[Void]
  setup = H.Setup(replies: ["write_file.sse", "text.sse@part"], compat_password: "secret")
  H.using(setup) do |h|
    feed = try opened(h, ends_only())
    _ = try made(h, "ses_idle4")
    watch = try H.subscribe(h, "ses_idle4")
    _ = try prompt(h, "ses_idle4", "msg_halt0001", "Write it")
    watch = try H.until(watch, Protocol.EventKind.ApprovalRequested)
    _ = try prompt(h, "ses_idle4", "msg_halt0002", "Also hi")
    _ = try H.approve(h, "ses_idle4", (try H.approval(watch)).approval_id, Protocol.Decision.Allow)
    watch = try H.until(try H.until(watch, Protocol.EventKind.MessageDelivered), Protocol.EventKind.TextDelta)
    _ = try prompt(h, "ses_idle4", "msg_halt0003", "Never read")
    _ = try api(h, "POST", "/api/session/ses_idle4/interrupt", "")
    watch = try H.until(watch, Protocol.EventKind.TurnFinished)
    H.close(watch)
    H.release(h)
    _ = try H.idle(h, "ses_idle4")
    ended = try ended_ids(feed, 1)
    try Test.eq(ended, ["msg_halt0002.idle"])
    try Test.eq(ended, try idle_rows(h, "ses_idle4"))
    ok()
  end
end

# A user message of a /v1 client that is not an `msg_` id is named for the app as `msg_~` and the id, in the read and
# in the end event alike: `~` is not in any id a client may send, so it takes no real id's place.
def test_a_message_id_that_is_not_the_apps_is_named_one_way() -> Result[Void]
  setup = H.Setup(replies: ["text.sse"], compat_password: "secret")
  H.using(setup) do |h|
    feed = try opened(h, ends_only())
    id = try H.new_session(h)
    _ = try H.send_as(h, id, "Hi", "abc")
    _ = try H.idle(h, id)
    ended = try ended_ids(feed, 1)
    try Test.eq(ended, ["msg_~abc.idle"])
    try Test.eq(ended, try idle_rows(h, Translate.session_id(id)))
    ok()
  end
end

# What is refused is refused before a place is taken: no password, a page of another origin, a `types` that OpenCode
# 2.5.1 answers a 400 (an unknown name, a comma list, a query that does not decode) and a HEAD, which gets the headers
# of the stream and no stream. The connections that are open are counted, the one past the limit is the typed 503, and
# the heartbeat goes out while nothing happens.
def test_the_stream_refuses_counts_and_beats() -> Result[Void]
  setup = H.Setup(replies: [], compat_password: "secret", compat_heartbeat_ms: 20, compat_streams_max: 2)
  H.using(setup) do |h|
    hub = h.server.hub.unwrap!
    open_options = HTTP.ClientOptions(timeout_ms: 10_000)
    bare = try HTTP.open("GET", "#{h.compat_url}/api/event", "".bytes, [], open_options)
    try Test.eq(bare.status, 401)
    foreign = HTTP.Header(name: "Origin", value: "https://evil.example")
    site = HTTP.Header(name: "Sec-Fetch-Site", value: "cross-site")
    other = try HTTP.open("GET", "#{h.compat_url}/api/event", "".bytes, [AUTH, foreign, site], open_options)
    try Test.eq(other.status, 403)
    for query in ["types=nope", "types=session.created,session.deleted", "types=", "types=%ZZ"]
      refused = try api(h, "GET", "/api/event?#{query}", "")
      body = try JSON.parse(try String.from_bytes(refused.body))
      try Test.eq(refused.status, 400)
      try Test.eq([text_of(body, "_tag"), text_of(body, "kind")], ["InvalidRequestError", "Query"])
    end

    head = try api(h, "HEAD", "/api/event", "")
    try Test.eq(head.status, 200)
    try Test.eq(head.body.empty?, true)
    kinds = head.headers.select { |header| header.name.downcase == "content-type" }.map { |header| header.value }
    try Test.eq(kinds, ["text/event-stream"])
    try Test.eq(Hub.connections(hub), 0)
    one = try opened(h, "/api/event?types=rpc.x&types=session.created")
    two = try opened(h, "/api/event")
    one = (try next_frame(one)).feed
    try Test.eq((try next_frame(one)).frame, ": heartbeat")
    full = try HTTP.open("GET", "#{h.compat_url}/api/event", "".bytes, [AUTH], open_options)
    try Test.eq(full.status, 503)
    body = try JSON.parse(try String.from_bytes(try full.body.recv(WAIT_MS)))
    problem = [text_of(body, "_tag"), text_of(body, "message")]
    try Test.eq(problem, ["ServiceUnavailableError", "too many event streams: 2 are open"])
    left(one)
    left(two)
    ok()
  end
end

# A client that leaves gives its place back within the hub's tick (a second), also at the default heartbeat of 15 s:
# the hub finds out when it looks, since nothing tells it, so this test waits on the count and not on an event.
def test_a_client_that_left_gives_its_place_back() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret", compat_streams_max: 1)) do |h|
    hub = h.server.hub.unwrap!
    one = try opened(h, "/api/event")
    one = (try next_frame(one)).feed
    try Test.eq(Hub.connections(hub), 1)
    left(one)
    began = Time.monotonic_ms
    try Test.eq(try connections_down_to(hub, 0), true)
    try Test.assert(
      Time.monotonic_ms - began < 2500,
      "the client's place came back after #{Time.monotonic_ms - began} ms",
    )

    again = try opened(h, "/api/event")
    left(again)
    ok()
  end
end

# The count of the connections goes down when their pumps end, which the hub has no event for (a client leaving, a
# timeout): the tests that cannot wait on the end of a connection's own stream wait on it, for at most `WAIT_MS`.
def connections_down_to(hub: Hub.Hub, wanted: Int) -> Result[Bool]
  deadline = Time.monotonic_ms + WAIT_MS
  while Hub.connections(hub) > wanted and Time.monotonic_ms < deadline
    Task.sleep(5)
  end

  ok(Hub.connections(hub) <= wanted)
end

# Reads a connection until a piece has `text`.
def probe_until(out: Channel[Bytes], text: String) -> Result[Void]
  done = false
  while not done
    done = String.from_bytes(try out.recv(WAIT_MS)).unwrap_or("").include?(text)
  end

  ok()
end

def rename_seen(title: String) -> Extensions.Seen
  Extensions.Seen(
    session: "s1-a",
    root: "/work",
    name: "session_renamed",
    data: JSON.object({"title": JSON.from(title)}),
  )
end

def deleted_seen(session: String) -> Extensions.Seen
  Extensions.Seen(
    session: session,
    root: "/work",
    name: "session_ended",
    data: JSON.object({"reason": JSON.from("deleted")}),
  )
end

def turn_seen(session: String, name: String, data: String) -> Result[Extensions.Seen]
  ok(Extensions.Seen(session: session, root: "/work", name: name, data: try JSON.parse(data)))
end

def test_a_child_announces_only_its_lifetime_in_the_parent_project() -> Result[Void]
  child = deleted_seen("s2-b").with(parent: some("s1-a"), root: "/work/sub", project_root: some("/work"))
  started = child.with(name: "session_started", data: JSON.object({"new": JSON.from(true)}))
  frames = Events.step(Events.Track(), started, "9").frames
  try Test.eq(frames.map { |frame| frame.directory }, ["/work"])
  data = try JSON.parse(frames[0].data)
  try Test.eq(text_of(data, "projectID"), Translate.project_id("/work"))
  try Test.eq(text_of(field(data, "location"), "directory"), "/work/sub")
  for reason in ["deleted", "parent_ended", "stopping"]
    ended = child.with(data: JSON.object({"reason": JSON.from(reason)}))
    types = Events.step(Events.Track(), ended, "9").frames.map { |frame| frame.type }
    if reason == "stopping"
      try Test.eq(types.size, 0)
    else
      try Test.eq(types, ["session.deleted"])
    end
  end

  ok()
end

# A fold finished becomes the app's `session.compaction.ended`, with the session, the reason and the summary
# text, as OpenCode's event carries them.
def test_a_compaction_finished_becomes_the_ended_event_of_opencode() -> Result[Void]
  seen = try turn_seen(
    "s1-fold",
    "compaction_finished",
    "{\"reason\":\"manual\",\"text\":\"Summary so far.\",\"from\":1,\"to\":4}",
  )

  stepped = Events.step(Events.Track(), seen, "9")
  try Test.eq(stepped.frames.map { |frame| frame.type }, ["session.compaction.ended"])
  data = try JSON.parse(stepped.frames[0].data)
  try Test.eq(text_of(data, "sessionID"), Translate.session_id("s1-fold"))
  try Test.eq(text_of(data, "reason"), "manual")
  Test.eq(text_of(data, "text"), "Summary so far.")
end

# Ends a hub of a test and waits for its task, so no task is left behind.
def finish(hub: Hub.Hub) -> Result[Void]
  Hub.close(hub)
  _ = Task.await(hub.observer.task, WAIT_MS)
  ok()
end

# The pieces of a connection up to its end.
def read_out(out: Channel[Bytes]) -> List[String]
  pieces: List[String] = []
  open = true
  while open
    case out.recv(WAIT_MS)
      ok(piece) -> pieces = pieces.push(String.from_bytes(piece).unwrap_or(""))
      error(_) -> open = false
    end
  end

  pieces
end

# A client that reads nothing is closed, not waited for: its queue is full, so the next event ends it after the ones it
# had, and the hub goes on for the others. An inbox that lost events ends every connection, since each would go on with
# a gap. Neither holds the hub or a session. The `probe` wants only the deleted sessions, which come after the rest, so
# when it has one the hub has given every event before it.
def test_a_connection_that_falls_behind_is_closed_and_the_hub_goes_on() -> Result[Void]
  hub = Hub.start(Hub.Options(queue: 2, send_ms: 60_000, heartbeat_ms: 60_000))
  slow = try Hub.open(hub, [])
  probe = try Hub.open(hub, ["session.deleted"])
  for number in 1..400
    try hub.observer.inbox.send(rename_seen("t#{number}"), WAIT_MS)
  end

  try hub.observer.inbox.send(deleted_seen("s-before"), WAIT_MS)
  try probe_until(probe, "s-before")
  seen = read_out(slow)
  try Test.assert(slow.closed?, "the connection that fell behind was not closed")
  try Test.assert(seen.size < 401, "the slow connection got #{seen.size} pieces")
  try Test.assert(seen[0].include?("server.connected"), seen[0])
  try Test.eq(Hub.connections(hub), 1)
  try hub.observer.inbox.send(deleted_seen("s-after"), WAIT_MS)
  try probe_until(probe, "s-after")
  _ = ATS.add(hub.observer.dropped, "dropped", 1)
  try hub.observer.inbox.send(rename_seen("gap"), WAIT_MS)
  _ = read_out(probe)
  try Test.eq(Hub.connections(hub), 0)
  Hub.close(hub)
  _ = Task.await(hub.observer.task, WAIT_MS)
  Test.eq(Hub.open(hub, []).ok?, false)
end

# A client that never reads is cut off once a piece waits `send_ms` for it, with the pieces it had; nothing waits for
# it before that. This waits on the count, as the cut-off is a timeout.
def test_a_client_that_never_reads_is_cut_off() -> Result[Void]
  hub = Hub.start(Hub.Options(queue: 64, send_ms: 30, heartbeat_ms: 60_000))
  stalled = try Hub.open(hub, [])
  for number in 1..30
    try hub.observer.inbox.send(rename_seen("t#{number}"), WAIT_MS)
  end

  try Test.eq(try connections_down_to(hub, 0), true)
  try Test.assert(read_out(stalled).size < 31, "the stalled client got all the pieces")
  finish(hub)
end

# The stop of the hub gives a connection the frames that were queued for it first: it ends when its queue is empty, not
# when the hub's task is gone.
def test_the_last_frames_of_a_stop_reach_the_client() -> Result[Void]
  hub = Hub.start(Hub.Options(queue: 4096, send_ms: 60_000, heartbeat_ms: 60_000))
  one = try Hub.open(hub, [])
  for number in 1..300
    try hub.observer.inbox.send(rename_seen("t#{number}"), WAIT_MS)
  end

  Hub.close(hub)
  _ = Task.await(hub.observer.task, WAIT_MS)
  pieces = read_out(one)
  try Test.eq(pieces.size, 301)
  Test.assert(pieces[300].include?("t300"), pieces[300])
end

def counted_deltas(out: Channel[Bytes]) -> Int
  count = 0
  for piece in read_out(out)
    if piece.include?("session.text.delta")
      count = count + 1
    end
  end

  count
end

# A client that keeps up is not closed however fast the text comes: a turn of 1200 deltas, sent at once and faster than
# a model gives them, reaches a connection whose queue holds 512 whole, while a connection that reads nothing beside it
# is cut off and the hub goes on.
def test_a_high_rate_of_deltas_closes_no_healthy_client() -> Result[Void]
  hub = Hub.start(Hub.Options(queue: 512, send_ms: 60_000, heartbeat_ms: 60_000))
  healthy = try Hub.open(hub, [])
  stalled = try Hub.open(hub, [])
  reader = Task.spawn(&counted_deltas, healthy)
  started = try turn_seen("s1-a", "turn_started", "{\"turn_id\":\"t1\",\"message_id\":\"msg_a\"}")
  try hub.observer.inbox.send(started, WAIT_MS)
  piece = try turn_seen("s1-a", "text_delta", "{\"text\":\"word \"}")
  for _number in 1..1200
    try hub.observer.inbox.send(piece, WAIT_MS)
  end

  ended = try turn_seen("s1-a", "turn_finished", "{\"turn_id\":\"t1\",\"stop_reason\":\"end_turn\"}")
  try hub.observer.inbox.send(ended, WAIT_MS)
  try finish(hub)
  counted = case Task.await(reader, 60_000)
    Await.Done(count) -> count
    Await.TimedOut -> -1
  end

  try Test.eq(counted, 1200)
  _ = read_out(stalled)
  try Test.assert(stalled.closed?, "the connection that reads nothing was not cut off")
  ok()
end

def started_seen(session: String) -> Result[Extensions.Seen]
  data = "{\"turn_id\":\"t1\",\"message_id\":\"msg_a\",\"messages\":[{\"id\":\"msg_a\",\"text\":\"Hi\"}]}"
  turn_seen(session, "turn_started", data)
end

def has_piece(pieces: List[String], type: String) -> Bool = pieces.any? { |piece| piece.include?(type) }

# A text of more than a million characters in one piece is told whole and the hub goes on: the frames after it
# reach the client.
def test_a_text_of_more_than_a_million_characters_reaches_the_client() -> Result[Void]
  hub = Hub.start(Hub.Options(heartbeat_ms: 60_000, queue: 64))
  one = try Hub.open(hub, [])
  half = (1..60_000).to_a.map { |_i| "0123456789" }.join("")
  try hub.observer.inbox.send(try started_seen("s1-a"), WAIT_MS)
  for _i in 1..2
    try hub.observer.inbox.send(try turn_seen("s1-a", "text_delta", "{\"text\":\"#{half}\"}"), WAIT_MS)
  end

  ended = try turn_seen("s1-a", "turn_finished", "{\"turn_id\":\"t1\",\"stop_reason\":\"end_turn\"}")
  try hub.observer.inbox.send(ended, WAIT_MS)
  try Test.eq(hub.observer.task.alive?, true)
  try finish(hub)
  pieces = read_out(one)
  try Test.eq(has_piece(pieces, "session.text.ended"), true)
  Test.eq(has_piece(pieces, "session.execution.succeeded"), true)
end

# An event that cannot be translated ends nothing but its session's turn: the connections are closed (a gap is
# left in what they were told, so the clients read again), the session's track is dropped, and the hub goes on
# for a client that connects after.
def crashing(track: Events.Track, seen: Extensions.Seen, version: String) -> Events.Stepped
  if seen.name == "text_delta"
    nothing: Optional[Int] = none
    _ = nothing.unwrap!
  end

  Events.step(track, seen, version)
end

def test_an_event_that_cannot_be_translated_does_not_end_the_hub() -> Result[Void]
  hub = Hub.start(
    Hub.Options(heartbeat_ms: 60_000, stepper: some(->(track, seen, version) { crashing(track, seen, version) })),
  )

  before = try Hub.open(hub, [])
  try hub.observer.inbox.send(try started_seen("s1-a"), WAIT_MS)
  try hub.observer.inbox.send(try turn_seen("s1-a", "text_delta", "{\"text\":\"word \"}"), WAIT_MS)
  first = read_out(before)
  try Test.eq(has_piece(first, "session.execution.started"), true)
  try Test.eq(hub.observer.task.alive?, true)
  try Test.eq(Hub.tracked(hub), 0)
  after = try Hub.open(hub, [])
  try hub.observer.inbox.send(try started_seen("s1-b"), WAIT_MS)
  try finish(hub)
  Test.eq(has_piece(read_out(after), "session.execution.started"), true)
end

# The hub's task is gone (it crashed, here it is cancelled): its connections end, with nothing but the pieces they had,
# and no new one is taken.
def test_a_hub_whose_task_ended_ends_its_connections() -> Result[Void]
  hub = Hub.start(Hub.Options(heartbeat_ms: 20))
  waiting = try Hub.open(hub, [])
  Task.cancel(hub.observer.task)
  _ = read_out(waiting)
  try Test.eq(Hub.connections(hub), 0)
  Test.eq(Hub.open(hub, []).ok?, false)
end

# The hub keeps what it needs and no more: a session has an entry only while a turn runs, an idle one and a deleted one
# none; a connection that left is out of its table with the next event; a subagent's turn has none. The probe gives
# the moment: the events before its own are done.
def test_the_hub_keeps_no_entry_for_what_is_gone() -> Result[Void]
  hub = Hub.start(Hub.Options(heartbeat_ms: 20))
  probe = try Hub.open(hub, ["session.deleted"])
  gone = try Hub.open(hub, [])
  started = try turn_seen("s1-a", "turn_started", "{\"turn_id\":\"t1\",\"message_id\":\"msg_a\"}")
  ended = try turn_seen("s1-a", "turn_finished", "{\"turn_id\":\"t1\",\"stop_reason\":\"end_turn\"}")
  child = started.with(session: "s1-child", parent: some("s1-a"))
  try hub.observer.inbox.send(started, WAIT_MS)
  try hub.observer.inbox.send(child, WAIT_MS)
  try hub.observer.inbox.send(started.with(session: "s2-b"), WAIT_MS)
  try hub.observer.inbox.send(deleted_seen("s-1"), WAIT_MS)
  try probe_until(probe, "s-1")
  try Test.eq([Hub.tracked(hub), Hub.listed(hub)], [2, 2])
  try hub.observer.inbox.send(ended, WAIT_MS)
  try hub.observer.inbox.send(deleted_seen("s2-b"), WAIT_MS)
  gone.close
  try Test.eq(try connections_down_to(hub, 1), true)
  try hub.observer.inbox.send(deleted_seen("s-2"), WAIT_MS)
  try probe_until(probe, "s-2")
  try Test.eq([Hub.tracked(hub), Hub.listed(hub)], [0, 1])
  try finish(hub)
  _ = read_out(probe)
  ok()
end

# A read that waits for the frames of the view to leave the queues (`Hub.flushed`) is answered after them: while a
# connection holds frames that its pump has not passed on, it gives up after the time it was given, and once they are
# read it answers at once. A hub that stopped or never saw the session has no view.
def test_a_read_waits_for_the_frames_of_its_view_and_not_for_a_client_that_does_not_read() -> Result[Void]
  hub = Hub.start(Hub.Options(heartbeat_ms: 60_000))
  stalled = try Hub.open(hub, [])
  probe = try Hub.open(hub, ["session.deleted"])
  try hub.observer.inbox.send(try started_seen("s1-a"), WAIT_MS)
  for _i in 1..40
    try hub.observer.inbox.send(try turn_seen("s1-a", "text_delta", "{\"text\":\"word \"}"), WAIT_MS)
  end

  try hub.observer.inbox.send(deleted_seen("s-1"), WAIT_MS)
  try probe_until(probe, "s-1")
  try Test.eq(Hub.view(hub, "s1-a").some?, true)
  try Test.eq(Hub.view(hub, "s-other").some?, false)
  try Test.eq(Hub.flushed(hub, 20), false)
  for _i in 1..60
    _ = stalled.recv(20)
  end

  try Test.eq(Hub.flushed(hub, 20), true)
  try finish(hub)
  _ = read_out(stalled)
  _ = read_out(probe)
  try Test.eq(Hub.view(hub, "s1-a").some?, false)
  ok()
end

# A frame that waits is counted whichever it is, `server.connected` too: the hub's frames have not all left while the
# pump holds one, and the client reading a piece frees it. This waits out a timeout, which is the behavior.
def test_the_frames_have_not_left_while_one_is_still_to_go() -> Result[Void]
  hub = Hub.start(Hub.Options(queue: 64, send_ms: 60_000, heartbeat_ms: 60_000))
  out = try Hub.open(hub, ["session.renamed"])
  probe = try Hub.open(hub, ["session.deleted"])
  for number in 1..7
    try hub.observer.inbox.send(rename_seen("t#{number}"), WAIT_MS)
  end

  try hub.observer.inbox.send(deleted_seen("s-1"), WAIT_MS)
  try probe_until(probe, "s-1")
  try Test.eq(Hub.flushed(hub, WAIT_MS), true)
  try hub.observer.inbox.send(rename_seen("one more"), WAIT_MS)
  try hub.observer.inbox.send(deleted_seen("s-2"), WAIT_MS)
  try probe_until(probe, "s-2")
  try Test.eq(Hub.flushed(hub, 150), false)
  _ = out.recv(WAIT_MS)
  try Test.eq(Hub.flushed(hub, WAIT_MS), true)
  try finish(hub)
  _ = read_out(out)
  _ = read_out(probe)
  ok()
end

# The stop of the server does not wait for the streams: a client that never reads and never leaves is open when the
# server shuts down as `Core.serve` ends it (the harness's `shutdown`), and the stop ends its stream, which the client
# sees as the end of the body, and refuses the next one.
def test_the_stop_does_not_wait_for_the_streams() -> Result[Void]
  setup = H.Setup(replies: [], compat_password: "secret", shutdown: true)
  H.using(setup) do |h|
    hub = h.server.hub.unwrap!
    one = try opened(h, "/api/event")
    two = try opened(h, "/api/event")
    try Test.eq(Hub.connections(hub), 2)
    Server.shutdown(h.server, true)
    try Test.eq(Hub.connections(hub), 0)
    ended = next_frame((try next_frame(one)).feed)
    try Test.eq(ended.ok?, false)
    try Test.eq(Hub.open(hub, []).ok?, false)
    left(two)
    ok()
  end
end
