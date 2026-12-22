## The events of `GET /api/event`: what Finn tells the observers of a session, as the OpenCode app's reducer reads
## them. A state machine per session: a `Seen` and the state in, the frames and the state out (it reads the clock
## only for the start of a message), so it is tested on recorded events and knows nothing of connections. The
## only events of child sessions are their creation and deletion, and those of their background jobs.

import Protocol from "pkg/protocol/protocol"
import Extensions from "../config/registry"
import Sessions from "../session/session"
import Form from "opencode_form"
import Permission from "opencode_permission"
import Translate from "opencode_sessions"
import Turn from "opencode_turn"
import Wire from "opencode_wire"

## The names the hub asks the sessions for.
NAMES = [
  "session_started",
  "session_ended",
  "session_renamed",
  "session_archived",
  "session_unarchived",
  "turn_started",
  "text_delta",
  "thinking_delta",
  "tool_started",
  "tool_finished",
  "message_queued",
  "message_delivered",
  "approval_requested",
  "approval_resolved",
  "question_asked",
  "question_resolved",
  "turn_finished",
  "usage",
  "error",
  "compaction_finished",
  "job_changed",
]

## What a session's translation remembers: the user message that the running turn's idle row hangs on (the last one
## the turn read, as the reads name it: the one that began it, then each that it delivered) and the error that the turn
## met. `anchor` is the message's id as the app knows it. `open` is the assistant message in progress, `told` the user
## messages the app was told are waiting or in (the ones a turn that failed leaves unread stay, for the turn that
## starts from them) with their text in `waits`, `delivered` those it was told are in, `sealed` the messages of the turn
## that a steered message ended, `turn` the running turn's id, `asked` the approvals that the app was told wait (the
## app's id of each, by the approval's), `forms` the questions that it was told wait (by the app's id of the form), and
## `model` and `provider` what the turn runs.
struct Track
  turn: String = ""
  anchor: Optional[String] = none
  failure: Optional[Protocol.Failure] = none
  model: String = ""
  provider: String = ""
  open: Optional[Turn.Open] = none
  told: List[String] = []
  waits: Map[String, String] = {}
  delivered: List[String] = []
  sealed: List[Turn.Open] = []
  asked: Map[String, String] = {}
  forms: Map[String, Protocol.QuestionAsked] = {}
end

struct Stepped
  track: Track
  frames: List[Turn.Frame]
end

## Whether the track holds nothing: a session with no turn, no error and no message that waits has no entry.
def idle?(track: Track) -> Bool
  asks = not (track.asked.empty? and track.forms.empty?)
  track.anchor.none? and track.failure.none? and track.told.empty? and not asks
end

## What a track keeps when events were lost: the turn it was in, no message or text of it, as the end of the turn that
## may have been lost would otherwise find them.
def lost(track: Track) -> Track
  Track(
    turn: track.turn,
    anchor: track.anchor,
    model: track.model,
    provider: track.provider,
    asked: track.asked,
    forms: track.forms,
  )
end

## The messages of the running turn as the stream has told them, in order, for a read in the middle of it: the ones a
## steered message ended and the one in progress, each after the user message it answers. `created_ms` is the time
## the reads give the messages that have none of their own.
def live_groups(track: Track, created_ms: Int) -> List[Translate.MessageGroup]
  groups: List[Translate.MessageGroup] = []
  for open in track.sealed
    groups = groups.push(live_group(open, true, created_ms))
  end

  for open in option_list(track.open)
    if open.begun
      groups = groups.push(live_group(open, false, created_ms))
    end
  end

  groups
end

## The user message `id` of the running turn, from the text that the stream told, for a read of a history that does
## not hold it yet.
def user_group(track: Track, id: String) -> Translate.MessageGroup
  # A message the stream told of during a turn, not yet in the history, was steered into that turn.
  item = Protocol.Message(
    role: Protocol.Role.User,
    text: track.waits.get(id).unwrap_or(""),
    id: some(id),
    queued: true,
  )

  Translate.MessageGroup(kind: "user", first_index: 0, items: [item], anchor: some(id))
end

## The user messages that the app was told wait for the turn to read them, with their text.
def waiting_texts(track: Track) -> List[List[String]]
  waiting(track).map { |id| [id, track.waits.get(id).unwrap_or("")] }
end

## What `seen` makes of the session's events.
def step(track: Track, seen: Extensions.Seen, version: String) -> Stepped
  oc_id = Translate.session_id(seen.session)
  return Stepped(track: track, frames: created(seen, oc_id, version)) if seen.name == "session_started"

  return Stepped(track: Track(), frames: deleted(seen, oc_id)) if seen.name == "session_ended"

  return Stepped(track: track, frames: job_changed(seen)) if seen.name == "job_changed"

  return Stepped(track: track, frames: []) if seen.parent.some?

  return Stepped(track: track, frames: renamed(seen, oc_id)) if seen.name == "session_renamed"

  return Stepped(track: track, frames: archived(seen, oc_id, "session.archived")) if seen.name == "session_archived"

  if seen.name == "session_unarchived"
    return Stepped(track: track, frames: archived(seen, oc_id, "session.unarchived"))
  end

  turn_step(track, seen, oc_id)
end

## The OpenCode id of the event of a frame as the reads name an idle row (`<message>.idle`), so that the row the app
## makes from an event is the one a read gives.
def idle_event_id(anchor: String) -> String = "evt_#{anchor.slice(4, anchor.length - 4)}.idle"

private

def created(seen: Extensions.Seen, oc_id: String, version: String) -> List[Turn.Frame]
  fresh = JSON.get(seen.data, "new").unwrap_or(JSON.from(false))
  return [] if not JSON.bool(fresh).unwrap_or(false)

  project = seen.project_root.unwrap_or(seen.root)
  parent = Wire.opt_string_field("parentID", seen.parent.map { |id| Translate.session_id(id) })
  slug = seen.session
  head = "{\"sessionID\":#{Wire.quoted(oc_id)},\"projectID\":#{Wire.quoted(Translate.project_id(project))}"
  where = "\"location\":{\"directory\":#{Wire.quoted(seen.root)}},\"subpath\":\"\""
  body = "#{head}#{parent},#{where},\"slug\":#{Wire.quoted(slug)},\"version\":#{Wire.quoted(version)}}"
  [Turn.Frame(type: "session.created", directory: project, data: body)]
end

def deleted(seen: Extensions.Seen, oc_id: String) -> List[Turn.Frame]
  reason = JSON.string(JSON.get(seen.data, "reason").unwrap_or(JSON.null())).unwrap_or("")
  return [] if reason != "deleted" and reason != "parent_ended"

  [Turn.Frame(type: "session.deleted", directory: "", data: "{\"sessionID\":#{Wire.quoted(oc_id)}}")]
end

def job_changed(seen: Extensions.Seen) -> List[Turn.Frame]
  case Sessions.JobEntry.codec.decode(seen.data)
    ok(job) ->
      shell = Translate.shell_info(job)
      type = "shell.exited"
      data = Wire.encode_shell_exited(shell)
      if shell.status == "running"
        type = "shell.created"
        data = "{\"info\":#{Wire.encode_shell(shell)}}"
      end

      updated = "{\"info\":#{Wire.encode_job(Translate.job_info(job))}}"
      [
        Turn.Frame(type: type, directory: seen.root, data: data),
        Turn.Frame(type: "experimental.job.updated", directory: seen.root, data: updated),
      ]

    error(_) -> []
  end
end

def renamed(seen: Extensions.Seen, oc_id: String) -> List[Turn.Frame]
  title = JSON.string(JSON.get(seen.data, "title").unwrap_or(JSON.null())).unwrap_or("")
  body = "{\"sessionID\":#{Wire.quoted(oc_id)},\"title\":#{Wire.quoted(title)}}"
  [Turn.Frame(type: "session.renamed", directory: seen.root, data: body)]
end

def archived(seen: Extensions.Seen, oc_id: String, type: String) -> List[Turn.Frame]
  [Turn.Frame(type: type, directory: seen.root, data: "{\"sessionID\":#{Wire.quoted(oc_id)}}")]
end

def turn_step(track: Track, seen: Extensions.Seen, oc_id: String) -> Stepped
  decoded = Protocol.decode_event(seen.name, JSON.encode(seen.data))
  return Stepped(track: track, frames: []) if not decoded.ok?

  place = Turn.Place(session: oc_id, directory: seen.root, model: track.model, provider: track.provider)
  case decoded.unwrap!
    Protocol.Event.TurnStarted(started) -> turn_started(track, started, oc_id, seen.root)
    Protocol.Event.TextDelta(piece) -> within(track, place, ->(open) { Turn.delta(place, open, "text", piece.text) })
    Protocol.Event.ThinkingDelta(piece) ->
      within(track, place, ->(open) { Turn.delta(place, open, "reasoning", piece.text) })
    Protocol.Event.ToolStarted(started) if started.session.none? ->
      within(track, place, ->(open) { Turn.tool_started(place, open, started) })
    Protocol.Event.ToolFinished(done) if done.session.none? -> told(track, place, done)
    Protocol.Event.MessageQueued(queued) -> queued_step(track, queued, oc_id, seen.root)
    Protocol.Event.MessageDelivered(delivered) -> delivered_step(track, place, delivered)
    Protocol.Event.ApprovalRequested(request) -> asked(track, oc_id, seen.root, request)
    Protocol.Event.ApprovalResolved(resolved) ->
      replied(track, oc_id, seen.root, resolved.approval_id, resolved.decision)
    Protocol.Event.QuestionAsked(request) ->
      form = Form.form_id(seen.session, request.question_id)
      data = "{\"form\":#{Form.encode_form(oc_id, seen.session, request)}}"
      Stepped(
        track: track.with(forms: track.forms.put(form, request)),
        frames: [Turn.Frame(type: "form.created", directory: seen.root, data: data)],
      )
    Protocol.Event.QuestionResolved(resolved) ->
      form_ended(track, oc_id, seen.root, Form.form_id(seen.session, resolved.question_id), resolved.answers)
    Protocol.Event.Error(failure) -> failed(track, oc_id, seen.root, failure)
    Protocol.Event.Usage(usage) -> Stepped(track: counted(track, usage), frames: usage_frames(oc_id, usage))
    Protocol.Event.CompactionFinished(done) ->
      Stepped(
        track: track,
        frames: [
          session_frame(
            "session.compaction.ended",
            oc_id,
            ",\"reason\":#{Wire.quoted(done.reason)},\"text\":#{Wire.quoted(done.text)}",
          ),
        ],
      )
    Protocol.Event.TurnFinished(finished) ->
      ended = closed(track, place, some(finished.stop_reason))
      kept = Track()
      if finished.stop_reason != Protocol.StopReason.Cancelled
        left = waiting(track)
        kept = Track(told: left, waits: track.waits.select { |id, _text| left.include?(id) })
      end

      cleared = track.asked.keys.map { |id| replied(track, oc_id, seen.root, id, Protocol.Decision.Deny).frames[0] }
      dropped = track.forms.keys.map { |id| form_ended(track, oc_id, seen.root, id, none).frames[0] }
      Stepped(track: kept, frames: ended.frames + cleared + dropped + finished_frames(track, oc_id, finished))
    _ -> Stepped(track: track, frames: [])
  end
end

def turn_started(before: Track, started: Protocol.TurnStarted, oc_id: String, root: String) -> Stepped
  anchor = started.message_id.map { |own| Translate.app_message_id(own) }
  moved = Track(
    turn: started.turn_id,
    anchor: anchor,
    model: started.model.unwrap_or(""),
    provider: started.provider.unwrap_or(""),
    told: before.told,
    waits: before.waits,
  )

  ids = started.messages.map { |message| Translate.app_message_id(message.id) }
  if started.messages.empty?
    ids = option_list(anchor)
  end

  frames: List[Turn.Frame] = []
  for at in (0...started.messages.size).to_a
    item = started.messages[at]
    waits = waiting_frames(moved, oc_id, root, ids[at], Protocol.shown_text(item.text, item.images))
    moved = waits.track
    frames = frames + waits.frames
  end

  frames = frames.push(session_frame("session.execution.started", oc_id, ""))
  for id in ids
    reads = reading_frames(moved, oc_id, root, id)
    moved = reads.track
    frames = frames + reads.frames
  end

  Stepped(track: moved, frames: frames)
end

# The app is told that a user message waits when it is not told yet (the app shows the answer with its question; a
# prompt that the app sent itself has the row already, which this one replaces), then that the turn read it.
def user_frames(track: Track, oc_id: String, root: String, id: String, text: String) -> Stepped
  waits = waiting_frames(track, oc_id, root, id, text)
  reads = reading_frames(waits.track, oc_id, root, id)
  Stepped(track: reads.track, frames: waits.frames + reads.frames)
end

def waiting_frames(track: Track, oc_id: String, root: String, id: String, text: String) -> Stepped
  return Stepped(track: track, frames: []) if track.told.include?(id) or track.delivered.include?(id)

  kept = track.with(told: track.told.push(id), waits: track.waits.put(id, text))
  Stepped(track: kept, frames: [enqueued_frame(oc_id, root, id, text)])
end

def reading_frames(track: Track, oc_id: String, root: String, id: String) -> Stepped
  return Stepped(track: track, frames: []) if track.delivered.include?(id)

  frames = [inbox_frame("session.inbox.delivered", oc_id, root, id, "")]
  Stepped(track: track.with(delivered: track.delivered.push(id)), frames: frames)
end

# The messages that the app was told wait and that no turn has read.
def waiting(track: Track) -> List[String] = track.told.select { |id| not track.delivered.include?(id) }

# A part of the message that is open, which a first output opens; the message starts with the first thing that
# is shown.
def within(track: Track, place: Turn.Place, change: Fn[Turn.Open, Turn.Step]) -> Stepped
  anchor = track.anchor
  return Stepped(track: track, frames: []) if anchor.none?

  stepped = change.call(track.open.unwrap_or(Turn.opened(anchor.unwrap!)))
  open = stepped.open
  frames = stepped.frames
  if not open.begun and not frames.empty?
    begun = Turn.begin(place, open)
    open = begun.open
    frames = begun.frames + frames
  end

  Stepped(track: track.with(open: some(open), failure: none), frames: frames)
end

def told(track: Track, place: Turn.Place, done: Protocol.ToolFinished) -> Stepped
  case track.open
    some(open) ->
      stepped = Turn.tool_finished(place, open, done)
      Stepped(track: track.with(open: some(stepped.open), failure: none), frames: stepped.frames)
    none -> Stepped(track: track, frames: [])
  end
end

# The open message ends. A turn that did not end as asked has a message even when it said nothing, as the history shows
# it with its stop; one that ended as asked has none when it showed nothing.
def closed(track: Track, place: Turn.Place, reason: Optional[Protocol.StopReason]) -> Stepped
  anchor = track.anchor
  return Stepped(track: track.with(open: none), frames: []) if anchor.none?

  open = track.open.unwrap_or(Turn.opened(anchor.unwrap!))
  frames: List[Turn.Frame] = []
  if not open.begun
    stopped = reason.map { |why| why != Protocol.StopReason.EndTurn }.unwrap_or(false)
    return Stepped(track: track.with(open: none), frames: []) if not stopped

    begun = Turn.begin(place, open)
    open = begun.open
    frames = begun.frames
  end

  sealed = track.sealed
  if reason.none?
    sealed = sealed.push(Turn.settled(place, open))
  end

  Stepped(
    track: track.with(open: none, sealed: sealed),
    frames: frames + Turn.close(place, open, reason, track.failure),
  )
end

# A message that waits for the turn to read it: a user's, not a wake of an extension or a child.
def queued_step(track: Track, queued: Protocol.MessageQueued, oc_id: String, root: String) -> Stepped
  return Stepped(track: track, frames: []) if queued.source.some? or queued.turn_id.empty?

  for own in option_list(queued.id)
    id = Translate.app_message_id(own)
    if not track.told.include?(id)
      shown = Protocol.shown_text(queued.text, queued.images)
      kept = track.with(told: track.told.push(id), waits: track.waits.put(id, shown))
      return Stepped(track: kept, frames: [enqueued_frame(oc_id, root, id, shown)])
    end
  end

  Stepped(track: track, frames: [])
end

# A message that the turn reads while it runs: the message before it is over.
def delivered_step(track: Track, place: Turn.Place, delivered: Protocol.MessageDelivered) -> Stepped
  ended = closed(track, place, none)
  frames = ended.frames
  moved = ended.track
  for own in option_list(delivered.id)
    id = Translate.app_message_id(own)
    said = Protocol.shown_text(delivered.text, delivered.images)
    read = user_frames(moved, place.session, place.directory, id, said)
    moved = read.track.with(anchor: some(id))
    frames = frames + read.frames
  end

  Stepped(track: moved, frames: frames)
end

# Messages that waited and were dropped (a stop, or a file that cannot be written) are told gone, so the app does not
# keep their rows. Any other error is the turn's, and ends it if the turn ends as failed.
def failed(track: Track, oc_id: String, root: String, failure: Protocol.Failure) -> Stepped
  return Stepped(track: track.with(failure: some(failure)), frames: []) if failure.kind != Protocol.KIND_QUEUE_DROPPED

  gone = waiting(track)
  frames = gone.map { |id| inbox_frame("session.inbox.cancelled", oc_id, root, id, "") }
  Stepped(track: track.with(told: track.told.select { |id| not gone.include?(id) }), frames: frames)
end

# A request that waits is told once; its answer is told whoever gave it (the app, a terminal, the timeout, a stop), and
# one that the turn ends with is told refused, so the app keeps no request that nothing waits for.
def asked(track: Track, oc_id: String, root: String, request: Protocol.ApprovalRequested) -> Stepped
  return Stepped(track: track, frames: []) if track.asked.key?(request.approval_id)

  frame = Turn.Frame(type: "permission.asked", directory: root, data: Permission.encode_request(oc_id, request))
  Stepped(
    track: track.with(asked: track.asked.put(request.approval_id, Permission.request_id(request))),
    frames: [frame],
  )
end

def replied(track: Track, oc_id: String, root: String, approval_id: String, decision: Protocol.Decision) -> Stepped
  case track.asked.get(approval_id)
    some(request) ->
      data = Permission.encode_replied(oc_id, request, decision)
      frame = Turn.Frame(type: "permission.replied", directory: root, data: data)
      Stepped(track: track.with(asked: track.asked.delete(approval_id)), frames: [frame])
    none -> Stepped(track: track, frames: [])
  end
end

# The end of a form that the track does not know (its start was lost) is told cancelled: a read may have shown it.
def form_ended(
  track: Track,
  oc_id: String,
  root: String,
  form: String,
  answers: Optional[List[List[String]]],
) -> Stepped
  questions: List[Protocol.Question] = []
  given: Optional[List[List[String]]] = none
  type = "form.cancelled"
  for request in option_list(track.forms.get(form))
    questions = request.questions
    given = answers
    if answers.some?
      type = "form.replied"
    end
  end

  frame = Turn.Frame(type: type, directory: root, data: Form.encode_ended(oc_id, form, questions, given))
  Stepped(track: track.with(forms: track.forms.delete(form)), frames: [frame])
end

def live_group(open: Turn.Open, over: Bool, created_ms: Int) -> Translate.MessageGroup
  parts = Turn.shown_parts(open, over, created_ms)
  finish: Optional[String] = none
  if over
    finish = some(Turn.finish_after(open))
  end

  Translate.MessageGroup(
    kind: "assistant",
    first_index: 0,
    items: [],
    completed: over,
    anchor: some(open.anchor),
    parts: some(parts),
    finish_name: finish,
  )
end

def enqueued_frame(oc_id: String, root: String, id: String, text: String) -> Turn.Frame
  item = "{\"type\":\"user\",\"payload\":{\"text\":#{Wire.quoted(text)}},\"delivery\":\"steer\"}"
  inbox_frame("session.inbox.enqueued", oc_id, root, id, ",\"item\":#{item}")
end

def inbox_frame(type: String, oc_id: String, root: String, id: String, more: String) -> Turn.Frame
  body = "{\"inboxID\":#{Wire.quoted(id)},\"sessionID\":#{Wire.quoted(oc_id)}#{more}}"
  Turn.Frame(type: type, directory: root, data: body)
end

# The calls of the model that the message's tokens and cost count; a call that said nothing has a message to count to.
def counted(track: Track, usage: Protocol.Usage) -> Track
  return track if usage.session.some?

  anchor = track.anchor
  return track if anchor.none?

  open = track.open.unwrap_or(Turn.opened(anchor.unwrap!))
  track.with(open: some(Turn.counted(open, usage)))
end

def session_frame(type: String, oc_id: String, more: String) -> Turn.Frame
  Turn.Frame(type: type, directory: "", data: "{\"sessionID\":#{Wire.quoted(oc_id)}#{more}}")
end

# The session's tokens and cost as the app keeps them: the last call's input and caches, the sum of the output.
# `reasoning` is 0 on purpose: OpenCode's `output` leaves the reasoning out, Finn's session `output` has it
# in, and Finn keeps no sum of the session's reasoning to take from it.
def usage_frames(oc_id: String, usage: Protocol.Usage) -> List[Turn.Frame]
  return [] if usage.session.some?

  tokens = "{\"input\":#{usage.input},\"output\":#{usage.output},\"reasoning\":0"
  tokens = "#{tokens},\"cache\":{\"read\":#{usage.cache_read},\"write\":#{usage.cache_write}}}"
  more = ",\"cost\":#{usage.session_cost.unwrap_or(0.0)},\"tokens\":#{tokens}"
  [session_frame("session.usage.updated", oc_id, more)]
end

def finished_frames(track: Track, oc_id: String, finished: Protocol.TurnFinished) -> List[Turn.Frame]
  id = ""
  for anchor in option_list(track.anchor)
    id = idle_event_id(anchor)
  end

  frame = session_frame("session.execution.succeeded", oc_id, "")
  case finished.stop_reason
    Protocol.StopReason.Cancelled ->
      frame = session_frame("session.execution.interrupted", oc_id, ",\"reason\":\"user\"")
    Protocol.StopReason.LoopGuard -> frame = failed_frame(track, oc_id, "the loop guard ended the turn")
    Protocol.StopReason.Other(name) if name == "error" -> frame = failed_frame(track, oc_id, "the turn failed")
    _ -> nil
  end

  [frame.with(id: id)]
end

def failed_frame(track: Track, oc_id: String, fallback: String) -> Turn.Frame
  session_frame("session.execution.failed", oc_id, ",\"error\":#{Translate.error_json(track.failure, fallback)}")
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
