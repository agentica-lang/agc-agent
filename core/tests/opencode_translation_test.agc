import Protocol from "pkg/protocol/protocol"
import Extensions from "../src/config/registry"
import Events from "../src/http/opencode_events"
import Translate from "../src/http/opencode_sessions"
import Turn from "../src/http/opencode_turn"
import Wire from "../src/http/opencode_wire"

# The translation of a session's events, one event after the other and without a server: what the events of each case
# tell, and what the track keeps.

struct Driven
  track: Events.Track
  frames: List[Turn.Frame]
end

def seen_of(event: Protocol.Event) -> Extensions.Seen
  data = JSON.parse(Protocol.encode_event(event)).unwrap_or(JSON.object({}))
  Extensions.Seen(session: "s1-a", root: "/work", name: Protocol.event_name(event), data: data)
end

def drive(track: Events.Track, events: List[Protocol.Event]) -> Driven
  current = track
  frames: List[Turn.Frame] = []
  for event in events
    stepped = Events.step(current, seen_of(event), "v")
    current = stepped.track
    frames = frames + stepped.frames
  end

  Driven(track: current, frames: frames)
end

def types_of(driven: Driven) -> List[String] = driven.frames.map { |frame| frame.type }

def of_type(driven: Driven, type: String) -> List[Turn.Frame] = driven.frames.select { |frame| frame.type == type }

def data_of(frame: Turn.Frame) -> JSON.Value = JSON.parse(frame.data).unwrap_or(JSON.object({}))

def key_of(frame: Turn.Frame, key: String) -> JSON.Value = JSON.get(data_of(frame), key).unwrap_or(JSON.null())

def text_in(frame: Turn.Frame, key: String) -> String = JSON.string(key_of(frame, key)).unwrap_or("")

def error_message(frame: Turn.Frame) -> String
  JSON.string(JSON.get(key_of(frame, "error"), "message").unwrap_or(JSON.null())).unwrap_or("")
end

def inbox_ids(driven: Driven, type: String) -> List[String]
  of_type(driven, type).map { |frame| text_in(frame, "inboxID") }
end

def begun(ids: List[String]) -> Protocol.Event
  messages = ids.map { |id| Protocol.StartedMessage(id: id, text: "text of #{id}") }
  Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t1", message_id: some(ids.last), messages: messages))
end

def said(text: String) -> Protocol.Event = Protocol.Event.TextDelta(Protocol.TextDelta(text: text))

def thought(text: String) -> Protocol.Event = Protocol.Event.ThinkingDelta(Protocol.ThinkingDelta(text: text))

def usage(cost: Float, session: Optional[String] = none) -> Protocol.Event
  call = Protocol.Usage(
    input: 10,
    output: 5,
    cache_read: 0,
    cache_write: 0,
    context: 10,
    cost: some(cost),
    call_output: some(5),
    session: session,
  )

  Protocol.Event.Usage(call)
end

def called(id: String, session: Optional[String] = none) -> Protocol.Event
  Protocol.Event.ToolStarted(Protocol.ToolStarted(call_id: id, name: "bash", summary: "ls", session: session))
end

def done(id: String, session: Optional[String] = none) -> Protocol.Event
  finished = Protocol.ToolFinished(call_id: id, ok: true, summary: "ok", duration_ms: 1, session: session)
  Protocol.Event.ToolFinished(finished)
end

def stopped(reason: Protocol.StopReason) -> Protocol.Event
  Protocol.Event.TurnFinished(Protocol.TurnFinished(turn_id: "t1", stop_reason: reason))
end

def failure(kind: String, message: String) -> Protocol.Event
  Protocol.Event.Error(Protocol.Failure(kind: kind, message: message))
end

def queued(id: String, source: Optional[String] = none) -> Protocol.Event
  waiting = Protocol.MessageQueued(
    turn_id: "t1",
    text: "text of #{id}",
    message_id: some("t1.1"),
    source: source,
    id: some(id),
  )

  Protocol.Event.MessageQueued(waiting)
end

def delivered(id: String) -> Protocol.Event
  read = Protocol.MessageDelivered(turn_id: "t1", text: "text of #{id}", message_id: some("t1.1"), id: some(id))
  Protocol.Event.MessageDelivered(read)
end

def message_ids(driven: Driven, type: String) -> List[String] = inbox_ids(driven, type)

def said_item(frame: Turn.Frame) -> String
  item = key_of(frame, "item")
  JSON.string(JSON.get(JSON.get(item, "payload").unwrap_or(JSON.null()), "text").unwrap_or(JSON.null())).unwrap_or("")
end

# The cost of a message is the sum of its calls', and the error that names a turn that was guarded is not a failed
# compaction's earlier in it; a failure that ended the turn is named.
def test_a_message_counts_every_call_and_names_the_error_that_ended_it() -> Result[Void]
  turn = [begun(["msg_a"]), said("one"), usage(0.5), called("c1"), done("c1"), said("two"), usage(0.25)]
  counted = drive(Events.Track(), turn + [stopped(Protocol.StopReason.EndTurn)])
  try Test.eq(JSON.float(key_of(of_type(counted, "session.step.ended")[0], "cost")), ok(0.75))

  guard = [
    begun(["msg_a"]),
    failure("compaction.failed", "no summary"),
    said("goes on"),
    stopped(Protocol.StopReason.LoopGuard),
  ]

  guarded = drive(Events.Track(), guard)
  wanted = ["the loop guard ended the turn"]
  try Test.eq(of_type(guarded, "session.step.failed").map { |frame| error_message(frame) }, wanted)
  try Test.eq(of_type(guarded, "session.execution.failed").map { |frame| error_message(frame) }, wanted)

  refusal = [begun(["msg_a"]), failure("llm.rate_limited", "slow down"), stopped(Protocol.StopReason.Other("error"))]
  refused = drive(Events.Track(), refusal)
  try Test.eq(of_type(refused, "session.step.failed").map { |frame| error_message(frame) }, ["slow down"])
  ok()
end

# What a child session's events carry is none of the message's: its call's end settles no call of the parent that has
# the same id, and its usage counts for no cost of the message and no usage of the session.
def test_the_events_of_a_child_are_none_of_the_message() -> Result[Void]
  child = some("s2-child")
  turn = [begun(["msg_a"]), called("c1"), done("c1", child), usage(9.0, child), stopped(Protocol.StopReason.EndTurn)]
  driven = drive(Events.Track(), turn)
  try Test.eq(of_type(driven, "session.tool.success").size, 0)
  try Test.eq(of_type(driven, "session.tool.failed").map { |frame| text_in(frame, "id") }, ["c1"])
  try Test.eq(JSON.float(key_of(of_type(driven, "session.step.ended")[0], "cost")), ok(0.0))
  try Test.eq(of_type(driven, "session.usage.updated").size, 0)
  ok()
end

# A message that waits is told once, and not when it is a wake; the app is told of a message that it never sent (a
# prompt of another client, a wake) with its text before it is told read, in the order of the read.
def test_the_user_messages_of_a_turn_are_told_before_they_are_read() -> Result[Void]
  began = drive(Events.Track(), [begun(["msg_a"])])
  try Test.eq(types_of(began), ["session.inbox.enqueued", "session.execution.started", "session.inbox.delivered"])
  try Test.eq(of_type(began, "session.inbox.enqueued").map { |frame| said_item(frame) }, ["text of msg_a"])

  steered = drive(
    began.track,
    [queued("msg_b"), queued("msg_b"), queued("msg_w", some("extension")), delivered("msg_b")],
  )

  try Test.eq(types_of(steered), ["session.inbox.enqueued", "session.inbox.delivered"])
  try Test.eq(message_ids(steered, "session.inbox.enqueued"), ["msg_b"])

  woken = drive(Events.Track(), [begun(["msg_a"]), delivered("msg_w")])
  try Test.eq(message_ids(woken, "session.inbox.enqueued"), ["msg_a", "msg_w"])
  try Test.eq(
    of_type(woken, "session.inbox.enqueued").map { |frame| said_item(frame) },
    ["text of msg_a", "text of msg_w"],
  )

  ok()
end

# Messages that wait when the turn fails stay told for the turn that starts from them, which tells them read in the
# order of the read; the ones that a stop drops are told gone, and a turn that is not stopped tells none gone.
def test_a_message_that_waits_is_read_or_gone() -> Result[Void]
  failed = drive(
    Events.Track(),
    [
      begun(["msg_a"]),
      queued("msg_b"),
      queued("msg_c"),
      failure("llm.x", "no"),
      stopped(Protocol.StopReason.Other("error")),
    ],
  )

  try Test.eq(message_ids(failed, "session.inbox.cancelled"), [])
  try Test.eq(failed.track.told, ["msg_b", "msg_c"])
  merged = drive(failed.track, [begun(["msg_b", "msg_c"])])
  try Test.eq(types_of(merged), ["session.execution.started", "session.inbox.delivered", "session.inbox.delivered"])
  try Test.eq(message_ids(merged, "session.inbox.delivered"), ["msg_b", "msg_c"])

  dropped = drive(failed.track, [failure("session.queue_dropped", "2 queued message(s) were not sent")])
  try Test.eq(message_ids(dropped, "session.inbox.cancelled"), ["msg_b", "msg_c"])
  try Test.eq(Events.idle?(dropped.track), true)

  stop = [
    begun(["msg_a"]),
    said("text"),
    queued("msg_b"),
    failure("session.queue_dropped", "1 queued message(s) were not sent"),
    stopped(Protocol.StopReason.Cancelled),
  ]

  cut = drive(Events.Track(), stop)
  try Test.eq(message_ids(cut, "session.inbox.cancelled"), ["msg_b"])
  try Test.eq(types_of(cut).last, "session.execution.interrupted")
  try Test.eq(Events.idle?(cut.track), true)
  ok()
end

# A track that lost events keeps the turn it was in and none of what it held, so the end of that turn finds no
# message to close.
def test_a_track_that_lost_events_keeps_only_its_turn() -> Result[Void]
  turn = drive(Events.Track(), [begun(["msg_a"]), said("text of the lost")])
  try Test.eq(turn.track.open.some?, true)
  after = drive(Events.lost(turn.track), [stopped(Protocol.StopReason.EndTurn)])
  try Test.eq(types_of(after), ["session.execution.succeeded"])
  ok()
end

# What a read of the running turn holds is what the stream told: the message that a steered message ended is over
# with its finish, the one that goes on has its text so far, and a track that lost events gives no message, though it
# keeps the turn it was in. The messages that wait are listed with their text until the turn reads them.
def test_the_view_of_a_running_turn_is_what_the_stream_told() -> Result[Void]
  turn = [begun(["msg_a"]), said("one "), called("c1"), queued("msg_b"), done("c1"), delivered("msg_b"), said("two")]
  driven = drive(Events.Track(), turn)
  groups = Events.live_groups(driven.track, 1000)
  try Test.eq(groups.map { |group| group.completed }, [true, false])
  try Test.eq(groups.map { |group| group.finish_name }, [some("tool-calls"), none])
  try Test.eq(groups.map { |group| group.parts.unwrap_or([]).size }, [2, 1])
  try Test.eq(Events.waiting_texts(driven.track), [])
  waiting = drive(Events.Track(), [begun(["msg_a"]), queued("msg_b")])
  try Test.eq(Events.waiting_texts(waiting.track), [["msg_b", "text of msg_b"]])
  try Test.eq(Events.live_groups(Events.lost(driven.track), 1000).size, 0)
  try Test.eq(Events.lost(driven.track).turn, "t1")
  ok()
end

# The message that a steered message ended is as the stream ended it: one that ends in text is `stop`, though its text
# was open when the next message came; and a first piece of only blanks opens no message of the view.
def test_the_view_of_a_steered_turn_has_the_finish_the_stream_told() -> Result[Void]
  turn = [begun(["msg_a"]), called("c1"), done("c1"), said("after the call "), queued("msg_b"), delivered("msg_b")]
  driven = drive(Events.Track(), turn + [thought("next")])
  try Test.eq(of_type(driven, "session.step.ended").map { |frame| text_in(frame, "finish") }, ["stop"])
  try Test.eq(Events.live_groups(driven.track, 1000).map { |group| group.finish_name }, [some("stop"), none])
  blank = drive(Events.Track(), [begun(["msg_a"]), said("\n"), thought(" ")])
  try Test.eq(Events.live_groups(blank.track, 1000).size, 0)
  ok()
end

# A turn that says only blanks shows no message when it ends as asked, and the message that a stop or a failure leaves
# is there empty, as the read has it.
def test_a_turn_that_says_only_blanks_has_no_message() -> Result[Void]
  blank = drive(
    Events.Track(),
    [begun(["msg_a"]), said("\n"), said(" "), usage(0.1), stopped(Protocol.StopReason.EndTurn)],
  )

  wanted = ["session.inbox.enqueued", "session.execution.started", "session.inbox.delivered", "session.usage.updated"]
  try Test.eq(types_of(blank), wanted + ["session.execution.succeeded"])

  cut = drive(Events.Track(), [begun(["msg_a"]), said("\n"), stopped(Protocol.StopReason.Cancelled)])
  try Test.eq(
    types_of(cut).drop(3),
    ["session.step.started", "session.step.streamed", "session.step.failed", "session.execution.interrupted"],
  )

  ok()
end

# The text of a message is as long as a model makes it: a run of more than a million characters reaches the frames, and
# so does the JSON of any text.
def test_a_long_text_is_told_whole() -> Result[Void]
  piece = (1..60_000).to_a.map { |_i| "0123456789" }.join("")
  turn = drive(Events.Track(), [begun(["msg_a"]), said(piece), said(piece), stopped(Protocol.StopReason.EndTurn)])
  ended = of_type(turn, "session.text.ended")
  try Test.eq(ended.size, 1)
  try Test.eq(text_in(ended[0], "text").length, 1_200_000)
  ok()
end

# What the app gets of a text that JSON has to treat with care: DEL and a control character are escaped, the line
# separator U+2028 and a character outside the BMP go as they are, and it reads back as the same text.
def test_quoted_text_reads_back_as_the_same_text() -> Result[Void]
  separator = String.from_bytes(Bytes.from_list([0xE2, 0x80, 0xA8]).unwrap!).unwrap!
  del = String.from_bytes(Bytes.from_list([0x7F]).unwrap!).unwrap!
  control = String.from_bytes(Bytes.from_list([0x01]).unwrap!).unwrap!
  text = "a#{del}b#{separator}c😀d#{control}e \"q\" \\ \n\t é中"
  try Test.eq(Wire.quoted(text), "\"a\\u007fb#{separator}c😀d\\u0001e \\\"q\\\" \\\\ \\n\\t é中\"")
  try Test.eq(JSON.string(try JSON.parse(Wire.quoted(text))), ok(text))
  ok()
end

# A turn of ten thousand deltas costs what they cost one by one: neither a piece nor the end of the run copies the text
# so far. The step budget of a test is what makes a slower translation fail here.
def test_ten_thousand_deltas_are_translated_one_by_one() -> Result[Void]
  piece = "a long piece of text with some words in it to make a larger delta of about eighty bytes"
  deltas = (1..10_000).to_a.map { |_i| said(piece) }
  turn = drive(Events.Track(), [begun(["msg_a"])] + deltas + [stopped(Protocol.StopReason.EndTurn)])
  try Test.eq(of_type(turn, "session.text.delta").size, 10_000)
  try Test.eq(text_in(of_type(turn, "session.text.ended")[0], "text").length, 10_000 * piece.length)
  ok()
end

# A block of reasoning that is nothing but blanks, with text after it, is a block that the read drops: its blanks do
# not lead the reasoning that comes later, and a block that says more than blanks keeps its own leading blanks.
def test_blank_reasoning_between_text_leads_no_later_reasoning() -> Result[Void]
  turn = [begun(["msg_a"]), said("first"), thought(" \n"), said(" second"), thought("idea")]
  driven = drive(Events.Track(), turn + [stopped(Protocol.StopReason.EndTurn)])
  try Test.eq(of_type(driven, "session.reasoning.delta").map { |frame| text_in(frame, "delta") }, ["idea"])
  try Test.eq(of_type(driven, "session.text.ended").map { |frame| text_in(frame, "text") }, ["first second"])

  led = drive(Events.Track(), [begun(["msg_a"]), thought(" \n"), thought(" kept")])
  try Test.eq(of_type(led, "session.reasoning.delta").map { |frame| text_in(frame, "delta") }, [" \n kept"])
  ok()
end

def asks(
  id: String,
  tool: String,
  preview: String,
  prefix: Optional[String] = none,
  child: Optional[String] = none,
) -> Protocol.Event
  Protocol.Event.ApprovalRequested(
    Protocol.ApprovalRequested(
      approval_id: id,
      call_id: "c#{id}",
      tool: tool,
      preview: preview,
      detail: "what it writes",
      prefix: prefix,
      session: child,
    ),
  )
end

def strings(json: JSON.Value) -> List[String]
  items: List[JSON.Value] = JSON.list(json).unwrap_or([])
  items.map { |one| JSON.string(one).unwrap_or("") }
end

def answered(id: String, decision: Protocol.Decision) -> Protocol.Event
  Protocol.Event.ApprovalResolved(
    Protocol.ApprovalResolved(approval_id: id, decision: decision, source: Protocol.ApprovalSource.Client),
  )
end

# What the app is told of an approval: the whole command or path, the tool and what it would write; `save` says what
# `always` covers and is left out for a call that always asks; a child's request shows in the parent's session, named;
# the answer is told however it came, and a request that the turn ends with is told refused.
def test_an_approval_is_told_as_a_permission_request() -> Result[Void]
  first = asks("a1", "bash", "ls -l | wc -l", prefix: some("ls *, wc *"))
  turn = [begun(["msg_a"]), first, answered("a1", Protocol.Decision.Deny)]
  child = asks("s9-child:a1", "bash", "rm x", child: some("s9-child"))
  driven = drive(Events.Track(), turn + [asks("a2", "write_file", ".git/config"), child])
  asked = of_type(driven, "permission.asked")
  ids = asked.map { |frame| text_in(frame, "id") }
  try Test.eq(ids.map { |id| id.slice(0, id.length - 13) }, ["per_a1", "per_a2", "per_s9-child~a1"])
  try Test.eq(strings(key_of(asked[0], "resources")), ["ls -l | wc -l"])
  try Test.eq(strings(key_of(asked[0], "save")), ["ls *", "wc *"])
  try Test.eq(text_in(asked[0], "action"), "bash")
  try Test.eq(JSON.get(key_of(asked[0], "metadata"), "input").ok?, true)
  try Test.eq(JSON.get(data_of(asked[1]), "save").ok?, false)
  try Test.eq(text_in(asked[2], "message"), "Asked by the subagent s9-child")
  try Test.eq(text_in(asked[2], "sessionID"), Translate.session_id("s1-a"))
  try Test.eq(of_type(driven, "permission.replied").map { |frame| text_in(frame, "reply") }, ["reject"])
  ended = drive(driven.track, [answered("a2", Protocol.Decision.AllowSession), stopped(Protocol.StopReason.EndTurn)])
  try Test.eq(of_type(ended, "permission.replied").map { |frame| text_in(frame, "reply") }, ["always", "reject"])
  try Test.eq(of_type(ended, "permission.replied").map { |frame| text_in(frame, "requestID") }, [ids[1], ids[2]])

  ok()
end

# A form whose end the stream lost is told cancelled with its turn, so the app keeps no card that nothing waits for.
def test_a_form_ends_with_its_turn_when_its_end_was_lost() -> Result[Void]
  question = Protocol.Question(question: "Which?", header: "Pick")
  asked = Protocol.QuestionAsked(question_id: "q1", call_id: "c", questions: [question])
  driven = drive(Events.Track(), [begun(["msg_a"]), Protocol.Event.QuestionAsked(asked)])
  id = JSON.string(try JSON.get(key_of(of_type(driven, "form.created")[0], "form"), "id")).unwrap_or("")
  ended = drive(Events.lost(driven.track), [stopped(Protocol.StopReason.EndTurn)])
  try Test.eq(of_type(ended, "form.cancelled").map { |frame| text_in(frame, "id") }, [id])
  try Test.eq(ended.track.forms.size, 0)
  # One whose start was lost, which a read may have shown.
  resolved = Protocol.QuestionResolved(
    question_id: "q1",
    source: Protocol.ApprovalSource.Client,
    answers: some([["A"]]),
  )

  unknown = drive(Events.Track(), [begun(["msg_a"]), Protocol.Event.QuestionResolved(resolved)])
  Test.eq(of_type(unknown, "form.cancelled").map { |frame| text_in(frame, "id") }, [id])
end
