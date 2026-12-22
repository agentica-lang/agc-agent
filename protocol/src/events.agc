## The events the server streams on `GET /v1/sessions/ID/events`: the SSE `event:` is the kind's name, `id:` the event
## id and `data:` the JSON of the payload.
##
## An event id is a counter per session: the first event is 1, and each one is the last plus one. The session keeps the
## counter across a restart, so a `Last-Event-ID` stays valid; a restart may skip ids. The server does not keep text
## and thinking deltas across a restart: a `Last-Event-ID` that would need one gets `resync`. A reader ignores a key it
## does not know.

import Errors from "errors"
import Images from "images"
import Kinds from "kinds"
import Questions from "questions"
import Requests from "requests"
import Wire from "wire"

## The states of an item of the model's todo list.
TODO_STATUSES = ["pending", "in_progress", "completed"]

## Who can ask for a fold: `COMPACTION_MANUAL` (a compact a client sent) or `COMPACTION_AUTO` (a turn past its limit).
COMPACTION_MANUAL = "manual"
COMPACTION_AUTO = "auto"
COMPACTION_REASONS = [COMPACTION_MANUAL, COMPACTION_AUTO]

enum EventKind
  TurnStarted
  TextDelta
  ThinkingDelta
  ToolStarted
  ToolFinished
  ApprovalRequested
  ApprovalResolved
  Usage
  TurnFinished
  Error
  Resync
  MessageQueued
  MessageDelivered
  ShellStarted
  ShellFinished
  Todos
  CompactionFinished
  QuestionAsked
  QuestionResolved
end

## Who resolved an approval.
enum ApprovalSource
  ## A client answered.
  Client
  ## Nobody answered in time (the approval is denied).
  Timeout
  ## The turn was stopped (the approval is denied).
  Stop
  ## An `allow` or `deny` rule of the config answered.
  Rule
end

## Why a turn ended. `Other` keeps a reason this package does not know by its name, never a known one: build it with
## `parse_stop_reason`, and `encode_event` writes `Other` of a known name as that reason.
enum StopReason
  EndTurn
  MaxTokens
  Refusal
  ## The client stopped the turn.
  Cancelled
  ## The loop guard ended the turn.
  LoopGuard
  ## The turn reached its limit of tool rounds.
  MaxRounds
  Other(String)
end

## `history_size` in `turn_started` and `turn_finished` is the size of the session's `history` once the event happened
## (the user message is in it at the start, the answer, if any, at the end); none in an event of an older server. A
## client that reads the session again after a `resync` prints the history from there. `source` is who sent the
## message when the user did not (see `MessageQueued`). `message_id` is the id of the user message that the turn's
## idle row is named after when it starts: the one that began it, a wake's too (the server gives it one), or the last
## of the messages that it started from together; none only in an event of an older server. `model` and `provider` are
## the session's model and provider when the turn started (the provider's name, or its API when it has none); none only
## in an event of an older server. `messages` are the user messages that the turn started from, in the order of the
## history, the one of `message_id` last (empty in an event of an older server).
struct TurnStarted
  turn_id: String
  history_size: Optional[Int] = none
  source: Optional[String] = none
  message_id: Optional[String] = none
  model: Optional[String] = none
  provider: Optional[String] = none
  messages: List[StartedMessage] = []
end

## A user message that a turn started from: its id and what it said.
struct StartedMessage
  id: String
  text: String
  ## Its images, as `message_queued` tells them.
  images: List[Images.ImageInfo] = []
end

## A message without images has no `images` key, as an older server sent it.
struct StartedMessageWire
  id: String
  text: String
  images: JSON.Field[List[Images.ImageInfo]]
end

struct TextDelta
  text: String
end

struct ThinkingDelta
  text: String
end

## `session` is the child session whose call it is; none for a call of the session itself.
struct ToolStarted
  call_id: String
  name: String
  summary: String
  session: Optional[String] = none
  ## What a call of `question` asks; none for another tool.
  questions: Optional[List[Questions.Question]] = none
end

## `summary` is the first line of the result; `output` its first lines (none when it has one line at most), cut to a
## few KB; `diff` what an edit changed, as numbered lines (`- 6 old`, `+ 6 new`, `  5 context`, `...` for the lines
## skipped), none for a call that changes no file.
struct ToolFinished
  call_id: String
  ok: Bool
  summary: String
  duration_ms: Int
  output: Optional[String] = none
  diff: Optional[String] = none
  ## The child session whose call it is; none for a call of the session itself.
  session: Optional[String] = none
  ## What the user answered to a call of `question`, one list for each question.
  answers: Optional[List[List[String]]] = none
end

## `preview` is what the call touches: the path, or the command for `bash`; an `allow_session` answer allows the same
## tool on the same `preview`. `detail` is what it would write (the content, or the old and new text of an edit), cut
## to a few KB; empty when there is nothing more to show. `prefix` is what an `allow_prefix` answer allows for `bash`,
## one pattern per command (`ls *, wc *`); none when it would allow only the same call.
struct ApprovalRequested
  approval_id: String
  call_id: String
  tool: String
  preview: String
  detail: String
  prefix: Optional[String] = none
  ## The child session whose call asks; none for a call of the session itself.
  session: Optional[String] = none
end

struct ApprovalResolved
  approval_id: String
  decision: Requests.Decision
  source: ApprovalSource
end

## The end of what `question_asked` told: the `answers` of a client, or none when it was dismissed (`source` is
## `client`) or ended with its turn (`stop`).
struct QuestionResolved
  question_id: String
  source: ApprovalSource
  answers: Optional[List[List[String]]] = none
end

## Token counts after a model call. `input`, `cache_read` and `cache_write` are that call's, `output` is the sum over
## every call of the session, and `context` is the size of the prompt of that call (`input + cache_read +
## cache_write`). None is negative.
struct Usage
  input: Int
  output: Int
  cache_read: Int
  cache_write: Int
  context: Int
  ## In USD, from the prices of the model catalog: this call, the turn so far and the session so far (the sums
  ## count the calls that had a price). None when the catalog has no prices for the model. The calls that write a
  ## compaction's summary are not counted.
  cost: Optional[Float] = none
  turn_cost: Optional[Float] = none
  session_cost: Optional[Float] = none
  ## The model's window in tokens, none while it is not known.
  window: Optional[Int] = none
  ## The output tokens of this call alone (`output` is the session's).
  call_output: Optional[Int] = none
  ## The reasoning tokens within `call_output`, when the provider reports them apart from the rest of its output.
  call_reasoning: Optional[Int] = none
  ## The output tokens of this call without its reasoning (`call_output` less `call_reasoning`); none with it.
  call_answer: Optional[Int] = none
  ## The milliseconds from the call's first output (text, thinking or a tool call) to its end; none when it gave none.
  output_ms: Optional[Int] = none
  ## The milliseconds from the call's first answer piece (text or a tool call) to its end; none when it gave none.
  answer_ms: Optional[Int] = none
  ## The milliseconds from the call's first thinking piece to its first answer piece, or to its end when it gave
  ## none; none when it gave no thinking.
  reasoning_ms: Optional[Int] = none
  ## The child session whose call it prices; none for a call of the session itself.
  session: Optional[String] = none
end

## A queued message without a source or an `id` has no such key, as an older server sent it.
struct MessageQueuedWire
  turn_id: String
  text: String
  message_id: Optional[String] = none
  source: JSON.Field[String]
  id: JSON.Field[String]
  images: JSON.Field[List[Images.ImageInfo]]
end

## A delivered message without an `id` has no `id` key, as an older server sent it.
struct MessageDeliveredWire
  turn_id: String
  text: String
  message_id: Optional[String] = none
  id: JSON.Field[String]
  images: JSON.Field[List[Images.ImageInfo]]
end

## A call without a child session has no `session` key, as an older server sent it.
struct ToolStartedWire
  call_id: String
  name: String
  summary: String
  session: JSON.Field[String]
  questions: JSON.Field[List[Questions.Question]]
end

struct ToolFinishedWire
  call_id: String
  ok: Bool
  summary: String
  duration_ms: Int
  output: Optional[String] = none
  diff: Optional[String] = none
  session: JSON.Field[String]
  answers: JSON.Field[List[List[String]]]
end

struct ApprovalRequestedWire
  approval_id: String
  call_id: String
  tool: String
  preview: String
  detail: String
  prefix: Optional[String] = none
  session: JSON.Field[String]
end

## `Usage` on the wire: an absent value is left out, not `null`.
struct UsageWire
  input: Int
  output: Int
  cache_read: Int
  cache_write: Int
  context: Int
  cost: JSON.Field[Float]
  turn_cost: JSON.Field[Float]
  session_cost: JSON.Field[Float]
  window: JSON.Field[Int]
  call_output: JSON.Field[Int]
  call_reasoning: JSON.Field[Int]
  call_answer: JSON.Field[Int]
  output_ms: JSON.Field[Int]
  answer_ms: JSON.Field[Int]
  reasoning_ms: JSON.Field[Int]
  session: JSON.Field[String]
end

## A message sent while the turn `turn_id` runs: the turn reads it before its next model call. `message_id` is the one
## the `202` of its sender has (none in the events a server older than it saved). `source` is who sent it when the user
## did not: `child:ID` (a child session's answer) or `extension`. An empty `turn_id` is a message that waits for the
## next user message, which takes it to the model. `id` is the id of the user message it will become (the `id` of the
## `202` of its sender); none for a wake, which has none yet, and in an event of an older server.
struct MessageQueued
  turn_id: String
  text: String
  message_id: Optional[String] = none
  source: Optional[String] = none
  id: Optional[String] = none
  ## The images it carries, in order, after its text.
  images: List[Images.ImageInfo] = []
end

## The turn `turn_id` read the queued message `message_id` and sent it with the call it is making, after the answer and
## the tool results so far: a client shows it as a user message from here. A turn that ended before it read the message
## starts the next one with it, and this event comes after that turn's `turn_started`. `id` is the id of the user message
## that it became (the `id` of the `202` of its sender, which the history keeps), none in an event of an older server.
struct MessageDelivered
  turn_id: String
  text: String
  message_id: Optional[String] = none
  id: Optional[String] = none
  images: List[Images.ImageInfo] = []
end

## A command a client ran with `POST /v1/sessions/ID/shell`. With `context`, its output goes to the model before the
## next message.
struct ShellStarted
  shell_id: String
  command: String
  context: Bool
end

## `output` is what the command wrote, after its exit code when it failed, cut as a tool's output is. `context` says
## whether the output goes to the model: not for a stopped command, nor past the outputs and bytes that may wait for
## the next message.
struct ShellFinished
  shell_id: String
  command: String
  context: Bool
  ok: Bool
  output: String
  duration_ms: Int
end

## An item of the model's todo list: `status` is one of `TODO_STATUSES`.
struct Todo
  content: String
  status: String
end

## The model's whole todo list, after each `todo_write` call.
struct Todos
  todos: List[Todo]
end

## A fold of the history finished: the messages `from` to `to` were replaced by the one `text` says.
## `reason` is who asked for it: `manual` (a compact a client sent) or `auto` (a turn past its limit).
struct CompactionFinished
  reason: String
  text: String
  from: Int
  to: Int
end

struct TurnFinished
  turn_id: String
  stop_reason: StopReason
  history_size: Optional[Int] = none
  ## The output limit the last call of the turn sent, when it sent one: what a `max_tokens` stop hit.
  max_tokens: Optional[Int] = none
end

## `Resync` says the `Last-Event-ID` is unknown or too old: read the session again.
enum Event
  TurnStarted(TurnStarted)
  TextDelta(TextDelta)
  ThinkingDelta(ThinkingDelta)
  ToolStarted(ToolStarted)
  ToolFinished(ToolFinished)
  ApprovalRequested(ApprovalRequested)
  ApprovalResolved(ApprovalResolved)
  Usage(Usage)
  TurnFinished(TurnFinished)
  Error(Errors.Failure)
  Resync
  MessageQueued(MessageQueued)
  MessageDelivered(MessageDelivered)
  ShellStarted(ShellStarted)
  ShellFinished(ShellFinished)
  Todos(Todos)
  CompactionFinished(CompactionFinished)
  QuestionAsked(Questions.QuestionAsked)
  QuestionResolved(QuestionResolved)
end

## Every kind of event, in a fixed order.
def event_kinds() -> List[EventKind] = EventKind.values

def event_kind(event: Event) -> EventKind
  case event
    Event.TurnStarted(_) -> EventKind.TurnStarted
    Event.TextDelta(_) -> EventKind.TextDelta
    Event.ThinkingDelta(_) -> EventKind.ThinkingDelta
    Event.ToolStarted(_) -> EventKind.ToolStarted
    Event.ToolFinished(_) -> EventKind.ToolFinished
    Event.ApprovalRequested(_) -> EventKind.ApprovalRequested
    Event.ApprovalResolved(_) -> EventKind.ApprovalResolved
    Event.Usage(_) -> EventKind.Usage
    Event.TurnFinished(_) -> EventKind.TurnFinished
    Event.Error(_) -> EventKind.Error
    Event.Resync -> EventKind.Resync
    Event.MessageQueued(_) -> EventKind.MessageQueued
    Event.MessageDelivered(_) -> EventKind.MessageDelivered
    Event.ShellStarted(_) -> EventKind.ShellStarted
    Event.ShellFinished(_) -> EventKind.ShellFinished
    Event.Todos(_) -> EventKind.Todos
    Event.CompactionFinished(_) -> EventKind.CompactionFinished
    Event.QuestionAsked(_) -> EventKind.QuestionAsked
    Event.QuestionResolved(_) -> EventKind.QuestionResolved
  end
end

def kind_name(kind: EventKind) -> String
  case kind
    EventKind.TurnStarted -> "turn_started"
    EventKind.TextDelta -> "text_delta"
    EventKind.ThinkingDelta -> "thinking_delta"
    EventKind.ToolStarted -> "tool_started"
    EventKind.ToolFinished -> "tool_finished"
    EventKind.ApprovalRequested -> "approval_requested"
    EventKind.ApprovalResolved -> "approval_resolved"
    EventKind.Usage -> "usage"
    EventKind.TurnFinished -> "turn_finished"
    EventKind.Error -> "error"
    EventKind.Resync -> "resync"
    EventKind.MessageQueued -> "message_queued"
    EventKind.MessageDelivered -> "message_delivered"
    EventKind.ShellStarted -> "shell_started"
    EventKind.ShellFinished -> "shell_finished"
    EventKind.Todos -> "todos"
    EventKind.CompactionFinished -> "compaction_finished"
    EventKind.QuestionAsked -> "question_asked"
    EventKind.QuestionResolved -> "question_resolved"
  end
end

def parse_kind(name: String) -> Result[EventKind] = Wire.lookup(event_kinds(), &kind_name, "event", name)

## Every source of an approval's resolution, in a fixed order.
def approval_sources() -> List[ApprovalSource] = ApprovalSource.values

def source_name(source: ApprovalSource) -> String
  case source
    ApprovalSource.Client -> "client"
    ApprovalSource.Timeout -> "timeout"
    ApprovalSource.Stop -> "stop"
    ApprovalSource.Rule -> "rule"
  end
end

def parse_source(name: String) -> Result[ApprovalSource]
  Wire.lookup(approval_sources(), &source_name, "source", name)
end

## Every stop reason but `Other`, in a fixed order.
def known_stop_reasons() -> List[StopReason] = Wire.chain(StopReason.EndTurn, &following_reason)

def stop_reason_name(reason: StopReason) -> String
  case reason
    StopReason.EndTurn -> "end_turn"
    StopReason.MaxTokens -> "max_tokens"
    StopReason.Refusal -> "refusal"
    StopReason.Cancelled -> "cancelled"
    StopReason.LoopGuard -> "loop_guard"
    StopReason.MaxRounds -> "max_rounds"
    StopReason.Other(name) -> name
  end
end

## The reason with that name on the wire; a name that is not known is `Other(name)`.
def parse_stop_reason(name: String) -> StopReason
  case Wire.lookup(known_stop_reasons(), &stop_reason_name, "stop reason", name)
    ok(reason) -> reason
    error(_) -> StopReason.Other(name)
  end
end

## The SSE `event:` of an event.
def event_name(event: Event) -> String = kind_name(event_kind(event))

## The SSE `data:` of an event.
def encode_event(event: Event) -> String
  case event
    Event.TurnStarted(data) ->
      wire = TurnStartedWire(
        turn_id: data.turn_id,
        history_size: field(data.history_size),
        source: text_field(data.source),
        message_id: text_field(data.message_id),
        model: text_field(data.model),
        provider: text_field(data.provider),
        messages: started_messages(data.messages),
      )

      JSON.encode(wire)
    Event.TextDelta(data) -> JSON.encode(data)
    Event.ThinkingDelta(data) -> JSON.encode(data)
    Event.ToolStarted(data) -> JSON.encode(started_wire(data))
    Event.ToolFinished(data) -> JSON.encode(finished_wire(data))
    Event.ApprovalRequested(data) -> JSON.encode(requested_wire(data))
    Event.ApprovalResolved(data) ->
      JSON.encode(
        ResolvedWire(
          approval_id: data.approval_id,
          decision: Requests.decision_name(data.decision),
          source: source_name(data.source),
        ),
      )
    Event.Usage(data) -> JSON.encode(usage_wire(data))
    Event.TurnFinished(data) ->
      wire = TurnFinishedWire(
        turn_id: data.turn_id,
        stop_reason: stop_reason_name(data.stop_reason),
        history_size: field(data.history_size),
        max_tokens: Wire.field(data.max_tokens),
      )

      JSON.encode(wire)
    Event.Error(data) -> Errors.encode_failure(data)
    Event.Resync -> "{}"
    Event.MessageQueued(data) -> encode_queued(data)
    Event.MessageDelivered(data) -> encode_delivered(data)
    Event.ShellStarted(data) -> JSON.encode(data)
    Event.ShellFinished(data) -> JSON.encode(data)
    Event.Todos(data) -> JSON.encode(data)
    Event.CompactionFinished(data) -> JSON.encode(data)
    Event.QuestionAsked(data) -> JSON.encode(data)
    Event.QuestionResolved(data) ->
      JSON.encode(
        QuestionResolvedWire(
          question_id: data.question_id,
          source: source_name(data.source),
          answers: Wire.field(data.answers),
        ),
      )
  end
end

## An event from its SSE `event:` and `data:`. An unknown name is `protocol.unknown`; bad data (a missing field, a
## wrong type, a negative count or duration) is `protocol.invalid`.
def decode_event(name: String, data: String) -> Result[Event]
  case try parse_kind(name)
    EventKind.TurnStarted ->
      wire = try Wire.decode(data, TurnStartedWire.codec)
      started = TurnStarted(
        turn_id: wire.turn_id,
        history_size: try history_size(wire.history_size),
        source: Wire.optional(wire.source),
        message_id: Wire.optional(wire.message_id),
        model: Wire.optional(wire.model),
        provider: Wire.optional(wire.provider),
        messages: listed(wire.messages),
      )

      ok(Event.TurnStarted(started))
    EventKind.TextDelta -> ok(Event.TextDelta(try Wire.decode(data, TextDelta.codec)))
    EventKind.ThinkingDelta -> ok(Event.ThinkingDelta(try Wire.decode(data, ThinkingDelta.codec)))
    EventKind.ToolStarted ->
      wire = try Wire.decode(data, ToolStartedWire.codec)
      ok(Event.ToolStarted(tool_started_of(wire)))
    EventKind.ToolFinished ->
      wire = try Wire.decode(data, ToolFinishedWire.codec)
      finished = tool_finished_of(wire)
      try Wire.non_negative("duration_ms", finished.duration_ms)
      ok(Event.ToolFinished(finished))
    EventKind.ApprovalRequested ->
      wire = try Wire.decode(data, ApprovalRequestedWire.codec)
      ok(Event.ApprovalRequested(requested_of(wire)))
    EventKind.ApprovalResolved ->
      wire = try Wire.decode(data, ResolvedWire.codec)
      decision = try Requests.parse_decision(wire.decision)
      source = try parse_source(wire.source)
      ok(Event.ApprovalResolved(ApprovalResolved(approval_id: wire.approval_id, decision: decision, source: source)))
    EventKind.Usage -> ok(Event.Usage(try usage_of_wire(try Wire.decode(data, UsageWire.codec))))
    EventKind.TurnFinished ->
      wire = try Wire.decode(data, TurnFinishedWire.codec)
      finished = TurnFinished(
        turn_id: wire.turn_id,
        stop_reason: parse_stop_reason(wire.stop_reason),
        history_size: try history_size(wire.history_size),
        max_tokens: Wire.optional(wire.max_tokens),
      )

      ok(Event.TurnFinished(finished))
    EventKind.Error -> ok(Event.Error(try Errors.decode_failure(data)))
    EventKind.Resync -> decode_resync(data)
    EventKind.MessageQueued ->
      wire = try Wire.decode(data, MessageQueuedWire.codec)
      ok(
        Event.MessageQueued(
          MessageQueued(
            turn_id: wire.turn_id,
            text: wire.text,
            message_id: wire.message_id,
            source: Wire.optional(wire.source),
            id: Wire.optional(wire.id),
            images: Wire.optional(wire.images).unwrap_or([]),
          ),
        ),
      )
    EventKind.MessageDelivered ->
      wire = try Wire.decode(data, MessageDeliveredWire.codec)
      ok(
        Event.MessageDelivered(
          MessageDelivered(
            turn_id: wire.turn_id,
            text: wire.text,
            message_id: wire.message_id,
            id: Wire.optional(wire.id),
            images: Wire.optional(wire.images).unwrap_or([]),
          ),
        ),
      )
    EventKind.ShellStarted -> ok(Event.ShellStarted(try Wire.decode(data, ShellStarted.codec)))
    EventKind.ShellFinished ->
      finished = try Wire.decode(data, ShellFinished.codec)
      try Wire.non_negative("duration_ms", finished.duration_ms)
      ok(Event.ShellFinished(finished))
    EventKind.Todos ->
      todos = try Wire.decode(data, Todos.codec)
      try check_todos(todos.todos)
      ok(Event.Todos(todos))
    EventKind.CompactionFinished ->
      finished = try Wire.decode(data, CompactionFinished.codec)
      if not COMPACTION_REASONS.include?(finished.reason)
        return error("invalid compaction reason", kind: Kinds.KIND_INVALID)
      end

      try Wire.non_negative("from", finished.from)
      try Wire.non_negative("to", finished.to)
      return error("invalid compaction span", kind: Kinds.KIND_INVALID) if finished.from > finished.to

      ok(Event.CompactionFinished(finished))
    EventKind.QuestionAsked -> ok(Event.QuestionAsked(try Wire.decode(data, Questions.QuestionAsked.codec)))
    EventKind.QuestionResolved ->
      wire = try Wire.decode(data, QuestionResolvedWire.codec)
      ok(
        Event.QuestionResolved(
          QuestionResolved(
            question_id: wire.question_id,
            source: try parse_source(wire.source),
            answers: Wire.optional(wire.answers),
          ),
        ),
      )
  end
end

## The text of an event id (the SSE `id:`).
def format_event_id(id: Int) -> String = id.to_s

## The id of a `Last-Event-ID` header; anything but a whole number from 0 up is `protocol.invalid`.
def parse_event_id(text: String) -> Result[Int]
  case text.to_i
    ok(id) if id >= 0 and format_event_id(id) == text -> ok(id)
    _ -> error("invalid event id: #{text}", kind: Kinds.KIND_INVALID)
  end
end

## The fields of the events and the names of their values on the wire, for `Protocol.WIRE`.
def shape() -> List[String]
  records = [
    Wire.record("TurnStarted", TurnStarted.members),
    Wire.record("StartedMessage", StartedMessage.members),
    Wire.record("StartedMessageWire", StartedMessageWire.members),
    Wire.record("TextDelta", TextDelta.members),
    Wire.record("ThinkingDelta", ThinkingDelta.members),
    Wire.record("ToolStarted", ToolStarted.members),
    Wire.record("ToolFinished", ToolFinished.members),
    Wire.record("ApprovalRequested", ApprovalRequested.members),
    Wire.record("ApprovalResolved", ApprovalResolved.members),
    Wire.record("Usage", Usage.members),
    Wire.record("UsageWire", UsageWire.members),
    Wire.record("ImageInfo", Images.ImageInfo.members),
    Wire.record("MessageQueued", MessageQueued.members),
    Wire.record("MessageQueuedWire", MessageQueuedWire.members),
    Wire.record("MessageDeliveredWire", MessageDeliveredWire.members),
    Wire.record("ToolStartedWire", ToolStartedWire.members),
    Wire.record("ToolFinishedWire", ToolFinishedWire.members),
    Wire.record("ApprovalRequestedWire", ApprovalRequestedWire.members),
    Wire.record("MessageDelivered", MessageDelivered.members),
    Wire.record("ShellStarted", ShellStarted.members),
    Wire.record("ShellFinished", ShellFinished.members),
    Wire.record("Todo", Todo.members),
    Wire.record("Todos", Todos.members),
    Wire.record("CompactionFinished", CompactionFinished.members),
    Wire.record("QuestionOption", Questions.QuestionOption.members),
    Wire.record("Question", Questions.Question.members),
    Wire.record("QuestionAsked", Questions.QuestionAsked.members),
    Wire.record("QuestionResolved", QuestionResolved.members),
    Wire.record("QuestionResolvedWire", QuestionResolvedWire.members),
    Wire.record("TurnFinished", TurnFinished.members),
    Wire.record("ResolvedWire", ResolvedWire.members),
    Wire.record("TurnStartedWire", TurnStartedWire.members),
    Wire.record("TurnFinishedWire", TurnFinishedWire.members),
    Wire.record("Failure", Errors.Failure.members),
  ]

  values = [
    Wire.values("EventKind", event_kinds().map(&kind_name)),
    Wire.values("ApprovalSource", approval_sources().map(&source_name)),
    Wire.values("StopReason", known_stop_reasons().map(&stop_reason_name)),
    Wire.values("TodoStatus", TODO_STATUSES),
  ]

  records + values
end

def usage_wire(usage: Usage) -> UsageWire
  UsageWire(
    input: usage.input,
    output: usage.output,
    cache_read: usage.cache_read,
    cache_write: usage.cache_write,
    context: usage.context,
    cost: Wire.field(usage.cost),
    turn_cost: Wire.field(usage.turn_cost),
    session_cost: Wire.field(usage.session_cost),
    window: Wire.field(usage.window),
    call_output: Wire.field(usage.call_output),
    call_reasoning: Wire.field(usage.call_reasoning),
    call_answer: Wire.field(usage.call_answer),
    output_ms: Wire.field(usage.output_ms),
    answer_ms: Wire.field(usage.answer_ms),
    reasoning_ms: Wire.field(usage.reasoning_ms),
    session: text_field(usage.session),
  )
end

## The `Usage` of `wire`; no count or cost is negative, and every cost is finite.
def usage_of_wire(wire: UsageWire) -> Result[Usage]
  usage = Usage(
    input: wire.input,
    output: wire.output,
    cache_read: wire.cache_read,
    cache_write: wire.cache_write,
    context: wire.context,
    cost: Wire.optional(wire.cost),
    turn_cost: Wire.optional(wire.turn_cost),
    session_cost: Wire.optional(wire.session_cost),
    window: Wire.optional(wire.window),
    call_output: Wire.optional(wire.call_output),
    call_reasoning: Wire.optional(wire.call_reasoning),
    call_answer: Wire.optional(wire.call_answer),
    output_ms: Wire.optional(wire.output_ms),
    answer_ms: Wire.optional(wire.answer_ms),
    reasoning_ms: Wire.optional(wire.reasoning_ms),
    session: Wire.optional(wire.session),
  )

  counts = [usage.input, usage.output, usage.cache_read, usage.cache_write, usage.context]
  optional = (
    Wire.option_list(usage.window) +
    Wire.option_list(usage.call_output) +
    Wire.option_list(usage.call_reasoning) +
    Wire.option_list(usage.call_answer) +
    Wire.option_list(usage.output_ms) +
    Wire.option_list(usage.answer_ms) +
    Wire.option_list(usage.reasoning_ms)
  )

  for value in counts + optional
    try Wire.non_negative("usage", value)
  end

  # The reasoning and answer apart add up to the output of the call, when all three come.
  for output in Wire.option_list(usage.call_output)
    for reasoning in Wire.option_list(usage.call_reasoning)
      for answer in Wire.option_list(usage.call_answer)
        if reasoning > output or answer + reasoning != output
          return error("call_answer and call_reasoning do not add up to call_output", kind: Kinds.KIND_INVALID)
        end
      end
    end
  end

  # The split comes together or not at all, and only against the output of the call it splits.
  if usage.call_reasoning.some? and usage.call_answer.none?
    return error("call_reasoning without call_answer", kind: Kinds.KIND_INVALID)
  end

  if usage.call_answer.some? and usage.call_reasoning.none?
    return error("call_answer without call_reasoning", kind: Kinds.KIND_INVALID)
  end

  if usage.call_answer.some? and usage.call_output.none?
    return error("call_answer without call_output", kind: Kinds.KIND_INVALID)
  end

  # A phase time comes with the whole output time it is part of.
  if usage.answer_ms.some? and usage.output_ms.none?
    return error("answer_ms without output_ms", kind: Kinds.KIND_INVALID)
  end

  if usage.reasoning_ms.some? and usage.output_ms.none?
    return error("reasoning_ms without output_ms", kind: Kinds.KIND_INVALID)
  end

  # Neither phase, nor both together, outlasts the whole output it is part of.
  for output_ms in Wire.option_list(usage.output_ms)
    for answer_ms in Wire.option_list(usage.answer_ms)
      return error("answer_ms is over output_ms", kind: Kinds.KIND_INVALID) if answer_ms > output_ms

      for reasoning_ms in Wire.option_list(usage.reasoning_ms)
        if answer_ms + reasoning_ms > output_ms
          return error("answer_ms and reasoning_ms are over output_ms", kind: Kinds.KIND_INVALID)
        end
      end
    end

    for reasoning_ms in Wire.option_list(usage.reasoning_ms)
      return error("reasoning_ms is over output_ms", kind: Kinds.KIND_INVALID) if reasoning_ms > output_ms
    end
  end

  for cost in Wire.option_list(usage.cost) + Wire.option_list(usage.turn_cost) + Wire.option_list(usage.session_cost)
    # Infinity and NaN are not equal to themselves minus themselves.
    if cost < 0.0 or cost - cost != 0.0
      return error("a cost of usage is negative or not finite", kind: Kinds.KIND_INVALID)
    end
  end

  ok(usage)
end

## The call `wire` names, with its child session when it has one.
def tool_started_of(wire: ToolStartedWire) -> ToolStarted
  ToolStarted(
    call_id: wire.call_id,
    name: wire.name,
    summary: wire.summary,
    session: Wire.optional(wire.session),
    questions: Wire.optional(wire.questions),
  )
end

def tool_finished_of(wire: ToolFinishedWire) -> ToolFinished
  ToolFinished(
    call_id: wire.call_id,
    ok: wire.ok,
    summary: wire.summary,
    duration_ms: wire.duration_ms,
    output: wire.output,
    diff: wire.diff,
    session: Wire.optional(wire.session),
    answers: Wire.optional(wire.answers),
  )
end

def requested_of(wire: ApprovalRequestedWire) -> ApprovalRequested
  ApprovalRequested(
    approval_id: wire.approval_id,
    call_id: wire.call_id,
    tool: wire.tool,
    preview: wire.preview,
    detail: wire.detail,
    prefix: wire.prefix,
    session: Wire.optional(wire.session),
  )
end

## `started` on the wire: no `session` key without a child session.
def started_wire(started: ToolStarted) -> ToolStartedWire
  ToolStartedWire(
    call_id: started.call_id,
    name: started.name,
    summary: started.summary,
    session: text_field(started.session),
    questions: Wire.field(started.questions),
  )
end

def finished_wire(finished: ToolFinished) -> ToolFinishedWire
  ToolFinishedWire(
    call_id: finished.call_id,
    ok: finished.ok,
    summary: finished.summary,
    duration_ms: finished.duration_ms,
    output: finished.output,
    diff: finished.diff,
    session: text_field(finished.session),
    answers: Wire.field(finished.answers),
  )
end

def requested_wire(requested: ApprovalRequested) -> ApprovalRequestedWire
  ApprovalRequestedWire(
    approval_id: requested.approval_id,
    call_id: requested.call_id,
    tool: requested.tool,
    preview: requested.preview,
    detail: requested.detail,
    prefix: requested.prefix,
    session: text_field(requested.session),
  )
end

## A list with an item whose status is out of `TODO_STATUSES` is invalid.
def check_todos(todos: List[Todo]) -> Result[Void]
  for todo in todos
    return error("invalid todo status", kind: Kinds.KIND_INVALID) if not TODO_STATUSES.include?(todo.status)
  end

  ok()
end

private

struct ResolvedWire
  approval_id: String
  decision: String
  source: String
end

struct QuestionResolvedWire
  question_id: String
  source: String
  answers: JSON.Field[List[List[String]]]
end

struct TurnStartedWire
  turn_id: String
  history_size: JSON.Field[Int]
  source: JSON.Field[String]
  message_id: JSON.Field[String]
  model: JSON.Field[String]
  provider: JSON.Field[String]
  messages: JSON.Field[List[StartedMessageWire]]
end

struct TurnFinishedWire
  turn_id: String
  stop_reason: String
  history_size: JSON.Field[Int]
  max_tokens: JSON.Field[Int]
end

def following_reason(reason: StopReason) -> Optional[StopReason]
  case reason
    StopReason.EndTurn -> some(StopReason.MaxTokens)
    StopReason.MaxTokens -> some(StopReason.Refusal)
    StopReason.Refusal -> some(StopReason.Cancelled)
    StopReason.Cancelled -> some(StopReason.LoopGuard)
    StopReason.LoopGuard -> some(StopReason.MaxRounds)
    StopReason.MaxRounds -> none
    StopReason.Other(_) -> none
  end
end

def listed(field: JSON.Field[List[StartedMessageWire]]) -> List[StartedMessage]
  case field
    JSON.Field.Value(found) ->
      found.map { |m| StartedMessage(id: m.id, text: m.text, images: Wire.optional(m.images).unwrap_or([])) }
    _ -> []
  end
end

def started_messages(found: List[StartedMessage]) -> JSON.Field[List[StartedMessageWire]]
  return JSON.Field.Absent if found.empty?

  JSON.Field.Value(found.map { |m| StartedMessageWire(id: m.id, text: m.text, images: Images.listed(m.images)) })
end

# A message without a source has no `source` key, as an older server sent it.
def encode_queued(queued: MessageQueued) -> String
  wire = MessageQueuedWire(
    turn_id: queued.turn_id,
    text: queued.text,
    message_id: queued.message_id,
    source: text_field(queued.source),
    id: text_field(queued.id),
    images: Images.listed(queued.images),
  )

  JSON.encode(wire)
end

def encode_delivered(delivered: MessageDelivered) -> String
  wire = MessageDeliveredWire(
    turn_id: delivered.turn_id,
    text: delivered.text,
    message_id: delivered.message_id,
    id: text_field(delivered.id),
    images: Images.listed(delivered.images),
  )

  JSON.encode(wire)
end

def text_field(text: Optional[String]) -> JSON.Field[String]
  case text
    some(t) -> JSON.Field.Value(t)
    none -> JSON.Field.Absent
  end
end

# An event of an older server has no `history_size`.
def field(size: Optional[Int]) -> JSON.Field[Int]
  case size
    some(n) -> JSON.Field.Value(n)
    none -> JSON.Field.Absent
  end
end

def history_size(size: JSON.Field[Int]) -> Result[Optional[Int]]
  case size
    JSON.Field.Value(n) ->
      try Wire.non_negative("history_size", n)
      ok(some(n))
    _ -> ok(none)
  end
end

def decode_resync(data: String) -> Result[Event]
  case JSON.parse(data)
    ok(json) if JSON.kind(json) == "object" -> ok(Event.Resync)
    _ -> error("resync data must be a JSON object", kind: Kinds.KIND_INVALID)
  end
end
