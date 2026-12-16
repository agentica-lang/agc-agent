## The messages of a turn as the OpenCode app's reducer builds them from the events: one assistant message for what the
## model does between two user messages, with a part for each run of reasoning, of text and each tool call, in the
## order they came. A message in progress and an event in, the frames out (`begin` reads the clock for `started`). The
## frames follow the read of the finished turn (see `Translate.parts_of`): a run that says nothing but blanks is no part
## and a call id that the message already has gets another (`Translate.call_id_after`).

import Protocol from "pkg/protocol/protocol"
import Translate from "opencode_sessions"
import Wire from "opencode_wire"

## One event of the stream before its envelope: `id` is the event's own when the reads need it to be (the idle row of a
## turn), else "" and the hub makes one; `directory` is the event's `location`, "" for the events that OpenCode sends
## without one (the executions, the usage and a delete: the app reads none there); `data` is the JSON of its `data`.
struct Frame
  type: String
  id: String = ""
  directory: String
  data: String
end

## What the frames of a session name: its id for the app, its folder, and the model that the turn runs.
struct Place
  session: String
  directory: String
  model: String
  provider: String
end

## A run of text or of reasoning (`kind`) as pieces; `ordinal` counts the runs of its kind in the message.
struct Run
  kind: String
  pieces: List[String] = []
  ordinal: Int = 0
end

## A part of the message as the stream told it: a finished run of text or reasoning, or a call with what is known of
## its end. `id` is the id that the message gives the call.
struct Part
  kind: String
  text: String = ""
  id: String = ""
  tool: Optional[Protocol.ToolStarted] = none
  done: Optional[Protocol.ToolFinished] = none
end

## An assistant message in progress, from the first thing that is shown (`begun` tells whether its start went out).
## `run` is the part that is open; `blank_text` and `blank_thought` what a run of the kind has said so far when it is
## nothing but blanks, which is no part until the run says more (the read drops a round's blank text and thinking, and
## keeps the blanks that start a longer one). `answered` is whether the text after the last call is said. `calls` are
## the ids the message gives its own calls, `counts` how many calls each id of the model had, `waiting` the calls of
## an id that have not ended, in order.
struct Open
  id: String
  anchor: String
  begun: Bool = false
  run: Optional[Run] = none
  blank_text: String = ""
  blank_thought: String = ""
  answered: Bool = false
  texts: Int = 0
  thoughts: Int = 0
  fed: Bool = false
  calls: List[String] = []
  counts: Map[String, Int] = {}
  waiting: Map[String, List[String]] = {}
  parts: List[Part] = []
  tokens: Optional[Protocol.Usage] = none
  output: Int = 0
  reasoning: Int = 0
  cost: Float = 0.0
end

struct Step
  open: Open
  frames: List[Frame]
end

## The id the app knows the message of a turn by, from the user message that it answers.
def message_id(anchor: String) -> String = "#{anchor}.a"

## The message that answers the user message `anchor`, before anything of it is shown.
def opened(anchor: String) -> Open = Open(id: message_id(anchor), anchor: anchor)

## The frame `session.step.started` of a message: its first output, or the end of a turn that failed or stopped.
def begin(place: Place, open: Open) -> Step
  model = Wire.encode_model_ref(Translate.model_of(place.model).unwrap_or("default"), place.provider)
  more = (
    ",\"agent\":\"build\",\"model\":#{model},\"assistantMessageID\":#{Wire.quoted(open.id)},\"started\":#{Time.now_ms}"
  )

  Step(open: open.with(begun: true), frames: [located(place, "session.step.started", more)])
end

## A piece of text or of reasoning (`kind`): it goes to the run that is open, or starts one after closing the other once
## it is more than blanks.
def delta(place: Place, before: Open, kind: String, piece: String) -> Step
  return Step(open: before, frames: []) if piece.empty?

  # Text after blank reasoning ends that block, which the read drops: its blanks lead no later reasoning.
  open = before
  if kind == "text"
    open = before.with(blank_thought: "")
  end

  case open.run
    some(run) if run.kind == kind ->
      more = ",\"ordinal\":#{run.ordinal},\"delta\":#{Wire.quoted(piece)}"
      grown = open.with(run: some(run.with(pieces: run.pieces.push(piece))))
      return Step(open: grown, frames: [message_frame(place, open, "session.#{kind}.delta", more)])
    _ -> nil
  end

  said = "#{blank_of(open, kind)}#{piece}"
  return Step(open: with_blank(open, kind, said), frames: []) if said.strip.empty?

  started(place, with_blank(open, kind, ""), kind, said)
end

## A call of the model: the run that is open ends (its text leads the call), then the call's four events. The hub does
## not give a call of a child session here.
def tool_started(place: Place, open: Open, started: Protocol.ToolStarted) -> Step
  closed = close_run(place, open.with(blank_text: "", blank_thought: ""))
  fed = fed_frames(place, closed.open)
  current = fed.open
  seen = current.counts.get(started.call_id).unwrap_or(0)
  call = Translate.call_id_after(started.call_id, seen)

  waiting = current.waiting.put(started.call_id, current.waiting.get(started.call_id).unwrap_or([]).push(call))
  calls = current.calls.push(call)
  counts = current.counts.put(started.call_id, seen + 1)
  input = Translate.tool_input(started.name, started.summary)
  metadata = "{\"summary\":#{Wire.quoted(started.summary)}}"
  id = Wire.quoted(call)
  frames = [
    message_frame(place, current, "session.tool.input.started", ",\"id\":#{id},\"name\":#{named(started.name)}"),
    message_frame(place, current, "session.tool.input.ended", ",\"id\":#{id},\"text\":#{Wire.quoted(input)}"),
    message_frame(place, current, "session.tool.called", ",\"id\":#{id},\"input\":#{input},\"executed\":false"),
    message_frame(place, current, "session.tool.progress", ",\"id\":#{id},\"metadata\":#{metadata}"),
  ]

  parts = current.parts.push(Part(kind: "tool", id: call, tool: some(started)))
  settled = current.with(answered: false, calls: calls, counts: counts, waiting: waiting, parts: parts)
  Step(open: settled, frames: closed.frames + fed.frames + frames)
end

## A call ended. What the history keeps of it is its summary, so that is what the app is told.
def tool_finished(place: Place, open: Open, done: Protocol.ToolFinished) -> Step
  ids = open.waiting.get(done.call_id).unwrap_or([])
  return Step(open: open, frames: []) if ids.empty?

  waiting = open.waiting.put(done.call_id, ids.drop(1))
  if ids.size == 1
    waiting = open.waiting.delete(done.call_id)
  end

  ended = open.with(waiting: waiting, parts: open.parts.map { |part| ended_part(part, ids[0], done) })
  Step(open: ended, frames: [tool_end(place, open, ids[0], done)])
end

## The parts of the message as the app holds them now, in the order the stream told them: the run that is open
## has the text so far, and a call that never ended in a message that is over is one that failed.
def shown_parts(open: Open, over: Bool, created_ms: Int) -> List[String]
  parts = open.parts
  for run in option_list(open.run)
    parts = parts.push(Part(kind: run.kind, text: run.pieces.join("")))
  end

  parts.map do |part|
    case part.tool
      some(started) ->
        item = Protocol.Message(role: Protocol.Role.Assistant, text: "", tool: part.tool, done: part.done)
        Translate.encode_tool_part(item, started, part.id, over, created_ms)
      none -> Translate.text_part(part.kind, part.text)
    end
  end
end

## The message as `close` leaves it: its open run is a part of it, and nothing of it is open.
def settled(place: Place, open: Open) -> Open = close_run(place, open.with(blank_text: "", blank_thought: "")).open

## The `finish` of a message that a steered message ended.
def finish_after(open: Open) -> String = finish_text(open, none)

## The usage of a model call: it counts toward the tokens and the cost of the message that is open.
def counted(open: Open, usage: Protocol.Usage) -> Open
  reasoning = usage.call_reasoning.unwrap_or(0)
  answer = usage.call_answer.unwrap_or(usage.call_output.unwrap_or(0) - reasoning)
  open.with(
    tokens: some(usage),
    output: open.output + answer,
    reasoning: open.reasoning + reasoning,
    cost: open.cost + usage.cost.unwrap_or(0.0),
  )
end

## The message ends: its open run, the calls that never ended, and the end of its step (a failed one for a stopped or
## failed turn, as OpenCode's recordings show). `reason` is how the turn ended, none for a message that a steered message
## closed; `failure` the error that it met.
def close(
  place: Place,
  open: Open,
  reason: Optional[Protocol.StopReason],
  failure: Optional[Protocol.Failure],
) -> List[Frame]
  ended = close_run(place, open.with(blank_text: "", blank_thought: ""))
  settled = ended.open
  frames = ended.frames
  unended: Map[String, Bool] = {}
  for ids in settled.waiting.values
    for call in ids
      unended = unended.put(call, true)
    end
  end

  for call in settled.calls
    if unended.key?(call)
      frames = frames.push(tool_unfinished(place, settled, call))
    end
  end

  frames = frames.push(message_frame(place, settled, "session.step.streamed", ""))
  frames.push(step_end(place, settled, reason, failure))
end

private

# What the app is told of a call's end is its summary alone, so that is what the part keeps.
def ended_part(part: Part, id: String, done: Protocol.ToolFinished) -> Part
  return part if part.id != id or part.tool.none?

  part.with(done: some(done.with(output: none, diff: none)))
end

def blank_of(open: Open, kind: String) -> String
  return open.blank_thought if kind == "reasoning"

  open.blank_text
end

def with_blank(open: Open, kind: String, blank: String) -> Open
  return open.with(blank_thought: blank) if kind == "reasoning"

  open.with(blank_text: blank)
end

# A run of `kind` that has something to show starts as a part, the other kind's open run ending first.
def started(place: Place, open: Open, kind: String, said: String) -> Step
  closed = close_run(place, open)
  fed = fed_frames(place, closed.open)
  current = fed.open
  ordinal = current.texts
  if kind == "reasoning"
    ordinal = current.thoughts
  end

  run = Run(kind: kind, pieces: [said], ordinal: ordinal)
  opened_part = message_frame(place, current, "session.#{kind}.started", ",\"ordinal\":#{ordinal}")
  more = ",\"ordinal\":#{ordinal},\"delta\":#{Wire.quoted(said)}"
  told = message_frame(place, current, "session.#{kind}.delta", more)
  counted_run = current.with(run: some(run))
  if kind == "reasoning"
    counted_run = counted_run.with(thoughts: ordinal + 1)
  else
    counted_run = counted_run.with(texts: ordinal + 1)
  end

  Step(open: counted_run, frames: closed.frames + fed.frames + [opened_part, told])
end

def located(place: Place, type: String, more: String) -> Frame
  Frame(type: type, directory: place.directory, data: "{\"sessionID\":#{Wire.quoted(place.session)}#{more}}")
end

def message_frame(place: Place, open: Open, type: String, more: String) -> Frame
  located(place, type, ",\"assistantMessageID\":#{Wire.quoted(open.id)}#{more}")
end

def named(name: String) -> String = Wire.quoted(Translate.tool_name(name))

# The first output of a message tells the app when the model began.
def fed_frames(place: Place, open: Open) -> Step
  return Step(open: open, frames: []) if open.fed

  Step(open: open.with(fed: true), frames: [message_frame(place, open, "session.step.first-token", "")])
end

# The run that is open ends. Text that a call follows is that call's, so only text after the last call answers.
def close_run(place: Place, open: Open) -> Step
  case open.run
    some(run) ->
      ended = message_frame(
        place,
        open,
        "session.#{run.kind}.ended",
        ",\"ordinal\":#{run.ordinal},\"text\":#{Wire.quoted(run.pieces.join(""))}",
      )

      closed = open.with(run: none, parts: open.parts.push(Part(kind: run.kind, text: run.pieces.join(""))))
      if run.kind == "text"
        closed = closed.with(answered: true)
      end

      Step(open: closed, frames: [ended])
    none -> Step(open: open, frames: [])
  end
end

def tool_end(place: Place, open: Open, id: String, done: Protocol.ToolFinished) -> Frame
  quoted = Wire.quoted(id)
  metadata = "\"metadata\":{\"summary\":#{Wire.quoted(done.summary)}},\"executed\":false"
  if done.ok
    content = "[{\"type\":\"text\",\"text\":#{Wire.quoted(done.summary)}}]"
    return message_frame(place, open, "session.tool.success", ",\"id\":#{quoted},\"content\":#{content},#{metadata}")
  end

  problem = "{\"type\":\"tool.execution\",\"message\":#{Wire.quoted(done.summary)}}"
  message_frame(place, open, "session.tool.failed", ",\"id\":#{quoted},\"error\":#{problem},#{metadata}")
end

def tool_unfinished(place: Place, open: Open, id: String) -> Frame
  quoted = Wire.quoted(id)
  problem = "{\"type\":\"tool.execution\",\"message\":\"The call did not finish before the turn ended\"}"
  message_frame(place, open, "session.tool.failed", ",\"id\":#{quoted},\"error\":#{problem},\"executed\":false")
end

def step_end(
  place: Place,
  open: Open,
  reason: Optional[Protocol.StopReason],
  failure: Optional[Protocol.Failure],
) -> Frame
  case reason
    some(Protocol.StopReason.Cancelled) ->
      problem = "{\"type\":\"aborted\",\"message\":\"Step interrupted\"}"
      return message_frame(place, open, "session.step.failed", ",\"error\":#{problem}")
    some(Protocol.StopReason.LoopGuard) -> return failed_step(place, open, failure, "the loop guard ended the turn")
    some(Protocol.StopReason.Other(name)) if name == "error" ->
      return failed_step(place, open, failure, "the turn failed")
    _ -> nil
  end

  raw = Wire.quoted(finish_text(open, reason))
  more = ",\"finish\":#{raw},\"rawFinish\":#{raw},\"cost\":#{open.cost},\"tokens\":#{tokens_of(open)}"
  message_frame(place, open, "session.step.ended", more)
end

# The `finish` of the message as the read gives it: a stop reason other than the end of the turn names it, else the
# message that ends on a call is `tool-calls` and any other `stop`.
def finish_text(open: Open, reason: Optional[Protocol.StopReason]) -> String
  finish: Optional[Protocol.StopReason] = none
  if reason != some(Protocol.StopReason.EndTurn)
    finish = reason
  end

  last = Protocol.Message(role: Protocol.Role.Assistant, text: "answer")
  if not open.answered and not open.calls.empty?
    last = Protocol.Message(
      role: Protocol.Role.Assistant,
      text: "",
      tool: some(Protocol.ToolStarted(call_id: "", name: "", summary: "")),
    )
  end

  group = Translate.MessageGroup(kind: "assistant", first_index: 0, items: [last], finish: finish)
  Translate.finish_text_of(group).unwrap_or("stop")
end

def failed_step(place: Place, open: Open, failure: Optional[Protocol.Failure], fallback: String) -> Frame
  kind = "unknown"
  message = fallback
  for found in option_list(failure)
    kind = found.kind
    message = found.message
  end

  problem = "{\"type\":#{Wire.quoted(kind)},\"message\":#{Wire.quoted(message)}}"
  message_frame(place, open, "session.step.failed", ",\"error\":#{problem}")
end

# The last call's input and caches, and what the message's calls said in total (the thinking apart, as OpenCode
# counts).
def tokens_of(open: Open) -> String
  input = open.tokens.map { |usage| usage.input }.unwrap_or(0)
  read = open.tokens.map { |usage| usage.cache_read }.unwrap_or(0)
  write = open.tokens.map { |usage| usage.cache_write }.unwrap_or(0)
  head = "{\"input\":#{input},\"output\":#{open.output},\"reasoning\":#{open.reasoning}"
  "#{head},\"cache\":{\"read\":#{read},\"write\":#{write}}}"
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
