## The events of `GET /api/event`: what Finn tells the observers of a session, as the OpenCode app's reducer reads
## them. A state machine per session, pure: a `Seen` and the state in, the frames and the state out, so it is tested on
## recorded events and knows nothing of connections. The sessions that a session started (a subagent's) tell nothing
## here: their work reaches the chat of the parent as the parent's own.

import Protocol from "pkg/protocol/protocol"
import Extensions from "../config/registry"
import Translate from "opencode_sessions"
import Wire from "opencode_wire"

## The names the hub asks the sessions for.
NAMES = [
  "session_started",
  "session_ended",
  "session_renamed",
  "turn_started",
  "message_delivered",
  "turn_finished",
  "usage",
  "error",
]

## What a session's translation remembers: the user message that the running turn's idle row hangs on (the last one
## the turn read, as the reads name it: the one that began it, then each that it delivered) and the error that the turn
## met. `anchor` is the message's id as the app knows it.
struct Track
  anchor: Optional[String] = none
  failure: Optional[Protocol.Failure] = none
end

## One event of the stream before its envelope: `id` is the event's own when the reads need it to be (the idle row of a
## turn), else "" and the hub makes one; `directory` is the event's `location`, "" for the events that OpenCode sends
## without one (the executions, the usage and a delete: the app reads none there); `data` is the JSON of its `data`.
struct Frame
  type: String
  id: String = ""
  directory: String
  data: String
end

struct Stepped
  track: Track
  frames: List[Frame]
end

## What `seen` makes of the session's events.
def step(track: Track, seen: Extensions.Seen, version: String) -> Stepped
  return Stepped(track: track, frames: []) if seen.parent.some?

  oc_id = Translate.session_id(seen.session)
  return Stepped(track: track, frames: created(seen, oc_id, version)) if seen.name == "session_started"

  return Stepped(track: Track(), frames: deleted(seen, oc_id)) if seen.name == "session_ended"

  return Stepped(track: track, frames: renamed(seen, oc_id)) if seen.name == "session_renamed"

  turn_step(track, seen, oc_id)
end

## The OpenCode id of the event of a frame as the reads name an idle row (`<message>.idle`), so that the row the app
## makes from an event is the one a read gives.
def idle_event_id(anchor: String) -> String = "evt_#{anchor.slice(4, anchor.length - 4)}.idle"

private

def created(seen: Extensions.Seen, oc_id: String, version: String) -> List[Frame]
  fresh = JSON.get(seen.data, "new").unwrap_or(JSON.from(false))
  return [] if not JSON.bool(fresh).unwrap_or(false)

  slug = seen.session
  head = "{\"sessionID\":#{Wire.quoted(oc_id)},\"projectID\":#{Wire.quoted(Translate.project_id(seen.root))}"
  where = "\"location\":{\"directory\":#{Wire.quoted(seen.root)}},\"subpath\":\"\""
  body = "#{head},#{where},\"slug\":#{Wire.quoted(slug)},\"version\":#{Wire.quoted(version)}}"
  [Frame(type: "session.created", directory: seen.root, data: body)]
end

def deleted(seen: Extensions.Seen, oc_id: String) -> List[Frame]
  reason = JSON.string(JSON.get(seen.data, "reason").unwrap_or(JSON.null())).unwrap_or("")
  return [] if reason != "deleted"

  [Frame(type: "session.deleted", directory: "", data: "{\"sessionID\":#{Wire.quoted(oc_id)}}")]
end

def renamed(seen: Extensions.Seen, oc_id: String) -> List[Frame]
  title = JSON.string(JSON.get(seen.data, "title").unwrap_or(JSON.null())).unwrap_or("")
  body = "{\"sessionID\":#{Wire.quoted(oc_id)},\"title\":#{Wire.quoted(title)}}"
  [Frame(type: "session.renamed", directory: seen.root, data: body)]
end

def turn_step(track: Track, seen: Extensions.Seen, oc_id: String) -> Stepped
  decoded = Protocol.decode_event(seen.name, JSON.encode(seen.data))
  return Stepped(track: track, frames: []) if not decoded.ok?

  case decoded.unwrap!
    Protocol.Event.TurnStarted(started) ->
      begun = Track(anchor: started.message_id.map { |own| Translate.app_message_id(own) }, failure: none)
      Stepped(track: begun, frames: [session_frame("session.execution.started", oc_id, "")])

    Protocol.Event.MessageDelivered(delivered) ->
      anchor = track.anchor
      for own in option_list(delivered.id)
        anchor = some(Translate.app_message_id(own))
      end

      Stepped(track: track.with(anchor: anchor), frames: [])

    Protocol.Event.Error(failure) -> Stepped(track: track.with(failure: some(failure)), frames: [])
    Protocol.Event.Usage(usage) -> Stepped(track: track, frames: usage_frames(seen, oc_id, usage))
    Protocol.Event.TurnFinished(finished) ->
      Stepped(track: Track(), frames: finished_frames(track, seen, oc_id, finished))
    _ -> Stepped(track: track, frames: [])
  end
end

def session_frame(type: String, oc_id: String, more: String) -> Frame
  Frame(type: type, directory: "", data: "{\"sessionID\":#{Wire.quoted(oc_id)}#{more}}")
end

# The session's tokens and cost as the app keeps them: the last call's input and caches, the sum of the output.
# `reasoning` is 0 on purpose: OpenCode's `output` leaves the reasoning out, Finn's session `output` has it in,
# and Finn
# keeps no sum of the session's reasoning to take from it.
def usage_frames(seen: Extensions.Seen, oc_id: String, usage: Protocol.Usage) -> List[Frame]
  return [] if usage.session.some?

  tokens = "{\"input\":#{usage.input},\"output\":#{usage.output},\"reasoning\":0"
  tokens = "#{tokens},\"cache\":{\"read\":#{usage.cache_read},\"write\":#{usage.cache_write}}}"
  more = ",\"cost\":#{usage.session_cost.unwrap_or(0.0)},\"tokens\":#{tokens}"
  [session_frame("session.usage.updated", oc_id, more)]
end

def finished_frames(track: Track, seen: Extensions.Seen, oc_id: String, finished: Protocol.TurnFinished) -> List[Frame]
  id = ""
  for anchor in option_list(track.anchor)
    id = idle_event_id(anchor)
  end

  frame = session_frame("session.execution.succeeded", oc_id, "")
  case finished.stop_reason
    Protocol.StopReason.Cancelled ->
      frame = session_frame("session.execution.interrupted", oc_id, ",\"reason\":\"user\"")
    Protocol.StopReason.LoopGuard -> frame = failed_frame(track, seen, oc_id, "the loop guard ended the turn")
    Protocol.StopReason.Other(name) if name == "error" -> frame = failed_frame(track, seen, oc_id, "the turn failed")
    _ -> nil
  end

  [frame.with(id: id)]
end

def failed_frame(track: Track, seen: Extensions.Seen, oc_id: String, fallback: String) -> Frame
  kind = "unknown"
  message = fallback
  for failure in option_list(track.failure)
    kind = failure.kind
    message = failure.message
  end

  problem = "{\"type\":#{Wire.quoted(kind)},\"message\":#{Wire.quoted(message)}}"
  session_frame("session.execution.failed", oc_id, ",\"error\":#{problem}")
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
