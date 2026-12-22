import HTTP from "std/http"
import Exchange from "../src/providers/exchange"
import Fake from "support/fake_llm"
import Hub from "../src/http/opencode_hub"
import H from "support/harness"
import Model from "support/app_model"
import Translate from "../src/http/opencode_sessions"
import Protocol from "pkg/protocol/protocol"

AUTH = HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")
JSON_TYPE = HTTP.Header(name: "Content-Type", value: "application/json")
WAIT_MS = 10_000
ENDS = ["session.execution.succeeded", "session.execution.failed", "session.execution.interrupted"]

# An open stream: the answer, and what was read of it that no frame has used yet.
struct Feed
  stream: HTTP.Stream
  buffer: String
end

# The frames of a stream up to the end of an execution, and the stream after them.
struct Read
  feed: Feed
  events: List[JSON.Value]
end

# A client that connected to the stream and read the messages: its feed, and the app it shows from that read.
struct Joined
  feed: Feed
  app: Model.App
end

def field(json: JSON.Value, key: String) -> JSON.Value = Model.field(json, key)

def text_of(json: JSON.Value, key: String) -> String = Model.text_of(json, key)

def api(h: H.Harness, method: String, path: String, body: String) -> Result[HTTP.Response]
  options = HTTP.ClientOptions(timeout_ms: 10_000)
  Exchange.whole(method, "#{h.compat_url}#{path}", body.bytes, [AUTH, JSON_TYPE], options)
end

def opened(h: H.Harness) -> Result[Feed]
  options = HTTP.ClientOptions(timeout_ms: 30_000)
  stream = try HTTP.open("GET", "#{h.compat_url}/api/event", "".bytes, [AUTH], options)
  try Test.eq(stream.status, 200)
  ok(Feed(stream: stream, buffer: ""))
end

def left(feed: Feed) -> Void
  feed.stream.body.close
  Task.cancel(feed.stream.done)
end

# The next event of the stream, the comments left out.
def next_event(feed: Feed) -> Result[Read]
  buffer = feed.buffer
  while true
    while not buffer.include?("\n\n")
      buffer = "#{buffer}#{try String.from_bytes(try feed.stream.body.recv(WAIT_MS))}"
    end

    cut = buffer.index_of("\n\n").unwrap_or(0)
    frame = buffer.slice(0, cut)
    buffer = buffer.slice(cut + 2, buffer.length - cut - 2)
    if frame.start_with?("data: ")
      event = try JSON.parse(frame.slice(6, frame.length - 6))
      return ok(Read(feed: feed.with(buffer: buffer), events: [event]))
    end
  end

  error("unreachable")
end

# The events up to the first of the types in `last` (its own included).
def read_until(feed: Feed, last: List[String]) -> Result[Read]
  events: List[JSON.Value] = []
  current = feed
  done = false
  while not done
    taken = try next_event(current)
    current = taken.feed
    events = events + taken.events
    done = last.include?(text_of(taken.events[0], "type"))
  end

  ok(Read(feed: current, events: events))
end

def keys_of(json: JSON.Value) -> List[String]
  case JSON.node(json)
    JSON.Node.Object(map) -> map.keys.sort
    _ -> []
  end
end

# Every key of the data of the turn's frames is one that OpenCode's frame of the type has in the recordings (the frames
# of `oc.turn.json`, one for each shape), and so is each key of the envelope.
def keys_are_opencodes(events: List[JSON.Value]) -> Result[Void]
  document = try JSON.parse(try File.read_text("tests/fixtures/opencode/events/oc.turn.json"))
  recorded = Model.items_of(field(document, "timeline")).map { |item| field(item, "event") }
  for event in events
    type = text_of(event, "type")
    like = recorded.select { |item| text_of(item, "type") == type }
    next if like.empty?

    for key in keys_of(field(event, "data"))
      try Test.assert(like.any? { |item| keys_of(field(item, "data")).include?(key) }, "#{type} has the key #{key}")
    end

    for key in keys_of(event)
      try Test.assert(like.any? { |item| keys_of(item).include?(key) }, "#{type} has the envelope key #{key}")
    end
  end

  ok()
end

# The words of the text that the deltas of `events` gave.
def said(events: List[JSON.Value]) -> String
  events.select { |event| text_of(event, "type") == "session.text.delta" }
    .map { |event| text_of(field(event, "data"), "delta") }
    .join("")
end

# The events up to the delta that makes the text say `needle`: where a held model stops.
def read_said(feed: Feed, needle: String) -> Result[Read]
  seen = try read_until(feed, ["session.text.delta"])
  while not said(seen.events).include?(needle)
    more = try read_until(seen.feed, ["session.text.delta"])
    seen = Read(feed: more.feed, events: seen.events + more.events)
  end

  ok(seen)
end

def types_of(events: List[JSON.Value]) -> List[String] = events.map { |event| text_of(event, "type") }

# The sequence of the types with the repeats of a delta folded in one, to read a sequence at a glance.
def folded(events: List[JSON.Value]) -> List[String]
  out: List[String] = []
  for type in types_of(events)
    if out.empty? or out.last != type or not type.end_with?(".delta")
      out = out.push(type)
    end
  end

  out
end

def made(h: H.Harness, sid: String) -> Result[HTTP.Response]
  api(h, "POST", "/api/session", "{\"id\":\"#{sid}\",\"location\":{\"directory\":\"#{h.work}\"}}")
end

def prompt(h: H.Harness, sid: String, id: String, text: String) -> Result[HTTP.Response]
  api(h, "POST", "/api/session/#{sid}/prompt", "{\"id\":\"#{id}\",\"text\":\"#{text}\"}")
end

def messages(h: H.Harness, sid: String) -> Result[JSON.Value]
  read = try api(h, "GET", "/api/session/#{sid}/message?order=asc", "")
  ok(field(try JSON.parse(try String.from_bytes(read.body)), "data"))
end

def fold(app: Model.App, events: List[JSON.Value]) -> Model.App
  shown = app
  for event in events
    shown = Model.apply(shown, event)
  end

  shown
end

# What the app shows after the stream of a turn is what it shows after it reads the messages: the same messages, the
# same parts in the same order with the same text, calls and results.
def same_as_read(h: H.Harness, sid: String, app: Model.App) -> Result[Void]
  Test.eq(Model.shown(app), Model.shown(Model.read(try messages(h, sid))))
end

# A turn from its prompt to the end of its execution: the events the stream told, from `server.connected` on.
def told(h: H.Harness, sid: String, text: String) -> Result[Read]
  feed = try opened(h)
  _ = try prompt(h, sid, "msg_#{sid}", text)
  ok(try read_until(feed, ENDS))
end

def setup_of(replies: List[String]) -> H.Setup = H.Setup(replies: replies, compat_password: "secret", approvals: false)

# The ids of the messages that a read gives, in order.
def ids_read(h: H.Harness, sid: String) -> Result[List[String]]
  ok(Model.items_of(try messages(h, sid)).map { |item| text_of(item, "id") })
end

# The `error` of the first frame of `type`, as text.
def error_of(events: List[JSON.Value], type: String) -> String
  frame = events.select { |event| text_of(event, "type") == type }[0]
  JSON.encode(field(field(frame, "data"), "error"))
end

# The `error` of the assistant message and of the idle row that a read gives.
def errors_read(h: H.Harness, sid: String) -> Result[List[String]]
  items = Model.items_of(try messages(h, sid))
  ok([items[1], items[2]].map { |item| JSON.encode(field(item, "error")) })
end

def start_of_turn() -> List[String]
  ["server.connected", "session.inbox.enqueued", "session.execution.started", "session.inbox.delivered"]
end

# The app after a prompt of its own, which it shows at once, and the frames that follow.
def after(app: Model.App, id: String, text: String, events: List[JSON.Value]) -> Model.App
  fold(Model.sent(app, id, text), events)
end

def text_part() -> List[String]
  ["session.text.started", "session.text.delta", "session.usage.updated", "session.text.ended"]
end

def the_call() -> List[String]
  ["session.tool.input.started", "session.tool.input.ended", "session.tool.called", "session.tool.progress"]
end

# Plain text, then reasoning and text: one message with the step's frames around its parts, as OpenCode's recordings
# have them (`turn.text`), and what the app shows after the stream is what a read gives.
def test_text_and_reasoning_come_live_and_read_the_same() -> Result[Void]
  H.using(setup_of(["text.sse", "live_think_text.sse"])) do |h|
    _ = try made(h, "ses_live1")
    plain = try told(h, "ses_live1", "Go")
    wanted = start_of_turn() + ["session.step.started", "session.step.first-token"] + text_part()
    wanted = wanted + ["session.step.streamed", "session.step.ended", "session.execution.succeeded"]
    try Test.eq(folded(plain.events), wanted)
    first = after(Model.App(), "msg_ses_live1", "Go", plain.events)
    try same_as_read(h, "ses_live1", first)
    try Test.eq(text_of(field(plain.events[4], "data"), "agent"), "build")
    try Test.eq(text_of(field(field(plain.events[4], "data"), "model"), "providerID"), "local")
    left(plain.feed)

    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live2", "Again")
    thought = try read_until(feed, ENDS)
    reasoning = ["session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended"]
    wanted = start_of_turn() + ["session.step.started", "session.step.first-token"] + reasoning + text_part()
    wanted = wanted + ["session.step.streamed", "session.step.ended", "session.execution.succeeded"]
    try Test.eq(folded(thought.events), wanted)
    try same_as_read(h, "ses_live1", after(first, "msg_live2", "Again", thought.events))
    left(thought.feed)
    ok()
  end
end

# A round with text before its call and a round after it, in one message: the text goes where it was said, before the
# call, and a read of the finished turn gives it there too (the history keeps the turn's text after its calls, with the
# first text as the lead of the call). The stream and the read agree on part ids and content, and a failed call is an
# error part with its message.
def test_a_tool_round_comes_live_and_read_the_same() -> Result[Void]
  H.using(setup_of(["live_tool.sse", "live_done.sse", "read_file.sse", "live_done.sse"])) do |h|
    _ = try made(h, "ses_live1")
    done = try told(h, "ses_live1", "Run it")
    reasoning = ["session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended"]
    wanted = start_of_turn() + ["session.step.started", "session.step.first-token"] + reasoning
    wanted = wanted + text_part() + the_call() + ["session.tool.success"] + text_part()
    wanted = wanted + ["session.step.streamed", "session.step.ended", "session.execution.succeeded"]
    try Test.eq(folded(done.events), wanted)
    try keys_are_opencodes(done.events)
    app = after(Model.App(), "msg_ses_live1", "Run it", done.events)
    try same_as_read(h, "ses_live1", app)
    try Test.eq(
      Model.shown(app),
      [
        "user msg_ses_live1 Run it",
        "assistant msg_ses_live1.a stop  [reasoning:Let me think.|text:I will run a tool. |tool:call_live:shell:completed:{\"command\":\"echo hi\"}:hi|text:The tool finished.]",
        "idle msg_ses_live1.idle succeeded",
      ],
    )

    left(done.feed)
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live2", "Read it")
    failed = try read_until(feed, ENDS)
    wanted = start_of_turn() + ["session.usage.updated", "session.step.started", "session.step.first-token"]
    wanted = wanted + the_call() + ["session.tool.failed"] + text_part()
    wanted = wanted + ["session.step.streamed", "session.step.ended", "session.execution.succeeded"]
    try Test.eq(folded(failed.events), wanted)
    try same_as_read(h, "ses_live1", after(app, "msg_live2", "Read it", failed.events))
    left(failed.feed)
    ok()
  end
end

# A stop in the middle of a text ends its part with what was said (OpenCode's `turn.interrupt`: the text ends, the step
# fails as `aborted`, the execution is interrupted), and a read gives the same text, finish and error.
def test_a_stop_mid_text_ends_the_part_and_keeps_the_text() -> Result[Void]
  H.using(setup_of(["long_text_then_write.sse@part"])) do |h|
    hub = h.server.hub.unwrap!
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_said(feed, "word5 ")
    _ = try api(h, "POST", "/api/session/ses_live1/interrupt", "")
    H.release(h)
    rest = try read_until(first.feed, ENDS)
    events = first.events + rest.events
    wanted = start_of_turn() + ["session.step.started", "session.step.first-token", "session.text.started"]
    wanted = wanted + ["session.text.delta", "session.text.ended", "session.step.streamed", "session.step.failed"]
    try Test.eq(folded(events), wanted + ["session.execution.interrupted"])
    app = after(Model.App(), "msg_live1", "Go", events)
    wanted_app = [
      "user msg_live1 Go",
      "assistant msg_live1.a error aborted [text:word0 word1 word2 word3 word4 word5 ]",
      "idle msg_live1.idle interrupted",
    ]

    try Test.eq(Model.shown(app), wanted_app)
    try same_as_read(h, "ses_live1", app)
    try Test.eq(Hub.tracked(hub), 0)
    left(rest.feed)
    ok()
  end
end

# A stop while a call runs ends the open parts too: the reasoning and the text it had, the call as an error (it never
# finished), the step as aborted. The app has what the read gives, the thinking and the text before the call included.
def test_a_stop_mid_tool_ends_the_call_and_keeps_what_came_before_it() -> Result[Void]
  H.using(setup_of(["live_slow_tool.sse"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_until(feed, ["session.tool.progress"])
    _ = try api(h, "POST", "/api/session/ses_live1/interrupt", "")
    rest = try read_until(first.feed, ENDS)
    events = first.events + rest.events
    try keys_are_opencodes(events)
    reasoning = ["session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended"]
    wanted = start_of_turn() + ["session.step.started", "session.step.first-token"] + reasoning + text_part()
    wanted = wanted + the_call() + ["session.tool.failed", "session.step.streamed", "session.step.failed"]
    try Test.eq(folded(events), wanted + ["session.execution.interrupted"])
    app = after(Model.App(), "msg_live1", "Go", events)
    try same_as_read(h, "ses_live1", app)
    head = (
      "assistant msg_live1.a error aborted [reasoning:Let me think.|text:I will run a tool. |tool:call_slow:shell:error:"
    )

    try Test.eq(Model.shown(app)[1].slice(0, head.length), head)

    left(rest.feed)
    ok()
  end
end

# A provider that refuses fails the step and the execution with its error; the message exists, empty, as the read gives
# it (OpenCode's `turn.provider_failure`). The read tells the same error as the stream, the message the terminal shows,
# for the message and the idle row, and it does after a restart (the file has the `error` event).
def test_a_provider_failure_fails_the_step_and_the_execution() -> Result[Void]
  setup = setup_of(["410:model_deprecated.json"])
  H.using(setup) do |h|
    _ = try made(h, "ses_live1")
    failed = try told(h, "ses_live1", "Go")
    wanted = start_of_turn() + ["session.step.started", "session.step.streamed", "session.step.failed"]
    try Test.eq(types_of(failed.events), wanted + ["session.execution.failed"])
    app = after(Model.App(), "msg_ses_live1", "Go", failed.events)
    wanted_app = ["user msg_ses_live1 Go", "assistant msg_ses_live1.a error llm.invalid_request []"]
    try Test.eq(Model.shown(app), wanted_app + ["idle msg_ses_live1.idle failed"])
    read = Model.shown(Model.read(try messages(h, "ses_live1")))
    try Test.eq(read, wanted_app + ["idle msg_ses_live1.idle failed"])

    step = error_of(failed.events, "session.step.failed")
    try Test.assert(step.include?("Model old-model has been deprecated. Use new-model instead."), step)
    try Test.eq(error_of(failed.events, "session.execution.failed"), step)
    try Test.eq(try errors_read(h, "ses_live1"), [step, step])
    left(failed.feed)
    H.restarted(h, setup, "") do |r| Test.eq(try errors_read(r, "ses_live1"), [step, step]) end
  end
end

# A message sent into a running turn is told as an inbox item, and the turn's output after the call that read it is the
# next message, named after it: the app has two messages, a read gives the user messages and the replies in order.
def test_a_steered_message_closes_the_message_and_opens_the_next() -> Result[Void]
  H.using(setup_of(["live_tool.sse@hold", "live_done.sse"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    began = try read_until(feed, ["session.inbox.delivered"])
    _ = try prompt(h, "ses_live1", "msg_live2", "And more")
    queue = try read_until(began.feed, ["session.inbox.enqueued"])
    H.release(h)
    rest = try read_until(queue.feed, ENDS)
    events = began.events + queue.events + rest.events
    reasoning = ["session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended"]
    wanted = start_of_turn() + ["session.inbox.enqueued", "session.step.started", "session.step.first-token"]
    wanted = wanted + reasoning + text_part() + the_call() + ["session.tool.success", "session.step.streamed"]
    wanted = wanted + ["session.step.ended", "session.inbox.delivered", "session.step.started"]
    wanted = wanted + ["session.step.first-token"] + text_part()
    wanted = wanted + ["session.step.streamed", "session.step.ended", "session.execution.succeeded"]
    try Test.eq(folded(events), wanted)
    went = after(Model.App(), "msg_live1", "Go", began.events)
    try same_as_read(h, "ses_live1", after(went, "msg_live2", "And more", queue.events + rest.events))
    ids = ["msg_live1", "msg_live1.a", "msg_live2", "msg_live2.a", "msg_live2.idle"]
    try Test.eq(try ids_read(h, "ses_live1"), ids)
    delivered = events.select { |event| text_of(event, "type") == "session.inbox.delivered" }
    try Test.eq(delivered.map { |event| text_of(field(event, "data"), "inboxID") }, ["msg_live1", "msg_live2"])
    try Test.eq(text_of(events[events.size - 1], "id"), "evt_live2.idle")
    left(rest.feed)
    ok()
  end
end

# The parts of a message as the app shows it, to compare with a read whose error is not told (the read has the
# `finish` only).
def parts_of(line: String) -> String
  at = line.index_of("[").unwrap_or(0)
  line.slice(at, line.length - at)
end

# A round that says only blanks before its call has no text part: the stream opens none, the app's parts are the
# thinking, the call and the answer the read has, and the thinking that is split by a blank text is one part.
def test_blank_text_is_no_part_and_thinking_next_to_thinking_is_one() -> Result[Void]
  H.using(setup_of(["live_blank_tool.sse", "live_done.sse", "live_think_gap.sse"])) do |h|
    _ = try made(h, "ses_live1")
    blank = try told(h, "ses_live1", "Run it")
    reasoning = ["session.reasoning.started", "session.reasoning.delta", "session.usage.updated"]
    wanted = start_of_turn() + ["session.step.started", "session.step.first-token"] + reasoning
    wanted = wanted + ["session.reasoning.ended"] + the_call()
    wanted = wanted + ["session.tool.success"] + text_part()
    wanted = wanted + ["session.step.streamed", "session.step.ended", "session.execution.succeeded"]
    try Test.eq(folded(blank.events), wanted)
    app = after(Model.App(), "msg_ses_live1", "Run it", blank.events)
    try Test.eq(
      Model.shown(app)[1],
      "assistant msg_ses_live1.a stop  [reasoning:Let me think.|tool:call_0:shell:completed:{\"command\":\"echo hi\"}:hi|text:The tool finished.]",
    )

    try same_as_read(h, "ses_live1", app)
    left(blank.feed)

    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live2", "Think")
    gap = try read_until(feed, ENDS)
    whole = ["session.reasoning.started", "session.reasoning.delta", "session.reasoning.ended"]
    wanted = start_of_turn() + ["session.step.started", "session.step.first-token"] + whole + text_part()
    wanted = wanted + ["session.step.streamed", "session.step.ended", "session.execution.succeeded"]
    try Test.eq(folded(gap.events), wanted)
    try Test.eq(types_of(gap.events).select { |type| type == "session.reasoning.delta" }.size, 2)
    both = after(app, "msg_live2", "Think", gap.events)
    try Test.eq(Model.shown(both)[4], "assistant msg_live2.a stop  [reasoning:Let me think.|text:\nDone.]")
    try same_as_read(h, "ses_live1", both)
    left(gap.feed)
    ok()
  end
end

# Rounds that repeat a call id (`call_0`) in one message: the app finds a tool by its id there, so the second and the
# third are `call_0.1` and `call_0.2` in the stream and in the read, a call that a stop left unfinished included.
def test_repeated_call_ids_are_told_and_read_with_one_id_each() -> Result[Void]
  H.using(setup_of(["live_tool_0.sse", "live_tool_0.sse", "live_slow_tool_0.sse"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Run it")
    ran = Read(feed: feed, events: [])
    for _round in 1..3
      more = try read_until(ran.feed, ["session.tool.progress"])
      ran = Read(feed: more.feed, events: ran.events + more.events)
    end

    _ = try api(h, "POST", "/api/session/ses_live1/interrupt", "")
    stopped = try read_until(ran.feed, ENDS)
    app = after(Model.App(), "msg_live1", "Run it", ran.events + stopped.events)
    calls = app.messages[1].parts.select { |part| part.kind == "tool" }
    try Test.eq(calls.map { |part| part.id }, ["call_0", "call_0.1", "call_0.2"])
    try Test.eq(calls.map { |part| part.status }, ["completed", "completed", "error"])
    try same_as_read(h, "ses_live1", app)
    left(stopped.feed)
    ok()
  end
end

# A turn that fails after its text keeps the text in the message, and one stopped inside a round that has a subagent
# ends as the read has it: the parent's calls only, the child's lines are no events of the message.
def test_a_failed_turn_keeps_its_text_in_the_stream_too() -> Result[Void]
  H.using(setup_of(["stream_overflow_after_text.sse"])) do |h|
    _ = try made(h, "ses_live1")
    failed = try told(h, "ses_live1", "Tell me")
    wanted = start_of_turn() + ["session.step.started", "session.step.first-token", "session.text.started"]
    wanted = wanted + ["session.text.delta", "session.text.ended", "session.step.streamed", "session.step.failed"]
    try Test.eq(folded(failed.events), wanted + ["session.execution.failed"])
    app = after(Model.App(), "msg_ses_live1", "Tell me", failed.events)
    try Test.eq(parts_of(Model.shown(app)[1]), "[text:Hello]")
    try Test.eq(parts_of(Model.shown(Model.read(try messages(h, "ses_live1")))[1]), "[text:Hello]")
    step = error_of(failed.events, "session.step.failed")
    try Test.eq(try errors_read(h, "ses_live1"), [step, step])
    left(failed.feed)
    ok()
  end
end

def child_started?(sub: H.Sub) -> Bool
  sub.seen.any? { |seen|
    case seen.event
      Protocol.Event.ToolStarted(started) -> started.session.some?
      _ -> false
    end
  }
end

# A round with a subagent, ended or stopped while the child works: the stream has the parent's two calls and none of
# the child's, and what the app shows after it is what the read gives.
def with_a_subagent(stop: Bool) -> Result[Void]
  replies = ["live_agent_bash.sse", "read_file_0.sse", "live_done.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, compat_password: "secret", max_rounds: some(2))
  H.using(setup) do |h|
    id = try H.new_session(h)
    oc = Translate.session_id(id)
    feed = try opened(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Ask a helper.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    while not child_started?(sub)
      sub = try H.until(sub, Protocol.EventKind.ToolStarted)
    end

    if stop
      _ = try H.post(h, Protocol.stop_path(id), "")
    else
      _ = try H.approve(h, id, (try H.approval(sub)).approval_id, Protocol.Decision.Allow)
    end

    done = try read_until(feed, ENDS)
    finished = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(finished)
    app = fold(Model.App(), done.events)
    created = done.events.select { |event| text_of(event, "type") == "session.created" }
    children = created.select { |event| JSON.get(field(event, "data"), "parentID").ok? }
    try Test.eq(children.map { |event| text_of(field(event, "data"), "parentID") }, [oc])
    calls = app.messages[1].parts.select { |part| part.kind == "tool" }
    try Test.eq(calls.map { |part| part.id }, ["call_0", "call_1"])
    try Test.eq(types_of(done.events).select { |type| type == "session.tool.input.started" }.size, 2)
    try same_as_read(h, oc, app)
    left(done.feed)
    ok()
  end
end

def test_a_round_with_a_subagent_comes_live_and_read_the_same() -> Result[Void] = with_a_subagent(false)

def test_a_round_stopped_with_a_subagent_comes_live_and_read_the_same() -> Result[Void] = with_a_subagent(true)

# Messages that wait when their turn fails start the next turn together: the app is told each is in, in the
# order of the read, and the one message that answers them is named after the last.
def test_messages_queued_into_a_failed_turn_start_one_turn() -> Result[Void]
  H.using(setup_of(["400:bad_request.json@hold", "text.sse"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    began = try read_until(feed, ["session.inbox.delivered"])
    _ = try prompt(h, "ses_live1", "msg_live2", "One")
    _ = try prompt(h, "ses_live1", "msg_live3", "Two")
    queue = try read_until(began.feed, ["session.inbox.enqueued"])
    more = try read_until(queue.feed, ["session.inbox.enqueued"])
    H.release(h)
    first = try read_until(more.feed, ENDS)
    second = try read_until(first.feed, ENDS)
    delivered = second.events.select { |event| text_of(event, "type") == "session.inbox.delivered" }
    try Test.eq(delivered.map { |event| text_of(field(event, "data"), "inboxID") }, ["msg_live2", "msg_live3"])
    try Test.eq(text_of(second.events[second.events.size - 1], "id"), "evt_live3.idle")
    went = Model.sent(
      Model.sent(after(Model.App(), "msg_live1", "Go", began.events), "msg_live2", "One"),
      "msg_live3",
      "Two",
    )

    app = fold(went, queue.events + more.events + first.events + second.events)
    try Test.eq(app.pending, [])
    try Test.eq(Model.shown(app), Model.shown(Model.read(try messages(h, "ses_live1"))))
    left(second.feed)
    ok()
  end
end

# A message that waits when a stop comes is dropped, and the app is told, so its row does not stay as one that nothing
# will read: what the app shows after the stream is the read, the dropped message in neither.
def test_a_message_that_a_stop_drops_leaves_the_app() -> Result[Void]
  H.using(setup_of(["long_text_then_write.sse@part"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_said(feed, "word5 ")
    _ = try prompt(h, "ses_live1", "msg_live2", "One")
    queued = try read_until(first.feed, ["session.inbox.enqueued"])
    _ = try api(h, "POST", "/api/session/ses_live1/interrupt", "")
    H.release(h)
    rest = try read_until(queued.feed, ENDS)
    went = Model.sent(after(Model.App(), "msg_live1", "Go", first.events), "msg_live2", "One")
    app = fold(went, queued.events + rest.events)
    cancelled = rest.events.select { |event| text_of(event, "type") == "session.inbox.cancelled" }
    try Test.eq(cancelled.map { |event| text_of(field(event, "data"), "inboxID") }, ["msg_live2"])
    try Test.eq(text_of(rest.events[rest.events.size - 1], "type"), "session.execution.interrupted")
    try Test.eq(app.pending, [])
    try same_as_read(h, "ses_live1", app)
    left(rest.feed)
    ok()
  end
end

# A prompt that another client sent (the TUI, the CLI, `/v1`) is told with its text before the turn reads it, so
# the app shows the answer with its question, as it shows its own prompts: the same list as a read gives.
def test_a_prompt_that_the_app_did_not_send_shows_its_question() -> Result[Void]
  H.using(setup_of(["text.sse"])) do |h|
    id = try H.new_session(h)
    oc = Translate.session_id(id)
    feed = try opened(h)
    _ = try H.send(h, id, "Hi from another client")
    done = try read_until(feed, ENDS)
    enqueued = done.events.select { |event| text_of(event, "type") == "session.inbox.enqueued" }
    texts = enqueued.map { |event| text_of(field(field(field(event, "data"), "item"), "payload"), "text") }
    try Test.eq(texts, ["Hi from another client"])
    app = fold(Model.App(), done.events)
    try Test.eq(Model.shown(app).size, 3)
    try Test.eq(app.pending, [])
    try same_as_read(h, oc, app)
    left(done.feed)
    ok()
  end
end

# A turn that says only blanks has no message in the app, as in the read. The read has no idle row for such a turn (it
# has no line that says the turn ended), which the end of the execution makes in the app until the next read.
def test_a_turn_that_says_only_blanks_shows_no_message() -> Result[Void]
  H.using(setup_of(["live_blank.sse"])) do |h|
    _ = try made(h, "ses_live1")
    blank = try told(h, "ses_live1", "Say nothing")
    try Test.eq(folded(blank.events), start_of_turn() + ["session.usage.updated", "session.execution.succeeded"])
    app = after(Model.App(), "msg_ses_live1", "Say nothing", blank.events)
    try Test.eq(Model.shown(app), ["user msg_ses_live1 Say nothing", "idle msg_ses_live1.idle succeeded"])
    try Test.eq(Model.shown(Model.read(try messages(h, "ses_live1"))), ["user msg_ses_live1 Say nothing"])
    left(blank.feed)
    ok()
  end
end

# The app that connects to the stream and then reads the messages in the middle of a turn: the stream tells it nothing
# of what came before, the read has to.
def joined(h: H.Harness, sid: String) -> Result[Joined]
  feed = try opened(h)
  _ = try read_until(feed, ["server.connected"])
  ok(Joined(feed: feed, app: Model.read(try messages(h, sid))))
end

# The words of the reasoning that the deltas of `events` gave, read until the reasoning says `needle`.
def read_thought(feed: Feed, needle: String) -> Result[Read]
  seen = try read_until(feed, ["session.reasoning.delta"])
  while not thought(seen.events).include?(needle)
    more = try read_until(seen.feed, ["session.reasoning.delta"])
    seen = Read(feed: more.feed, events: seen.events + more.events)
  end

  ok(seen)
end

def thought(events: List[JSON.Value]) -> String
  events.select { |event| text_of(event, "type") == "session.reasoning.delta" }
    .map { |event| text_of(field(event, "data"), "delta") }
    .join("")
end

# What two clients end with, one that watched the turn from its start and one that connected in the middle of it and
# read: the same messages, and the ones that a read gives after the turn.
def both_end_as_the_read(
  h: H.Harness,
  sid: String,
  watched: Model.App,
  late: Joined,
  rest: List[JSON.Value],
) -> Result[Void]
  joined_app = fold(late.app, rest)
  try Test.eq(Model.shown(joined_app), Model.shown(watched))
  try same_as_read(h, sid, joined_app)
  try Test.eq(joined_app.pending, [])
  ok()
end

# A client that connects in the middle of a text and reads has the text so far in the message that is open, and the
# frames that follow extend it: no word is lost or told twice, and it ends as the client that watched from the start.
def test_a_read_in_the_middle_of_a_text_gives_the_text_so_far() -> Result[Void]
  H.using(setup_of(["long_text_then_write.sse@part"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_said(feed, "word5 ")
    late = try joined(h, "ses_live1")
    wanted = ["user msg_live1 Go", "assistant msg_live1.a   [text:word0 word1 word2 word3 word4 word5 ]"]
    try Test.eq(Model.shown(late.app), wanted)
    _ = try api(h, "POST", "/api/session/ses_live1/interrupt", "")
    H.release(h)
    rest = try read_until(first.feed, ENDS)
    after_read = try read_until(late.feed, ENDS)
    watched = after(Model.App(), "msg_live1", "Go", first.events + rest.events)
    try both_end_as_the_read(h, "ses_live1", watched, late, after_read.events)
    left(rest.feed)
    left(after_read.feed)
    ok()
  end
end

# The same in the middle of reasoning, which the read gives as a part with the thoughts so far.
def test_a_read_in_the_middle_of_reasoning_gives_the_thoughts_so_far() -> Result[Void]
  H.using(setup_of(["live_think_long.sse@part"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_thought(feed, "thought2 ")
    late = try joined(h, "ses_live1")
    open_message = Model.shown(late.app)[1]
    try Test.assert(open_message.include?("[reasoning:thought0 thought1 thought2 "), open_message)
    H.release(h)
    rest = try read_until(first.feed, ENDS)
    after_read = try read_until(late.feed, ENDS)
    watched = after(Model.App(), "msg_live1", "Go", first.events + rest.events)
    try both_end_as_the_read(h, "ses_live1", watched, late, after_read.events)
    left(rest.feed)
    left(after_read.feed)
    ok()
  end
end

# In the middle of a call: the read has the text before it and the call as running, and the end of the call that the
# stream tells settles that part, not another.
def test_a_read_while_a_call_runs_gives_the_call_running() -> Result[Void]
  H.using(setup_of(["live_slow_tool.sse"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_until(feed, ["session.tool.progress"])
    late = try joined(h, "ses_live1")
    open_message = Model.shown(late.app)[1]
    try Test.assert(open_message.include?("tool:call_slow:shell:running"), open_message)
    try Test.assert(open_message.include?("reasoning:Let me think.|text:I will run a tool. |"), open_message)
    _ = try api(h, "POST", "/api/session/ses_live1/interrupt", "")
    rest = try read_until(first.feed, ENDS)
    after_read = try read_until(late.feed, ENDS)
    watched = after(Model.App(), "msg_live1", "Go", first.events + rest.events)
    try both_end_as_the_read(h, "ses_live1", watched, late, after_read.events)
    left(rest.feed)
    left(after_read.feed)
    ok()
  end
end

# A turn that read a steered message has two messages when the read comes: the first is over, with its finish, and the
# second is the one that goes on. While the message waits, the inbox lists it, with its text; once read, it does not.
def test_a_read_while_a_steered_turn_runs_gives_both_messages_and_the_inbox() -> Result[Void]
  H.using(setup_of(["live_tool.sse@hold", "live_think_long.sse@hold"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    began = try read_until(feed, ["session.inbox.delivered"])
    _ = try prompt(h, "ses_live1", "msg_live2", "And more")
    queue = try read_until(began.feed, ["session.inbox.enqueued"])
    waiting = try api(h, "GET", "/api/session/ses_live1/inbox", "")
    item = Model.items_of(field(try JSON.parse(try String.from_bytes(waiting.body)), "data"))
    try Test.eq(item.map { |one| text_of(one, "id") }, ["msg_live2"])
    try Test.eq(item.map { |one| text_of(field(one, "payload"), "text") }, ["And more"])
    H.release(h)
    read_in = try read_until(queue.feed, ["session.inbox.delivered"])
    late = try joined(h, "ses_live1")
    listed = try api(h, "GET", "/api/session/ses_live1/inbox", "")
    try Test.eq(try String.from_bytes(listed.body), "{\"data\":[]}")
    shown = Model.shown(late.app)
    try Test.eq(shown.size, 3)
    try Test.assert(shown[1].start_with?("assistant msg_live1.a tool-calls"), shown[1])
    try Test.eq(shown[2], "user msg_live2 And more")
    H.release(h)
    rest = try read_until(read_in.feed, ENDS)
    after_read = try read_until(late.feed, ENDS)
    went = after(Model.App(), "msg_live1", "Go", began.events)
    watched = after(went, "msg_live2", "And more", queue.events + read_in.events + rest.events)
    try both_end_as_the_read(h, "ses_live1", watched, late, after_read.events)
    left(rest.feed)
    left(after_read.feed)
    ok()
  end
end

# A session deleted in the middle of its turn has no messages to read and no track in the hub, and the stream says so.
def test_a_session_deleted_in_the_middle_of_a_turn_leaves_no_view() -> Result[Void]
  H.using(setup_of(["long_text_then_write.sse@part"])) do |h|
    hub = h.server.hub.unwrap!
    id = Translate.finn_session_id("ses_live1")
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_said(feed, "word5 ")
    try Test.eq(Hub.view(hub, id).some?, true)
    _ = try api(h, "DELETE", "/api/session/ses_live1", "")
    H.release(h)
    rest = try read_until(first.feed, ["session.deleted"])
    try Test.eq(Hub.view(hub, id).some?, false)
    try Test.eq(Hub.tracked(hub), 0)
    gone = try api(h, "GET", "/api/session/ses_live1/message", "")
    try Test.eq(gone.status, 404)
    left(rest.feed)
    ok()
  end
end

# A read does not wait for the hub: with the hub stopped, the messages are the history alone, and the inbox is empty.
def test_a_read_with_no_hub_gives_the_history() -> Result[Void]
  H.using(setup_of(["long_text_then_write.sse@part"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_said(feed, "word5 ")
    Hub.close(h.server.hub.unwrap!)
    try Test.eq(Model.shown(Model.read(try messages(h, "ses_live1"))), ["user msg_live1 Go"])
    _ = try api(h, "POST", "/api/session/ses_live1/interrupt", "")
    H.release(h)
    left(first.feed)
    ok()
  end
end

# The bytes of a stream that have come, read without waiting for more.
def arrived(feed: Feed) -> Result[Read]
  buffer = feed.buffer
  more = true
  while more
    case feed.stream.body.recv(0)
      ok(bytes) -> buffer = "#{buffer}#{try String.from_bytes(bytes)}"
      error(_) -> more = false
    end
  end

  events: List[JSON.Value] = []
  while buffer.include?("\n\n")
    cut = buffer.index_of("\n\n").unwrap_or(0)
    frame = buffer.slice(0, cut)
    buffer = buffer.slice(cut + 2, buffer.length - cut - 2)
    if frame.start_with?("data: ")
      events = events.push(try JSON.parse(frame.slice(6, frame.length - 6)))
    end
  end

  ok(Read(feed: feed.with(buffer: buffer), events: events))
end

def release_in(h: H.Harness, ms: Int) -> Void
  Task.sleep(ms)
  H.release(h)
end

# The frames that the turn tells while a read waits for the queues are in its answer: the read takes the view and the
# history after the wait, not before it. A connection that does not read (a count the hub keeps for it) holds the wait
# for all of FLUSH_MS and the model goes on in the middle of it. What the client ends with is what a read after the
# turn gives, whatever it had before the answer.
def test_frames_that_go_out_while_a_read_waits_are_in_its_answer() -> Result[Void]
  H.using(setup_of(["live_tool.sse", "live_done.sse@hold"])) do |h|
    hub = h.server.hub.unwrap!
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    first = try read_until(feed, ["session.tool.progress"])
    _ = try Fake.next_request(h.fake)
    _ = try Fake.next_request(h.fake)
    watcher = try opened(h)
    _ = try read_until(watcher, ["server.connected"])
    _ = hub.counts.add("queued:stuck", 1)
    _ = Task.spawn(-> { release_in(h, 15) })
    answer = try messages(h, "ses_live1")
    before = try arrived(watcher)
    ATS.delete(hub.counts, "queued:stuck")
    rest = try read_until(first.feed, ENDS)
    ended = Read(feed: before.feed, events: [])
    if not types_of(before.events).any? { |type| ENDS.include?(type) }
      ended = try read_until(before.feed, ENDS)
    end

    client = fold(Model.read(answer), ended.events)
    try same_as_read(h, "ses_live1", client)
    left(rest.feed)
    left(ended.feed)
    ok()
  end
end

def asking(replies: List[String]) -> H.Setup = H.Setup(replies: replies, compat_password: "secret")

def permissions(h: H.Harness, sid: String) -> Result[List[JSON.Value]]
  listed = try api(h, "GET", "/api/session/#{sid}/permission", "")
  ok(Model.items_of(field(try JSON.parse(try String.from_bytes(listed.body)), "data")))
end

def answered(h: H.Harness, sid: String, request: String, body: String) -> Result[HTTP.Response]
  api(h, "POST", "/api/session/#{sid}/permission/#{request}/reply", body)
end

def tag_of(answer: HTTP.Response) -> String
  text_of(JSON.parse(String.from_bytes(answer.body).unwrap_or("")).unwrap_or(JSON.null()), "_tag")
end

def replies_of(events: List[JSON.Value]) -> List[String]
  events.select { |event| text_of(event, "type") == "permission.replied" }
    .map { |event| text_of(field(event, "data"), "reply") }
end

def request_of(read: Read) -> JSON.Value = field(read.events.last, "data")

def strings_of(json: JSON.Value) -> List[String] = Model.items_of(json).map { |one| JSON.string(one).unwrap_or("") }

# A call that asks reaches the app as a request with the whole command, the app's list has it, and the app's answer is
# the call's: `reject` runs nothing and `once` runs it, each told as replied; a request answered twice, or one that
# nothing waits for, is `404`.
def test_the_app_refuses_or_approves_a_call_that_asks() -> Result[Void]
  H.using(asking(["bash_rm.sse", "text.sse", "bash_rm.sse", "text.sse"])) do |h|
    _ = try made(h, "ses_live1")
    try File.write_text("#{h.work}/open.txt", "gone\n")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    asked = try read_until(feed, ["permission.asked"])
    id = text_of(request_of(asked), "id")
    try Test.eq([text_of(request_of(asked), "action"), text_of(request_of(asked), "sessionID")], ["bash", "ses_live1"])
    try Test.eq(strings_of(field(request_of(asked), "resources")), ["rm open.txt"])
    one = try api(h, "GET", "/api/session/ses_live1/permission/#{id}", "")
    try Test.eq(text_of(field(try JSON.parse(try String.from_bytes(one.body)), "data"), "id"), id)
    try Test.eq((try permissions(h, "ses_live1")).map { |item| text_of(item, "id") }, [id])
    try Test.eq((try answered(h, "ses_live1", id, "{\"decision\":\"reject\"}")).status, 204)
    done = try read_until(asked.feed, ENDS)
    try Test.eq(replies_of(done.events), ["reject"])
    try Test.eq(File.stat("#{h.work}/open.txt").ok?, true)
    try Test.eq((try permissions(h, "ses_live1")).size, 0)
    gone = try api(h, "GET", "/api/session/ses_live1/permission/#{id}", "")
    try Test.eq("#{gone.status} #{tag_of(gone)}", "404 PermissionNotFoundError")
    again = try answered(h, "ses_live1", id, "{\"decision\":\"once\"}")
    try Test.eq("#{again.status} #{tag_of(again)}", "404 PermissionNotFoundError")
    _ = try prompt(h, "ses_live1", "msg_live2", "Again")
    second = try read_until(done.feed, ["permission.asked"])
    try Test.eq(
      (try answered(h, "ses_live1", text_of(request_of(second), "id"), "{\"decision\":\"once\"}")).status,
      204,
    )

    ended = try read_until(second.feed, ENDS)
    try Test.eq(replies_of(ended.events), ["once"])
    try Test.eq(File.stat("#{h.work}/open.txt").ok?, false)
    left(ended.feed)
    ok()
  end
end

def requests_at(h: H.Harness, location: String) -> Result[List[JSON.Value]]
  query = ""
  if not location.empty?
    query = "?location[directory]=#{location}"
  end

  listed = try api(h, "GET", "/api/permission/request#{query}", "")
  try Test.eq(listed.status, 200)
  ok(Model.items_of(field(try JSON.parse(try String.from_bytes(listed.body)), "data")))
end

# The app's list of the requests that wait is the location's: the call that asks is there with its session and id, not
# in another location, and gone once answered; it needs the password, and so does `/api/form`, which has no approval.
def test_the_requests_that_wait_are_listed_by_location() -> Result[Void]
  H.using(asking(["bash_rm.sse", "text.sse"])) do |h|
    _ = try made(h, "ses_live1")
    try File.write_text("#{h.work}/open.txt", "gone\n")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    asked = try read_until(feed, ["permission.asked"])
    id = text_of(request_of(asked), "id")
    here = try requests_at(h, h.work)
    try Test.eq(here.map { |item| [text_of(item, "id"), text_of(item, "sessionID")] }, [[id, "ses_live1"]])
    try Test.eq((try requests_at(h, "")).size, 1)
    try Test.eq((try requests_at(h, "#{h.work}/elsewhere")).size, 0)
    try Test.eq((try answered(h, "ses_live1", id, "{\"decision\":\"reject\"}")).status, 204)
    done = try read_until(asked.feed, ENDS)
    try Test.eq((try requests_at(h, h.work)).size, 0)
    left(done.feed)
    forms = try api(h, "GET", "/api/form", "")
    body = try JSON.parse(try String.from_bytes(forms.body))
    try Test.eq([forms.status, Model.items_of(field(body, "data")).size], [200, 0])
    options = HTTP.ClientOptions(timeout_ms: 10_000)
    for path in ["/api/permission/request", "/api/form"]
      denied = try Exchange.whole("GET", "#{h.compat_url}#{path}", "".bytes, [], options)
      try Test.eq("#{path} #{denied.status}", "#{path} 401")
    end

    ok()
  end
end

def forms_at(h: H.Harness, path: String) -> Result[List[JSON.Value]]
  listed = try api(h, "GET", path, "")
  try Test.eq(listed.status, 200)
  ok(Model.items_of(field(try JSON.parse(try String.from_bytes(listed.body)), "data")))
end

# The tool part of the last answer, as a read gives it.
def question_part(h: H.Harness) -> Result[JSON.Value]
  for message in try forms_at(h, "/api/session/ses_live1/message")
    for part in Model.items_of(field(message, "content"))
      return ok(field(part, "state")) if text_of(part, "name") == "question"
    end
  end

  error("no question in the messages")
end

# The questions of the model reach the app as a form, in its lists and by id; the app's answer is the tool's, and what
# the app draws of the call is the questions and the answers.
def test_the_app_answers_the_questions_of_the_model() -> Result[Void]
  H.using(asking(["question.sse", "text.sse"]).with(questions: true)) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    asked = try read_until(feed, ["form.created"])
    form = field(request_of(asked), "form")
    id = text_of(form, "id")
    one = "/api/session/ses_live1/form"
    try Test.assert(id.start_with?("frm_"), id)
    try Test.eq([text_of(form, "sessionID"), text_of(field(form, "metadata"), "kind")], ["ses_live1", "question"])
    fields = Model.items_of(field(form, "fields"))
    try Test.eq(
      fields.map { |f| [text_of(f, "key"), text_of(f, "type"), text_of(f, "title"), text_of(f, "description")] },
      [["q0", "string", "Database", "Which database?"], ["q1", "multiselect", "Checks", "Which checks?"]],
    )

    try Test.eq(Model.items_of(field(fields[1], "options")).map { |o| text_of(o, "value") }, ["Lint", "Tests"])
    for path in [one, "/api/form?location[directory]=#{h.work}"]
      try Test.eq((try forms_at(h, path)).map { |item| JSON.encode(item) }, [JSON.encode(form)])
    end

    try Test.eq((try forms_at(h, "/api/form?location[directory]=#{h.work}/elsewhere")).size, 0)
    read = field(try JSON.parse(try String.from_bytes((try api(h, "GET", "#{one}/#{id}", "")).body)), "data")
    try Test.eq([text_of(read, "id"), text_of(field(read, "state"), "status")], [id, "pending"])

    for bad in ["{\"q9\":\"A\"}", "{\"q0\":[\"A\"]}", "{\"q1\":\"Lint\"}"]
      refused = try api(h, "POST", "#{one}/#{id}/reply", "{\"answer\":#{bad}}")
      try Test.eq("#{refused.status} #{tag_of(refused)}", "400 FormInvalidAnswerError")
    end

    missing = try api(h, "POST", "#{one}/frm_other/reply", "{\"answer\":{}}")
    try Test.eq("#{missing.status} #{tag_of(missing)}", "404 FormNotFoundError")
    given = "{\"q0\":\"MySQL\",\"q1\":[\"Lint\",\"Mine\"]}"
    try Test.eq((try api(h, "POST", "#{one}/#{id}/reply", "{\"answer\":#{given}}")).status, 204)
    done = try read_until(asked.feed, ENDS)
    left(done.feed)
    replied = done.events.select { |event| text_of(event, "type") == "form.replied" }
    try Test.eq(replied.map { |event| JSON.encode(field(field(event, "data"), "answer")) }, [given])
    success = done.events.select { |event| text_of(event, "type") == "session.tool.success" }
    answers = "[[\"MySQL\"],[\"Lint\",\"Mine\"]]"
    live = field(field(success[0], "data"), "metadata")
    try Test.eq(JSON.encode(field(live, "answers")), answers)
    state = try question_part(h)
    try Test.eq(text_of(state, "status"), "completed")
    try Test.eq(JSON.encode(field(field(state, "metadata"), "answers")), answers)
    try Test.eq(Model.items_of(field(field(state, "input"), "questions")).size, 2)
    try Test.eq((try forms_at(h, one)).size, 0)
    again = try api(h, "POST", "#{one}/#{id}/reply", "{\"answer\":#{given}}")
    Test.eq("#{again.status} #{tag_of(again)}", "409 FormAlreadySettledError")
  end
end

# The X of the app stops the turn, and the call shows as dismissed; with a message the model goes on.
def test_the_app_dismisses_the_questions() -> Result[Void]
  H.using(asking(["question.sse", "question.sse", "text.sse"]).with(questions: true)) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    asked = try read_until(feed, ["form.created"])
    id = text_of(field(request_of(asked), "form"), "id")
    try Test.eq((try api(h, "DELETE", "/api/session/ses_live1/form/#{id}", "")).status, 204)
    done = try read_until(asked.feed, ENDS)
    try Test.eq(types_of(done.events).include?("form.cancelled"), true)
    try Test.eq(text_of(done.events.last, "type"), "session.execution.interrupted")
    failed = done.events.select { |event| text_of(event, "type") == "session.tool.failed" }
    dismissed = "The user dismissed this question"
    try Test.eq(text_of(field(field(failed[0], "data"), "error"), "message"), dismissed)
    try Test.eq(text_of(field(try question_part(h), "error"), "message"), dismissed)

    _ = try prompt(h, "ses_live1", "msg_live2", "Again")
    second = try read_until(done.feed, ["form.created"])
    id = text_of(field(request_of(second), "form"), "id")
    path = "/api/session/ses_live1/form/#{id}?message=nobody%20is%20here"
    try Test.eq((try api(h, "DELETE", path, "")).status, 204)
    ended = try read_until(second.feed, ENDS)
    left(ended.feed)
    Test.eq(text_of(ended.events.last, "type"), "session.execution.succeeded")
  end
end

# `always` is an allow for this session and nothing else: the same file written again does not ask, a call of another
# tool does; `save` says what it covers, the call itself or, for a command that has one, its prefix.
def test_always_allows_the_same_call_in_the_session_and_nothing_more() -> Result[Void]
  H.using(asking(["write_file.sse", "text.sse", "write_file.sse", "text.sse", "bash_echo.sse", "text.sse"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    asked = try read_until(feed, ["permission.asked"])
    try Test.eq(strings_of(field(request_of(asked), "save")), ["hello.txt"])
    try Test.eq(
      (try answered(h, "ses_live1", text_of(request_of(asked), "id"), "{\"decision\":\"always\"}")).status,
      204,
    )

    first = try read_until(asked.feed, ENDS)
    try Test.eq(replies_of(first.events), ["always"])
    try Test.eq(File.stat("#{h.work}/hello.txt").ok?, true)
    try File.write_text("#{h.work}/hello.txt", "stale\n")
    _ = try prompt(h, "ses_live1", "msg_live2", "Again")
    second = try read_until(first.feed, ENDS)
    try Test.eq(types_of(second.events).include?("permission.asked"), false)
    try Test.assert(try File.read_text("#{h.work}/hello.txt") != "stale\n", "the second write did not run")
    _ = try prompt(h, "ses_live1", "msg_live3", "Other")
    other = try read_until(second.feed, ["permission.asked"])
    try Test.eq(text_of(request_of(other), "action"), "bash")
    try Test.eq(strings_of(field(request_of(other), "save")), ["echo *", "tee other.txt"])
    try Test.eq(
      (try answered(h, "ses_live1", text_of(request_of(other), "id"), "{\"decision\":\"always\"}")).status,
      204,
    )

    third = try read_until(other.feed, ENDS)
    try Test.eq(File.stat("#{h.work}/other.txt").ok?, true)
    left(third.feed)
    ok()
  end
end

# A request that is answered from the terminal's route is told replied with that answer, and so is one that a stop
# denies, so the app keeps none that nothing waits for; a change under `.git/` is never allowed for the session: it has
# no `save` and `always` for it is refused.
def test_every_way_a_request_ends_is_told_and_a_protected_call_has_no_always() -> Result[Void]
  H.using(asking(["write_git.sse", "text.sse", "bash_rm.sse"])) do |h|
    _ = try made(h, "ses_live1")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    asked = try read_until(feed, ["permission.asked"])
    id = text_of(request_of(asked), "id")
    try Test.eq(JSON.get(request_of(asked), "save").ok?, false)
    always = try answered(h, "ses_live1", id, "{\"decision\":\"always\"}")
    try Test.eq("#{always.status} #{tag_of(always)}", "400 InvalidRequestError")
    try Test.eq((try permissions(h, "ses_live1")).size, 1)
    finn = Translate.finn_session_id("ses_live1")
    try Test.eq((try H.approve(h, finn, "a1", Protocol.Decision.Allow)).status, 200)
    first = try read_until(asked.feed, ENDS)
    try Test.eq(replies_of(first.events), ["once"])
    _ = try prompt(h, "ses_live1", "msg_live2", "Again")
    waiting = try read_until(first.feed, ["permission.asked"])
    try Test.eq((try permissions(h, "ses_live1")).size, 1)
    _ = try api(h, "POST", "/api/session/ses_live1/interrupt", "")
    stopped = try read_until(waiting.feed, ENDS)
    try Test.eq(replies_of(stopped.events), ["reject"])
    try Test.eq((try permissions(h, "ses_live1")).size, 0)
    left(stopped.feed)
    ok()
  end
end

# What is not one of the three answers is refused and never allows: the request goes on waiting, nothing ran. A request
# of another session or one that does not exist answers nothing.
def test_an_answer_that_is_not_once_always_or_reject_allows_nothing() -> Result[Void]
  H.using(asking(["bash_rm.sse", "text.sse"])) do |h|
    _ = try made(h, "ses_live1")
    _ = try made(h, "ses_live2")
    try File.write_text("#{h.work}/open.txt", "kept\n")
    feed = try opened(h)
    _ = try prompt(h, "ses_live1", "msg_live1", "Go")
    asked = try read_until(feed, ["permission.asked"])
    id = text_of(request_of(asked), "id")
    bodies = [
      "",
      "not json",
      "[]",
      "{}",
      "{\"decision\":1}",
      "{\"decision\":null}",
      "{\"decision\":\"allow\"}",
      "{\"decision\":\"ONCE\"}",
      "{\"decision\":\"once \"}",
      "{\"decision\":[\"once\"]}",
    ]

    for body in bodies
      refused = try answered(h, "ses_live1", id, body)
      try Test.eq("#{body} #{refused.status} #{tag_of(refused)}", "#{body} 400 InvalidRequestError")
    end

    for other in [["ses_live2", id], ["ses_live1", "per_a9"], ["ses_live1", "per_a1"], ["ses_nobody", id]]
      lost = try answered(h, other[0], other[1], "{\"decision\":\"once\"}")
      try Test.eq("#{other[0]} #{lost.status}", "#{other[0]} 404")
    end

    try Test.eq((try permissions(h, "ses_live1")).size, 1)
    try Test.eq((try permissions(h, "ses_live2")).size, 0)
    try Test.eq(File.stat("#{h.work}/open.txt").ok?, true)
    try Test.eq((try answered(h, "ses_live1", id, "{\"decision\":\"reject\"}")).status, 204)
    done = try read_until(asked.feed, ENDS)
    left(done.feed)
    ok()
  end
end

# A background command tells the app when it starts and when it ends, as a shell and as a job, each in the folder.
def test_a_background_shell_tells_its_start_and_its_end() -> Result[Void]
  H.using(
    H.Setup(replies: ["bg_bash.sse", "text.sse", "text.sse"], compat_password: "secret", approvals: false),
  ) do |h|
    sid = "ses_shell00000000000000000001"
    _ = try made(h, sid)
    feed = try opened(h)
    _ = try prompt(h, sid, "msg_shell1", "Run it in the background.")
    started = try read_until(feed, ["experimental.job.updated"])
    shell = field(field(started.events[started.events.size - 2], "data"), "info")
    try Test.eq(text_of(started.events[started.events.size - 2], "type"), "shell.created")
    try Test.eq(text_of(field(started.events.last, "location"), "directory"), h.work)
    job = field(field(started.events.last, "data"), "info")
    try Test.eq(text_of(job, "status"), "running")
    try Test.eq(text_of(job, "sessionID"), sid)
    try Test.eq(text_of(job, "shellID"), text_of(shell, "id"))

    idle = try read_until(started.feed, ENDS)
    removed = try api(h, "DELETE", "/api/shell/#{text_of(shell, "id")}", "")
    try Test.eq(removed.status, 204)
    ended = try read_until(idle.feed, ["experimental.job.updated"])
    exited = ended.events.select { |event| text_of(event, "type") == "shell.exited" }
    try Test.eq(exited.map { |event| text_of(field(event, "data"), "id") }, [text_of(shell, "id")])
    try Test.eq(text_of(field(exited[0], "data"), "status"), "killed")
    try Test.eq(text_of(field(field(ended.events.last, "data"), "info"), "status"), "cancelled")
    # The end of the command wakes the session into a turn.
    left((try read_until(ended.feed, ENDS)).feed)
    ok()
  end
end

# A session deleted with its command running tells the end of the command too. Made again under the same id, its first
# command is another one: the id of the old one neither reads nor stops it.
def test_a_deleted_session_ends_its_shell_and_the_id_names_no_later_one() -> Result[Void]
  replies = ["bg_bash.sse", "text.sse", "bg_bash.sse", "text.sse", "text.sse"]
  H.using(H.Setup(replies: replies, compat_password: "secret", approvals: false)) do |h|
    sid = "ses_shell00000000000000000002"
    shells: List[String] = []
    feed = try opened(h)
    for turn in 1..2
      try Test.eq((try made(h, sid)).status, 200)
      _ = try prompt(h, sid, "msg_again#{turn}", "Run it in the background.")
      started = try read_until(feed, ["experimental.job.updated"])
      shells = shells.push(text_of(field(field(started.events.last, "data"), "info"), "shellID"))
      feed = (try read_until(started.feed, ENDS)).feed
      next if turn == 2

      try Test.eq((try api(h, "DELETE", "/api/session/#{sid}", "")).status, 204)
      gone = try read_until(feed, ["session.deleted"])
      feed = gone.feed
      exited = gone.events.select { |event| text_of(event, "type") == "shell.exited" }
      try Test.eq(exited.map { |event| text_of(field(event, "data"), "id") }, shells)
    end

    try Test.assert(shells[0] != shells[1], "the id #{shells[0]} came back")
    try Test.eq((try api(h, "GET", "/api/shell/#{shells[0]}/output", "")).status, 404)
    try Test.eq((try api(h, "DELETE", "/api/shell/#{shells[0]}", "")).status, 204)
    now = try JSON.parse(try String.from_bytes((try api(h, "GET", "/api/shell/#{shells[1]}", "")).body))
    try Test.eq(text_of(field(now, "data"), "status"), "running")
    try Test.eq((try api(h, "DELETE", "/api/shell/#{shells[1]}", "")).status, 204)
    # The end of the command wakes the session into a turn.
    left((try read_until(feed, ENDS)).feed)
    ok()
  end
end
