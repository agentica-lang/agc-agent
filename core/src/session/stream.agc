## The events of a session: each goes to the session's file, then to every subscriber; a client that attaches
## replays what the session keeps.

import Actor from "std/actor"
import Protocol from "pkg/protocol/protocol"
import SSE from "pkg/sse/sse"
import Extensions from "../config/registry"
import Session from "state"
import Store from "store"
import Logger from "std/logger"

## Room in a subscriber's channel past its replay; a client that falls this far behind is dropped.
LIVE_ROOM = 1024
RESERVE = 1000

def attach(state: Session.State, last: Optional[Int], reply: Actor.Reply[Channel[Bytes]]) -> Session.State
  from = last.unwrap_or(state.counter)
  first = state.counter + 1
  if not state.log.empty?
    first = state.log[0].id
  end

  replay: List[String] = []
  if from > state.counter or from < first - 1 or from < state.lost_below
    replay = [frame("", Protocol.Event.Resync)]
  else
    replay = lost_after(state, from)
    for logged in state.log.select { |l| l.id > from }
      replay = replay.push(frame(Protocol.format_event_id(logged.id), logged.event)) + lost_after(state, logged.id)
    end
  end

  out: Channel[Bytes] = Channel.new(replay.size + LIVE_ROOM)
  for text in replay
    _ = out.send(text.bytes, 0)
  end

  if not Actor.reply(reply, out)
    out.close
    return state
  end

  prune(state.with(subscribers: state.subscribers.push(out), ever_attached: true))
end

## Drops the clients that left, and notes when the last one did.
def prune(state: Session.State) -> Session.State
  live = state.subscribers.select { |out| not out.closed? }
  return state.with(subscribers: live, alone_since: none) if not live.empty?
  return state.with(subscribers: live) if state.alone_since.some?

  state.with(subscribers: live, alone_since: some(Time.monotonic_ms))
end

## Whether the session is past the disconnect grace (`setup.disconnect_grace_ms`, 0 disabled): a client
## attached at least once, the last one left past the grace ago, and the running turn is not a detached one
## (queued while no client was attached, which the rule must leave alone). For `child`, also that detached work did
## not start it. Internal observers never count: presence is the SSE subscribers `prune` tracks.
def beyond_grace(state: Session.State, child: Optional[String] = none) -> Bool
  # A child never applies the rule itself: its parent's presence governs it, through the sweep.
  return false if state.setup.disconnect_grace_ms <= 0 or not state.ever_attached or state.setup.parent.some?
  return false if option_list(child).any? { |id| state.detached_children.include?(id) }

  case state.alone_since
    some(since) ->
      return false if Time.monotonic_ms - since < state.setup.disconnect_grace_ms

      case state.turn
        some(turn) if state.detached_turn == some(turn.id) -> false
        _ -> true
      end

    none -> false
  end
end

def frame(id: String, event: Protocol.Event) -> String
  sse = SSE.Event(name: Protocol.event_name(event), data: Protocol.encode_event(event), id: id)
  SSE.encode(sse).unwrap_or("")
end

## A `usage` of one call goes out with the session's output and cost so far, which count it once it is saved, and the
## model's window when it is known; `call_output` keeps the call's own output. A call that a stop cut is not counted:
## its `usage` comes after the turn ended, if at all.
def emit_counted(state: Session.State, event: Protocol.Event) -> Session.State
  case event
    Protocol.Event.Usage(usage) ->
      sum = summed(state, usage, to_turn: true)
      emitted = emit(state, Protocol.Event.Usage(sum.counted))
      return emitted if emitted.counter == state.counter

      emitted.with(
        output: sum.output,
        context: usage.context,
        measured: some(Session.Measured(setup: state.turn.map { |t| t.setup }.unwrap_or(none).unwrap_or(state.setup))),
        usage: some(sum.counted),
        cost: sum.cost,
        turn_cost: sum.turn_cost,
      )
    Protocol.Event.Todos(list) ->
      emitted = emit(state, event)
      return emitted if emitted.counter == state.counter

      emitted.with(todos: list.todos)
    _ -> emit(state, event)
  end
end

## A `usage` of a child's call: it adds the child's cost to the parent's session sums, like `emit_counted`, and
## to the turn sum only while the parent has a running turn, so a late child call never lands in a future turn.
## The parent keeps its own `context`: the child's prompt size never becomes the parent's.
def emit_child_usage(state: Session.State, child: String, usage: Protocol.Usage) -> Session.State
  sum = summed(state, usage, to_turn: state.turn.some?)
  counted = sum.counted.with(session: some(child), context: state.context)
  emitted = emit(state, Protocol.Event.Usage(counted))
  return emitted if emitted.counter == state.counter

  emitted.with(output: sum.output, usage: some(counted), cost: sum.cost, turn_cost: sum.turn_cost)
end

## The event is saved, sent to every subscriber and drawn in the session's display; a `turn_finished` counts the
## display with what it adds.
def emit(state: Session.State, given: Protocol.Event) -> Session.State
  id = state.counter + 1
  display = Store.shown_after(state.display, given, state.log)
  event = case given
    Protocol.Event.TurnFinished(finished) ->
      Protocol.Event.TurnFinished(finished.with(history_size: finished.history_size.map { |_| display.size }))
    _ -> given
  end

  logged = Store.Logged(id: id, event: event)
  case save(state, -> { saved_event(state, logged) })
    ok(_) ->
      live = broadcast(state, frame(Protocol.format_event_id(id), event))
      reserved = id
      if delta?(event)
        reserved = [state.reserved, id + RESERVE - 1].max.unwrap!
        if id <= state.reserved
          reserved = state.reserved
        end
      end

      seen(state, event)
      log = trim(state.log.push(logged), state)
      prune(state.with(counter: id, log: log, subscribers: live, broken: none, reserved: reserved, display: display))
    error(e) -> broke(state, e)
  end
end

## After a failed write, the next one starts on a new line.
def save(state: Session.State, write: Fn[Result[Void]]) -> Result[Void]
  if state.broken.some?
    try Store.reopen(state.setup.file)
  end

  write.call()
end

def broadcast(state: Session.State, text: String) -> List[Channel[Bytes]]
  state.subscribers.select { |out| out.send(text.bytes, 0).ok? or close(out) }
end

## A write failed: the clients are told without an id, which only a saved event gets, and the running turn stops.
def broke(state: Session.State, e: Error) -> Session.State
  message = "the session file cannot be written: #{e.message}"
  Logger.warning("session #{state.setup.id}: #{message}")
  failure = Protocol.Failure(kind: Protocol.KIND_SESSION_STORAGE, message: message)
  error_frame = unsaved(state, Protocol.Event.Error(failure))
  out = state.with(broken: some(message), subscribers: broadcast(state, error_frame))
  case out.turn
    some(turn) ->
      Task.cancel(turn.task)
      # The denials are not events: a write to a file that just failed would fail too. The turn ends, so none of its
      # approvals can be answered; after a restart the turn and its approvals end as when a restart cuts a turn.
      for waiting in out.pending
        _ = waiting.reply.send(Protocol.Decision.Deny, 0)
      end

      cancelled = Protocol.TurnFinished(
        turn_id: turn.id,
        stop_reason: Protocol.StopReason.Cancelled,
        history_size: some(out.display.size),
      )

      events = drop_events(out) + [Protocol.Event.TurnFinished(cancelled)]
      frames = [error_frame] + events.map { |event| unsaved(out, event) }
      lost = Session.Lost(to: out.counter, frames: frames)
      live = out.subscribers
      for each in frames.drop(1)
        live = broadcast(out.with(subscribers: live), each)
      end

      out.with(turn: none, pending: [], questions: [], queued: [], subscribers: live, lost: some(lost))
    none -> unsent(out)
  end
end

## The queue of a session whose file cannot be written goes: an `error` event without an id says so.
def unsent(state: Session.State) -> Session.State
  live = state.subscribers
  for event in drop_events(state)
    live = broadcast(state.with(subscribers: live), unsaved(state, event))
  end

  state.with(queued: [], subscribers: live)
end

## Tells the observers of something about the session that is no event of its stream (`session_renamed`,
## `session_archived`, `session_unarchived`).
def announce(state: Session.State, name: String, data: Map[String, JSON.Value]) -> Void
  observers = state.setup.observers + state.watchers
  return if not Extensions.wanted?(observers, name)

  setup = state.setup
  body = JSON.object(data.put("id", JSON.from(setup.id)))
  Extensions.publish(
    observers,
    Extensions.Seen(session: setup.id, root: setup.ctx.root, name: name, data: body, parent: setup.parent),
  )
end

private

# A call's usage added to the session's sums: the output, the cost and, when `to_turn`, the turn's cost; `counted` is
# the usage that goes out with them.
struct Summed
  output: Int
  cost: Optional[Float]
  turn_cost: Float
  counted: Protocol.Usage
end

def summed(state: Session.State, usage: Protocol.Usage, to_turn: Bool) -> Summed
  output = state.output + usage.output
  cost = state.cost
  turn_cost = state.turn_cost
  for call in option_list(usage.cost)
    cost = some(cost.unwrap_or(0.0) + call)
    if to_turn
      turn_cost = turn_cost + call
    end
  end

  window: Optional[Int] = none
  if state.window > 0
    window = some(state.window)
  end

  counted = usage.with(
    output: output,
    turn_cost: cost.map { |_| turn_cost },
    session_cost: cost,
    window: window,
    call_output: some(usage.output),
  )

  Summed(output: output, cost: cost, turn_cost: turn_cost, counted: counted)
end

# The observers that want the event get it as the clients do, without waiting.
def seen(state: Session.State, event: Protocol.Event) -> Void
  observers = state.setup.observers + state.watchers
  name = Protocol.event_name(event)
  return if not Extensions.wanted?(observers, name)

  data = JSON.parse(Protocol.encode_event(event)).unwrap_or(JSON.object({}))
  setup = state.setup
  Extensions.publish(
    observers,
    Extensions.Seen(session: setup.id, root: setup.ctx.root, name: name, data: data, parent: setup.parent),
  )
end

# The frames a failed write lost right after event `id`.
def lost_after(state: Session.State, id: Int) -> List[String]
  case state.lost
    some(lost) if lost.to == id -> lost.frames
    _ -> []
  end
end

# A delta is not saved; one past the saved or reserved ids reserves the next block.
def saved_event(state: Session.State, logged: Store.Logged) -> Result[Void]
  return Store.append_event(state.setup.file, logged) if not delta?(logged.event)
  return ok() if logged.id <= state.reserved

  Store.append_reserved(state.setup.file, logged.id + RESERVE - 1)
end

def delta?(event: Protocol.Event) -> Bool
  case event
    Protocol.Event.TextDelta(_), Protocol.Event.ThinkingDelta(_) -> true
    _ -> false
  end
end

def close(out: Channel[Bytes]) -> Bool
  out.close
  false
end

def trim(log: List[Store.Logged], state: Session.State) -> List[Store.Logged]
  keep_from = state.turn.map { |t| t.from_event_id }.unwrap_or(state.counter + 1)
  drop = 0
  while log.size - drop > state.setup.keep_events and log[drop].id <= keep_from
    drop = drop + 1
  end

  log.drop(drop)
end

def drop_events(state: Session.State) -> List[Protocol.Event]
  return [] if state.queued.empty?

  message = "#{state.queued.size} queued message(s) were not sent: the session file cannot be written"
  [Protocol.Event.Error(Protocol.Failure(kind: Protocol.KIND_QUEUE_DROPPED, message: message))]
end

# An event that could not be saved: the clients get it without an id, and the observers as any other.
def unsaved(state: Session.State, event: Protocol.Event) -> String
  seen(state, event)
  frame("", event)
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end
