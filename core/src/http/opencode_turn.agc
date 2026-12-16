## The messages of a turn as the OpenCode app's reducer builds them from the events: one assistant message for what the
## model does between two user messages, with a part for each run of reasoning, of text and each tool call, in the
## order they came. Pure: a message in progress and an event in, the frames out. The message keeps its items as the
## history will show them after the turn (see `Translate.parts_of`), which gives its finish, and the rules of the read
## hold here: a run that says nothing but blanks is no part, and a call id that the message already has gets another
## (`Translate.tool_id_in`).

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

## A run of text or of reasoning (`kind`); `ordinal` counts the runs of its kind in the message, once it is a part.
struct Run
  kind: String
  text: String
  ordinal: Int = 0
end

## An assistant message in progress. `items` are as the history will hold them once the turn is over: the thinking and
## the calls (the first call of a round with the text before it as its `lead`); `answer` is the text of the runs that no
## call followed. `run` is the part that is open; `blank_text` and `blank_thought` what a run of the kind has said so far
## when it is nothing but blanks, which is no part until the run says more (the read drops a round's blank text and
## thinking, and keeps the blanks that start a longer one).
struct Open
  id: String
  anchor: String
  items: List[Protocol.Message] = []
  run: Optional[Run] = none
  blank_text: String = ""
  blank_thought: String = ""
  lead: String = ""
  answer: String = ""
  texts: Int = 0
  thoughts: Int = 0
  fed: Bool = false
  tokens: Optional[Protocol.Usage] = none
  output: Int = 0
  reasoning: Int = 0
end

struct Step
  open: Open
  frames: List[Frame]
end

## The id the app knows the message of a turn by, from the user message that it answers.
def message_id(anchor: String) -> String = "#{anchor}.a"

## A message that starts: the frame `session.step.started`.
def begin(place: Place, anchor: String) -> Step
  open = Open(id: message_id(anchor), anchor: anchor)
  model = Wire.encode_model_ref(Translate.model_of(place.model).unwrap_or("default"), place.provider)
  more = (
    ",\"agent\":\"build\",\"model\":#{model},\"assistantMessageID\":#{Wire.quoted(open.id)},\"started\":#{Time.now_ms}"
  )

  Step(open: open, frames: [located(place, "session.step.started", more)])
end

## A piece of text or of reasoning (`kind`): it goes to the run that is open, or starts one after closing the other once
## it is more than blanks.
def delta(place: Place, open: Open, kind: String, piece: String) -> Step
  return Step(open: open, frames: []) if piece.empty?

  case open.run
    some(run) if run.kind == kind ->
      more = ",\"ordinal\":#{run.ordinal},\"delta\":#{Wire.quoted(piece)}"
      grown = open.with(run: some(run.with(text: "#{run.text}#{piece}")))
      return Step(open: grown, frames: [message_frame(place, open, "session.#{kind}.delta", more)])
    _ -> nil
  end

  said = "#{blank_of(open, kind)}#{piece}"
  return Step(open: with_blank(open, kind, said), frames: []) if said.strip.empty?

  started(place, with_blank(open, kind, ""), kind, said)
end

## A call of the model: the run that is open ends (its text leads the call), then the call's four events. A call of a
## child session is none of the message's: the hub does not give it here.
def tool_started(place: Place, open: Open, started: Protocol.ToolStarted) -> Step
  closed = close_run(place, open.with(blank_text: "", blank_thought: ""), true)
  fed = fed_frames(place, closed.open)
  current = fed.open
  lead: Optional[String] = none
  if not current.lead.empty?
    lead = some(current.lead)
  end

  item = Protocol.Message(role: Protocol.Role.Assistant, text: "", tool: some(started), lead: lead)
  input = Translate.tool_input(started.name, started.summary)
  metadata = "{\"summary\":#{Wire.quoted(started.summary)}}"
  id = Wire.quoted(Translate.tool_id_in(current.items, started.call_id))
  frames = [
    message_frame(place, current, "session.tool.input.started", ",\"id\":#{id},\"name\":#{named(started.name)}"),
    message_frame(place, current, "session.tool.input.ended", ",\"id\":#{id},\"text\":#{Wire.quoted(input)}"),
    message_frame(place, current, "session.tool.called", ",\"id\":#{id},\"input\":#{input},\"executed\":false"),
    message_frame(place, current, "session.tool.progress", ",\"id\":#{id},\"metadata\":#{metadata}"),
  ]

  Step(open: current.with(items: current.items.push(item), lead: ""), frames: closed.frames + fed.frames + frames)
end

## A call ended. What the history keeps of it is its summary, so that is what the app is told.
def tool_finished(place: Place, open: Open, done: Protocol.ToolFinished) -> Step
  kept = done.with(output: none, diff: none)
  items = open.items
  for at in (0...items.size).to_a
    if items[at].tool.map { |t| t.call_id == done.call_id }.unwrap_or(false) and items[at].done.none?
      id = Translate.tool_id_in(items.take(at), done.call_id)
      return Step(
        open: open.with(items: items.set(at, items[at].with(done: some(kept)))),
        frames: [tool_end(place, open, id, kept)],
      )
    end
  end

  Step(open: open, frames: [])
end

## The usage of a model call: it counts toward the tokens of the message that is open.
def counted(open: Open, usage: Protocol.Usage) -> Open
  reasoning = usage.call_reasoning.unwrap_or(0)
  answer = usage.call_answer.unwrap_or(usage.call_output.unwrap_or(0) - reasoning)
  open.with(tokens: some(usage), output: open.output + answer, reasoning: open.reasoning + reasoning)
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
  ended = close_run(place, open, false)
  settled = ended.open
  items = settled.items
  if not settled.answer.empty?
    items = items.push(Protocol.Message(role: Protocol.Role.Assistant, text: settled.answer))
  end

  frames = ended.frames
  for at in (0...settled.items.size).to_a
    item = settled.items[at]
    for call in option_list(item.tool)
      if item.done.none?
        id = Translate.tool_id_in(settled.items.take(at), call.call_id)
        frames = frames.push(tool_unfinished(place, settled, id))
      end
    end
  end

  frames = frames.push(message_frame(place, settled, "session.step.streamed", ""))
  finish: Optional[Protocol.StopReason] = none
  if reason != some(Protocol.StopReason.EndTurn)
    finish = reason
  end

  group = Translate.MessageGroup(kind: "assistant", first_index: 0, items: items, finish: finish)
  frames.push(step_end(place, settled, group, reason, failure))
end

private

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
  closed = close_run(place, open, false)
  fed = fed_frames(place, closed.open)
  current = fed.open
  ordinal = current.texts
  if kind == "reasoning"
    ordinal = current.thoughts
  end

  run = Run(kind: kind, text: said, ordinal: ordinal)
  opened = message_frame(place, current, "session.#{kind}.started", ",\"ordinal\":#{ordinal}")
  more = ",\"ordinal\":#{ordinal},\"delta\":#{Wire.quoted(said)}"
  told = message_frame(place, current, "session.#{kind}.delta", more)
  counted_run = current.with(run: some(run))
  if kind == "reasoning"
    counted_run = counted_run.with(thoughts: ordinal + 1)
  else
    counted_run = counted_run.with(texts: ordinal + 1)
  end

  Step(open: counted_run, frames: closed.frames + fed.frames + [opened, told])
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

# The run that is open ends: its text goes to the call that follows, else to the answer; its thinking is an item.
def close_run(place: Place, open: Open, before_call: Bool) -> Step
  case open.run
    some(run) ->
      ended = message_frame(
        place,
        open,
        "session.#{run.kind}.ended",
        ",\"ordinal\":#{run.ordinal},\"text\":#{Wire.quoted(run.text)}",
      )

      closed = open.with(run: none)
      if run.kind == "reasoning"
        thought = Protocol.Message(role: Protocol.Role.Assistant, text: run.text, thinking: true)
        closed = closed.with(items: closed.items.push(thought))
      elsif before_call
        closed = closed.with(lead: "#{closed.lead}#{run.text}")
      else
        closed = closed.with(answer: "#{closed.answer}#{run.text}")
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
  group: Translate.MessageGroup,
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

  finish = Translate.finish_text_of(group).unwrap_or("stop")
  raw = Wire.quoted(finish)
  more = ",\"finish\":#{raw},\"rawFinish\":#{raw},\"cost\":#{cost_of(open)},\"tokens\":#{tokens_of(open)}"
  message_frame(place, open, "session.step.ended", more)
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

def cost_of(open: Open) -> Float = open.tokens.map { |usage| usage.cost.unwrap_or(0.0) }.unwrap_or(0.0)

# The last call's input and caches, and what the message's calls said in total (the thinking apart, as
# OpenCode counts).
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
