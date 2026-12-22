## A session: an actor that owns the history, the events and the running turn. HTTP handlers and the turn's task send
## it messages; every subscriber gets the same events.
##
## The events are numbered from 1. The session keeps the last `keep_events` of them, and every event of the running
## turn however many, so a client that attaches from `turn_from_event_id` replays the whole turn. A `Last-Event-ID`
## outside what it keeps gets `resync`.
##
## Every event and message goes to the session's file before a client sees it, so a session started again from its
## file keeps its ids. Text and thinking deltas are the exception: they are not saved. The first delta after a saved
## event reserves a block of `RESERVE` ids in the file, so a restart that cuts a run of deltas starts after them.
## After a restart, a `Last-Event-ID` before a delta that was not saved gets `resync`. A turn that a restart cut ends
## then as `cancelled`. When a write fails, the event gets no id: the clients get an `error` without one, the running
## turn stops, and no turn starts until a write works again.

import Actor from "std/actor"
import Protocol from "pkg/protocol/protocol"
import Agent from "../agent/agent"
import Compaction from "../agent/compaction"
import Images from "../providers/images"
import Extensions from "../config/registry"
import Branch from "branch"
import Export from "export"
import Profiles from "../config/profiles"
import Questions from "questions"
import Session from "state"
import Store from "store"
import Stream from "stream"
import Tools from "../tools/tools"
import Turn from "turn"

export Session.Endpoint
export Session.Setup
export Session.Reopened
export Session.Reloaded
export Session.Msg
export Session.State
export Session.Load
export Session.Copying
export Session.Copied
export Session.Fold

## The command outputs that wait for the next message, and their size together.
MAX_SHELLS = 20
MAX_SHELL_BYTES = 1_048_576
## How long the stop of the server waits for a session to name its watchers: a stuck one must not use up the stop.
WATCHERS_MS = 500

## Starts a session; from what its file saved when there is one.
def start(setup: Session.Setup, saved: Optional[Store.Saved] = none) -> Actor.Ref[Session.State, Session.Msg]
  init = -> {
    case saved
      some(s) -> restore(setup, s)
      none -> Session.State(setup: setup, window: Session.window_of(setup))
    end
  }

  Actor.start(Actor.Behaviour(init: init, handle: &handle, terminate: some(&terminate)))
end

def snapshot(address: Address[Session.Msg]) -> Result[Protocol.Session]
  Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.Snapshot(reply) end
end

## Whether the session had a client, lost the last one past the disconnect grace, and no detached turn runs:
## the registry's sweep stops the session's subagent turns on it (and starting or sending to one is refused). With
## `child`, false also for a child that detached work started, whose turn the sweep leaves alone.
def beyond_grace(address: Address[Session.Msg], child: Optional[String] = none) -> Bool
  replied: Result[Bool] = Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.BeyondGrace(child, reply) end
  replied.unwrap_or(false)
end

## Notes that the running turn started or sent to the child `id`, reaching its `turn`: when the running turn is
## detached work, the disconnect rule leaves the child alone until its next answer wakes the session.
def detached_child(address: Address[Session.Msg], id: String, turn: String) -> Result[Void]
  noted: Result[Bool] = Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.DetachedChild(id, turn, reply) end
  _ = try noted
  ok()
end

## Forgets the deleted child `id`: detached work keeps it no longer. A cast, so a delete never waits on the parent.
def child_gone(address: Address[Session.Msg], id: String) -> Void
  _ = Actor.cast(address, Session.Msg.ChildGone(id), Session.CALL_MS)
end

def load(address: Address[Session.Msg]) -> Result[Session.Load]
  Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.Load(reply) end
end

## The event stream from after `last_event_id` (from now when none), as SSE bytes.
def subscribe(address: Address[Session.Msg], last_event_id: Optional[Int]) -> Result[Channel[Bytes]]
  Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.Subscribe(last_event_id, reply) end
end

## Starts a turn or queues the message into the running one; `session.busy` when it cannot. `detached` marks it as
## detached work, which the disconnect grace leaves alone.
def send(
  address: Address[Session.Msg],
  text: String,
  detached: Bool = false,
  id: Optional[String] = none,
  images: List[Images.Attached] = [],
) -> Result[Protocol.MessageAccepted]
  called(address) do |reply| Session.Msg.Send(text, images, detached, id, reply) end
end

## Queues the message into the running turn while it is `expected`, as `send` does; otherwise an empty `turn_id`,
## and then nothing was sent, so it never starts a turn.
def steer(address: Address[Session.Msg], text: String, expected: String) -> Result[Protocol.MessageAccepted]
  called(address) do |reply| Session.Msg.Steer(text, expected, reply) end
end

## Wakes the session with `text` from `source` (`child:ID` for a child's answer, `extension` otherwise): it starts a
## turn unless the stop window is open or the cap is reached, when it parks for the next user message.
def wake(address: Address[Session.Msg], text: String, source: String) -> Result[Protocol.MessageAccepted]
  called(address) do |reply| Session.Msg.Wake(text, source, reply) end
end

## Wakes the session with the answer `text` of the `turn` of its child `child`: a wake from `child:ID` that also lets a child kept by
## detached work go.
def child_answer(
  address: Address[Session.Msg],
  child: String,
  turn: String,
  text: String,
) -> Result[Protocol.MessageAccepted]
  called(address) do |reply| Session.Msg.ChildAnswer(child, turn, text, reply) end
end

## Gives the session's events of `names` to `handler` until the session stops; watching the same names again keeps the
## first handler.
def watch(address: Address[Session.Msg], names: List[String], handler: Fn[Extensions.Seen, Void]) -> Result[Void]
  watched: Result[Bool] = Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.Watch(names, handler, reply) end
  _ = try watched
  ok()
end

## Re-attaches a reopened child to its parent actor: the child's events, approvals and cost reach the same parent
## identity and authority again. A cast, never a call, so reaching a child never waits for it.
def adopted(address: Address[Session.Msg], parent: Address[Session.Msg]) -> Void
  _ = Actor.cast(address, Session.Msg.ParentAt(parent), Session.CALL_MS)
end

def answer(address: Address[Session.Msg], approval_id: String, decision: Protocol.Decision) -> Result[Void]
  called_void(address) do |reply| Session.Msg.Answer(approval_id, decision, reply) end
end

def answer_question(address: Address[Session.Msg], id: String, request: Protocol.AnswerQuestion) -> Result[Void]
  called_void(address) do |reply| Session.Msg.AnswerQuestion(id, request, reply) end
end

## Ends the session when no turn runs; `session.busy` while one does.
def end_session(address: Address[Session.Msg]) -> Result[Void]
  called_void(address) do |reply| Session.Msg.Close(reply) end
end

## Changes the model or the thinking level from the next turn on, and keeps them in the session's file.
def update(address: Address[Session.Msg], change: Protocol.UpdateSession) -> Result[Void]
  called_void(address) do |reply| Session.Msg.Update(change, reply) end
end

## Reads the session's system prompt (`AGENTS.md` and the skills), extensions and approval again. A turn that runs keeps
## what it started with: the next one uses them.
def reload(address: Address[Session.Msg]) -> Result[Session.Reloaded]
  called(address) do |reply| Session.Msg.Reload(reply) end
end

## `setup` on `endpoint`, with its default model.
def switched(setup: Session.Setup, endpoint: Session.Endpoint) -> Session.Setup
  setup.with(
    provider_name: endpoint.name,
    refused: "",
    api: endpoint.api,
    model: endpoint.model,
    provider: endpoint.provider,
    extra: endpoint.extra,
    cache: endpoint.cache,
    headers: endpoint.headers,
    refresh: endpoint.refresh,
    props_url: endpoint.props_url,
    api_key: endpoint.api_key,
    compact_model: endpoint.compact_model,
    catalog_provider: endpoint.catalog_provider,
    image_models: endpoint.image_models,
  )
end

## `setup` with the profile `name` of `loaded`: its tools, the text after the system prompt and what clients see of it.
## A profile that does not load shows no tool and refuses turns, also after a provider switch. A child's ceiling and
## hidden subagent tools are always enforced, so a profile change or reload never widens a child's tools.
def applied(setup: Session.Setup, loaded: Profiles.Loaded, name: String) -> Session.Setup
  out = case Profiles.find(loaded, name)
    ok(found) ->
      seen = Protocol.Profile(
        name: found.name,
        source: found.source,
        description: found.description,
        warnings: Profiles.warnings_of(loaded, found, Profiles.known_tools()),
      )

      setup.with(
        system: Profiles.system(setup.base_system, found),
        shows: some(->(tool: String) { Profiles.exposes?(found, tool) }),
        profile: some(seen),
        profile_refused: "",
      )
    error(e) ->
      setup.with(
        system: setup.base_system,
        shows: some(->(_tool: String) { false }),
        profile: some(Protocol.Profile(name: name, source: "", warnings: [e.message])),
        profile_refused: e.message,
      )
  end

  for cap in option_list(out.ceiling)
    out = out.with(shows: narrowed(out.shows, ceiling_shows(loaded, cap)))
  end

  if out.parent.some? or out.parent_at.some?
    out = out.with(shows: without_agents(out.shows))
  end

  out
end

## Folds the history into a summary now, as a turn past the limit would; false when there is nothing to fold.
## `session.busy` while a turn or another compaction runs. The summary is asked outside the session, which only
## refuses new turns meanwhile.
def compact_now(address: Address[Session.Msg]) -> Result[Bool]
  fold = try called(address) do |reply| Session.Msg.Fold(reply) end
  summary: Result[Optional[Compaction.Compaction]] = ok(none)
  for span in option_list(fold.span)
    renewal = Agent.summarized(fold.own, fold.holder, fold.history, span)
    for provider in option_list(renewal.fresh)
      _ = Actor.cast(address, Session.Msg.Renewed(fold.provider_name, provider), Session.CALL_MS)
    end

    summary = case renewal.result
      ok(compaction) -> ok(some(compaction))
      error(e) -> error("the history was not compacted: #{e.message}", kind: Compaction.KIND_FAILED, cause: e)
    end
  end

  nothing: Optional[Compaction.Compaction] = none
  found = summary.unwrap_or(nothing)
  done: Result[Result[Void]] = Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.Folded(found, reply) end
  _ = try summary
  try try done
  ok(found.some?)
end

## Runs a command in the session folder as the `bash` tool would, after the approval rules: `shell.denied` when a deny
## rule refuses it (the user typed it, so a rule that asks does not ask), `session.busy` while a turn, a compaction or
## another command runs. Its output comes in `shell_finished`.
def shell(address: Address[Session.Msg], request: Protocol.RunShell) -> Result[Protocol.ShellAccepted]
  called(address) do |reply| Session.Msg.Shell(request, reply) end
end

## Stops the running turn or command, with `turn_id` only that turn while it runs; whether one ran.
def stop(address: Address[Session.Msg], turn_id: Optional[String]) -> Result[Bool]
  Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.Stop(turn_id, reply) end
end

## The observers that watch the session (`Watch`): closing the session never waits for them, since a handler may be
## the one that deletes it, so the stop of the server asks for them and waits after the actor is gone.
def watchers(address: Address[Session.Msg]) -> Result[List[Extensions.Observer]]
  Actor.call(address, WATCHERS_MS) do |reply| Session.Msg.Watchers(reply) end
end

## The folder of the session and what its rules hide, for reads outside the actor.
def place(address: Address[Session.Msg]) -> Result[Session.Place]
  Actor.call(address, Session.CALL_MS) do |reply| Session.Msg.Place(reply) end
end

## The user messages of every branch of the session.
def tree(address: Address[Session.Msg]) -> Result[Protocol.SessionTree]
  called(address) do |reply| Session.Msg.Tree(reply) end
end

## The branch the session is on, for a file.
def exported(address: Address[Session.Msg]) -> Result[Protocol.SessionExport]
  called(address) do |reply| Session.Msg.Exported(reply) end
end

## Goes on from `entry` of the tree; `session.busy` while a turn or a compaction runs. The clients get `resync`.
def branch(address: Address[Session.Msg], entry: Int) -> Result[Protocol.Branched]
  called(address) do |reply| Session.Msg.Branch(entry, reply) end
end

## Writes a new session file with the history up to `entry` (as `branch`), all of it when none; `session.busy` while a
## turn or a compaction runs.
def copy(address: Address[Session.Msg], entry: Optional[Int], to: Session.Copying) -> Result[Session.Copied]
  called(address) do |reply| Session.Msg.Copy(entry, to, reply) end
end

private

# A turn that a restart cut, with its approvals and questions still waiting.
struct Cut
  turn_id: String
  approvals: List[String]
  questions: List[String] = []
end

# A stop for a turn that is no longer the running one stops nothing.
def stops?(state: Session.State, turn_id: Optional[String]) -> Bool
  turn_id.none? or state.turn.map { |turn| turn.id } == turn_id
end

## Calls the session with the message `make` builds of its reply, whose answer is itself a `Result`: the call
## error and the answer error both come back.
def called[T](address: Address[Session.Msg], make: Fn[Actor.Reply[Result[T]], Session.Msg]) -> Result[T]
  sent: Result[Result[T]] = Actor.call(address, Session.CALL_MS) do |reply| make.call(reply) end
  ok(try try sent)
end

## `called` for a message whose answer says only whether it worked.
def called_void(address: Address[Session.Msg], make: Fn[Actor.Reply[Result[Void]], Session.Msg]) -> Result[Void]
  try called(address, make)
  ok()
end

def handle(state: Session.State, msg: Session.Msg) -> Actor.Step[Session.State]
  case msg
    Session.Msg.Snapshot(reply) ->
      Actor.reply(reply, session(state))
      Actor.continue(state)
    Session.Msg.Load(reply) ->
      running = state.turn.some? or state.shell.some?
      load = Session.Load(
        running: running,
        asking: running and not (state.pending.empty? and state.questions.empty?),
        turn_ms: state.turn.map { |turn| Time.monotonic_ms - turn.started_ms },
      )

      Actor.reply(reply, load)
      Actor.continue(state)
    Session.Msg.Subscribe(last, reply) -> Actor.continue(Stream.attach(state, last, reply))
    Session.Msg.Send(text, images, detached, id, reply) ->
      Actor.continue(Turn.start_turn(state, text, some(reply), detached: detached, user_id: id, images: images))
    Session.Msg.Steer(_, expected, reply) if state.turn.map { |turn| turn.id } != some(expected) ->
      Actor.reply(reply, ok(Protocol.MessageAccepted(turn_id: "")))
      Actor.continue(state)
    Session.Msg.Steer(text, _, reply) -> Actor.continue(Turn.start_turn(state, text, some(reply)))
    Session.Msg.Wake(text, source, reply) -> Actor.continue(Turn.wake(state, text, source, reply))
    Session.Msg.ChildAnswer(child, turn, text, reply) ->
      Actor.continue(Turn.wake(state, text, "child:#{child}", reply, answered: some(turn)))
    Session.Msg.Watch(names, handler, reply) ->
      Actor.reply(reply, true)
      watchers = state.watchers
      if not watchers.any? { |watcher| watcher.names == names }
        watcher = Extensions.watcher(names, handler)
        watchers = watchers.push(watcher)
        # A turn that already runs when this watches `turn_started` gets that event now, to this watcher
        # alone: its real start went by before the watch, and per-turn work armed from it (the subagent
        # timeout) would otherwise never arm for this turn.
        if names.include?("turn_started")
          for running in option_list(state.turn)
            Extensions.publish([watcher], started_seen(state, running))
          end
        end
      end

      Actor.continue(state.with(watchers: watchers))
    Session.Msg.Answer(approval_id, decision, reply) ->
      Actor.continue(Turn.answer_approval(state, approval_id, decision, reply))
    Session.Msg.AnswerQuestion(id, request, reply) ->
      outcome = Questions.answered(state, id, request, reply)
      return Actor.continue(Turn.stop_turn(outcome.state.with(stop_window: true))) if outcome.stops

      Actor.continue(outcome.state)
    Session.Msg.ParentAt(parent) -> Actor.continue(state.with(setup: state.setup.with(parent_at: some(parent))))
    Session.Msg.Close(reply) ->
      if state.turn.some? or state.shell.some?
        Actor.reply(reply, error(Session.busy_reason(state), kind: Protocol.KIND_SESSION_BUSY))
        return Actor.continue(state)
      end

      Actor.reply(reply, ok())
      Actor.done(state)
    Session.Msg.Stop(turn_id, reply) if not stops?(state, turn_id) ->
      Actor.reply(reply, false)
      Actor.continue(state)
    Session.Msg.Watchers(reply) ->
      Actor.reply(reply, state.watchers)
      Actor.continue(state)
    Session.Msg.Place(reply) ->
      Actor.reply(reply, Session.Place(root: state.setup.ctx.root, hidden: state.setup.ctx.hidden))
      Actor.continue(state)
    Session.Msg.Stop(_, reply) ->
      ran = state.turn.some? or state.shell.some?
      Actor.reply(reply, ran)
      # The stop window opens only when the stop ended something: an idle stop leaves it as it was, so the
      # next wake still starts a turn. Wakes park until the next user message, so none restarts a stopped turn.
      Actor.continue(stop_shell(Turn.stop_turn(state.with(stop_window: state.stop_window or ran))))
    Session.Msg.Emit(turn_id, event) -> Actor.continue(Turn.emit_turn(state, turn_id, event))
    Session.Msg.ChildEmit(child, event) -> Actor.continue(Turn.child_emit(state, child, event))
    Session.Msg.AllowsChild(tool, target, reply) ->
      allowed = (
        state.setup
          .approver
          .map { |a| a.allows_child.map { |check| check.call(tool, target) }.unwrap_or(false) }
          .unwrap_or(false)
      )

      Actor.reply(reply, allowed)
      Actor.continue(state)
    Session.Msg.AloneSince(reply) ->
      pruned = Stream.prune(state)
      Actor.reply(reply, pruned.alone_since)
      Actor.continue(pruned)
    Session.Msg.BeyondGrace(child, reply) ->
      pruned = Stream.prune(state)
      Actor.reply(reply, Stream.beyond_grace(pruned, child))
      Actor.continue(pruned)
    Session.Msg.DetachedChild(id, turn, reply) ->
      Actor.reply(reply, true)
      Actor.continue(Turn.detached_child(state, id, turn))
    Session.Msg.ChildGone(id) ->
      Actor.continue(state.with(detached_children: state.detached_children.select { |kept| kept != id }))
    Session.Msg.Ask(turn_id, call, reply) ->
      Actor.continue(if_current(state, turn_id, ->(s) { Turn.ask(s, call, reply) }))
    Session.Msg.AskUser(turn_id, call_id, questions, reply) ->
      Actor.continue(if_current(state, turn_id, ->(s) { Questions.ask(s, call_id, questions, reply) }))
    Session.Msg.Expire(turn_id) -> Actor.continue(if_current(state, turn_id, ->(s) { Turn.expire(s) }))
    Session.Msg.Take(turn_id, after, reply) -> Actor.continue(Turn.take(state, turn_id, after, reply))
    Session.Msg.Commit(turn_id, history, marks, read) ->
      Actor.continue(if_current(state, turn_id, ->(s) { Turn.commit(s, history, marks, read) }))
    Session.Msg.Compacted(turn_id, compaction) ->
      Actor.continue(if_current(state, turn_id, ->(s) { Turn.compact(s, compaction, Protocol.COMPACTION_AUTO) }))
    Session.Msg.Window(model, window) ->
      # A turn that began before a change of model tells the window of its own.
      return Actor.continue(state) if model != Session.model_key(state.setup)

      Actor.continue(state.with(window: window))
    Session.Msg.Stripped(turn_id) -> Actor.continue(if_current(state, turn_id, ->(s) { Turn.stripped(s) }))
    Session.Msg.Renewed(name, provider) ->
      return Actor.continue(state) if name != state.setup.provider_name

      Actor.continue(state.with(setup: state.setup.with(provider: provider)))
    Session.Msg.Finished(turn_id, reason, limit) ->
      Actor.continue(if_current(state, turn_id, ->(s) { Turn.finish(s, reason, limit) }))
    Session.Msg.Update(change, reply) -> Actor.continue(update_setup(state, change, reply))
    Session.Msg.Reload(reply) -> Actor.continue(reload_setup(state, reply))
    Session.Msg.Fold(reply) -> Actor.continue(Turn.start_fold(state, reply))
    Session.Msg.Folded(found, reply) -> Actor.continue(Turn.end_fold(state, found, reply))
    Session.Msg.Exported(reply) ->
      Actor.reply(reply, Export.of(state.setup.file))
      Actor.continue(state)
    Session.Msg.Tree(reply) ->
      case Branch.indexed(state)
        ok(known) ->
          Actor.reply(reply, ok(Store.tree(known.entries.unwrap!)))
          Actor.continue(known)
        error(e) ->
          Actor.reply(reply, error(e))
          Actor.continue(state)
      end

    Session.Msg.Branch(entry, reply) -> Actor.continue(Branch.branch_to(state, entry, reply))
    Session.Msg.Copy(entry, to, reply) ->
      Actor.reply(reply, Branch.copied(state, entry, to))
      Actor.continue(state)
    Session.Msg.Shell(request, reply) -> Actor.continue(run_shell(state, request, reply))
    Session.Msg.ShellDone(id, output, duration_ms) -> Actor.continue(shell_done(state, id, output, duration_ms))
    Session.Msg.ShellDown(id, down) -> Actor.continue(shell_down(state, id, down))
  end
end

# The `turn_started` a watcher that registers while a turn already runs is given at once: the real one went
# by before it watched, and a handler that arms per-turn work (the subagent timeout) must not miss the turn
# for that. It carries the turn's id, model and provider; what the turn started from is gone.
def started_seen(state: Session.State, running: Session.Running) -> Extensions.Seen
  setup = running.setup.unwrap_or(state.setup)
  begun = Protocol.TurnStarted(turn_id: running.id, model: some(setup.model), provider: some(Turn.provider_of(setup)))
  data = JSON.parse(Protocol.encode_event(Protocol.Event.TurnStarted(begun))).unwrap_or(JSON.object({}))
  Extensions.Seen(
    session: state.setup.id,
    root: state.setup.ctx.root,
    name: "turn_started",
    data: data,
    parent: state.setup.parent,
  )
end

def terminate(state: Session.State) -> Void
  ended = Extensions.Seen(
    session: state.setup.id,
    root: state.setup.ctx.root,
    name: "session_ended",
    data: JSON.object({"id": JSON.from(state.setup.id), "reason": JSON.from("stopping")}),
    parent: state.setup.parent,
  )

  Extensions.publish(state.watchers, ended)
  Extensions.close_observers(state.watchers)
  for turn in option_list(state.turn)
    Task.cancel(turn.task)
  end

  for run in option_list(state.shell)
    Task.cancel(run.task)
  end

  for out in state.subscribers
    out.close
  end
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

# The tools `name` shows the model: none shown when it does not load.
def ceiling_shows(loaded: Profiles.Loaded, name: String) -> Fn[String, Bool]
  case Profiles.find(loaded, name)
    ok(found) -> ->(tool: String) { Profiles.exposes?(found, tool) }
    error(_) -> ->(_tool: String) { false }
  end
end

# The tools both `shows` and `ceiling` show: a child is never wider than its parent, and it never shows the
# subagent tools, which cannot start a grandchild.
def narrowed(shows: Optional[Fn[String, Bool]], ceiling: Fn[String, Bool]) -> Optional[Fn[String, Bool]]
  case shows
    some(own) -> some(->(tool: String) { own.call(tool) and ceiling.call(tool) and without_agent?(tool) })
    none -> some(->(tool: String) { ceiling.call(tool) and without_agent?(tool) })
  end
end

# A child never shows the subagent tools, even with no ceiling to narrow it.
def without_agents(shows: Optional[Fn[String, Bool]]) -> Optional[Fn[String, Bool]]
  case shows
    some(own) -> some(->(tool: String) { own.call(tool) and without_agent?(tool) })
    none -> some(->(tool: String) { without_agent?(tool) })
  end
end

def without_agent?(tool: String) -> Bool
  return false if tool == "agent" or tool == "agent_send" or tool == "agent_stop"
  return false if tool == "agent_list" or tool == "agent_delete"

  true
end

# A message of a turn that was stopped is dropped.
def if_current(state: Session.State, turn_id: String, change: Fn[Session.State, Session.State]) -> Session.State
  case state.turn
    some(turn) if turn.id == turn_id -> change.call(state)
    _ -> state
  end
end

def session(state: Session.State) -> Protocol.Session
  Protocol.Session(
    id: state.setup.id,
    parent: state.setup.parent,
    cwd: state.setup.cwd,
    model: state.setup.model,
    last_event_id: state.counter,
    turn_id: state.turn.map { |t| t.id },
    turn_from_event_id: state.turn.map { |t| t.from_event_id },
    pending_approvals: state.pending.map { |w| w.request },
    history: state.turn.map { |t| state.display.take(t.shown) }.unwrap_or(state.display),
    accept_edits: state.setup.approver.map { |a| a.accept_edits }.unwrap_or(false),
    confine: state.setup.ctx.confine,
    cost: state.cost,
    effort: state.setup.effort,
    provider: state.setup.provider_name,
    api: state.setup.api,
    shell_id: state.shell.map { |run| run.id },
    usage: state.usage,
    todos: state.todos,
    profile: state.setup.profile,
    title: state.title,
    archived_ms: state.archived_ms,
    pending_questions: state.questions.map { |waiting| waiting.request },
  )
end

def update_setup(
  state: Session.State,
  change: Protocol.UpdateSession,
  reply: Actor.Reply[Result[Void]],
) -> Session.State
  # Everything is checked before anything is written, so a refused change applies none of its fields.
  for title in option_list(change.title)
    for problem in option_list(Protocol.title_problem(title))
      Actor.reply(reply, error(problem, kind: Protocol.KIND_INVALID))
      return state
    end
  end

  setup = state.setup
  if changes_setup?(change)
    case prepared(state, change)
      ok(next) -> setup = next
      error(e) ->
        Actor.reply(reply, error(e.message, kind: e.kind))
        return state
    end
  end

  saved = state
  if changes_setup?(change)
    case Stream.save(state, -> { Store.append_settings(state.setup.file, Session.choice(setup)) })
      ok(_) -> saved = Session.with_setup(state, setup).with(broken: none)
      error(e) -> return write_failed(state, reply, e.message)
    end
  end

  for title in option_list(change.title)
    text = title.strip
    case Stream.save(saved, -> { Store.append_title(state.setup.file, text) })
      ok(_) ->
        saved = saved.with(title: some(text), broken: none)
        Stream.announce(saved, "session_renamed", {"title": JSON.from(text)})
      error(e) -> return write_failed(saved, reply, e.message)
    end
  end

  for wanted in option_list(change.archived)
    next if wanted == saved.archived_ms.some?

    at: Optional[Int] = none
    name = "session_unarchived"
    if wanted
      at = some(Time.now_ms)
      name = "session_archived"
    end

    case Stream.save(saved, -> { Store.append_archived(state.setup.file, at) })
      ok(_) ->
        saved = saved.with(archived_ms: at, broken: none)
        Stream.announce(saved, name, {})
      error(e) -> return write_failed(saved, reply, e.message)
    end
  end

  Actor.reply(reply, ok())
  saved
end

def write_failed(state: Session.State, reply: Actor.Reply[Result[Void]], message: String) -> Session.State
  Actor.reply(reply, error("the session file cannot be written: #{message}", kind: Protocol.KIND_SESSION_STORAGE))
  state.with(broken: some(message))
end

def changes_setup?(change: Protocol.UpdateSession) -> Bool
  others = [change.provider.some?, change.model.some?, change.effort.some?]
  others = others + [change.accept_edits.some?, change.confine.some?, change.profile.some?]
  others.any? { |set| set }
end

# The setup that `change` makes, or why it cannot.
def prepared(state: Session.State, change: Protocol.UpdateSession) -> Result[Session.Setup]
  asking = state.setup.approver.map { |a| a.asking }.unwrap_or(false)
  if change.accept_edits.some? and not asking
    return error("accept_edits needs the approvals on (FINN_APPROVALS=1)", kind: Protocol.KIND_INVALID)
  end

  if change.profile.some? and Session.busy?(state)
    busy = "#{Session.busy_reason(state)}: change the profile after it"
    return error(busy, kind: Protocol.KIND_SESSION_BUSY)
  end

  setup = state.setup
  for name in option_list(change.profile)
    case profiled(setup, name)
      ok(found) -> setup = found
      error(e) -> return error(e.message, kind: Protocol.KIND_INVALID)
    end
  end

  for name in option_list(change.provider)
    case resolve_endpoint(setup, name)
      ok(endpoint) -> setup = switched(setup, endpoint)
      error(e) -> return error(e.message, kind: Protocol.KIND_INVALID)
    end
  end

  setup = setup.with(model: change.model.unwrap_or(setup.model))
  if change.model.some? or change.provider.some?
    case Turn.route(setup)
      error(e) -> return error(e.message, kind: Protocol.KIND_INVALID)
      ok(_) -> nil
    end
  end

  for on in option_list(change.accept_edits)
    setup = setup.with(approver: setup.approver.map { |a| a.with_accept_edits.call(on) })
  end

  for on in option_list(change.confine)
    setup = setup.with(ctx: setup.ctx.with(confine: on))
  end

  case change.effort
    some(level) if level == Protocol.EFFORT_DEFAULT -> setup = setup.with(effort: none)
    some(level) -> setup = setup.with(effort: some(level))
    none -> nil
  end

  ok(setup)
end

# The setup with what a reload read again; the accept-edits mode stays, the answers of "allow" do not. A session that
# cannot read it again keeps its setup and says why.
def reload_setup(state: Session.State, reply: Actor.Reply[Result[Session.Reloaded]]) -> Session.State
  setup = state.setup
  for read in option_list(setup.reopen)
    case read.call()
      error(e) ->
        Actor.reply(reply, error(e.message, kind: e.kind))
        return state
      ok(fresh) ->
        warnings = fresh.warnings
        prompt_pending = state.prompt_pending
        if prompt_pending or some(fresh.prompt) != setup.prompt
          case Store.save_prompt(setup.file, fresh.prompt)
            error(e) ->
              warnings = warnings.push("could not save the session prompt: #{e.message}")
              prompt_pending = true
            ok(_) -> prompt_pending = false
          end
        end

        approver = fresh.approver
        for old in option_list(setup.approver)
          approver = fresh.approver.map { |a| a.with_accept_edits.call(old.accept_edits) }
        end

        ctx = setup.ctx.with(read_roots: Extensions.read_roots(fresh.builtins), hidden: approver.map { |a| a.hidden })
        next = setup.with(
          system: fresh.system,
          base_system: fresh.system,
          prompt: some(fresh.prompt),
          builtins: fresh.builtins,
          approver: approver,
          ctx: ctx,
          skills: fresh.skills,
        )

        for profile in option_list(setup.profile)
          loaded = setup.profiles.map { |load| load.call() }.unwrap_or(Profiles.Loaded(profiles: Profiles.builtins()))
          next = applied(next, loaded, profile.name)
        end

        Actor.reply(
          reply,
          ok(
            Session.Reloaded(
              added: fresh.skills.select { |name| not setup.skills.include?(name) },
              removed: setup.skills.select { |name| not fresh.skills.include?(name) },
              warnings: warnings,
            ),
          ),
        )

        return state.with(setup: next, prompt_pending: prompt_pending)
    end
  end

  Actor.reply(reply, ok(Session.Reloaded()))
  state
end

# `setup` with the profile `name`, and its model and thinking level when it sets them: `PROVIDER/NAME` moves to that
# provider when the session can, else the whole text is the model. A project's profile never moves the session to
# another provider: its model is a name on the session's.
def profiled(setup: Session.Setup, name: String) -> Result[Session.Setup]
  loaded = setup.profiles.map { |read| read.call() }.unwrap_or(Profiles.Loaded(profiles: Profiles.builtins()))
  found = try Profiles.find(loaded, name)
  done = applied(setup, loaded, name)
  if not found.model.empty?
    done = done.with(model: found.model)
    at_provider = found.model.index_of("/")
    if found.source == Profiles.PROJECT
      at_provider = none
    end

    for at in option_list(at_provider)
      case resolve_endpoint(done, found.model.slice(0, at))
        ok(endpoint) ->
          done = switched(done, endpoint).with(model: found.model.slice(at + 1, found.model.length - at - 1))
        error(_) -> nil
      end
    end
  end

  return ok(done) if found.thinking.empty?
  return ok(done.with(effort: none)) if found.thinking == Protocol.EFFORT_DEFAULT

  ok(done.with(effort: some(found.thinking)))
end

def resolve_endpoint(setup: Session.Setup, name: String) -> Result[Session.Endpoint]
  case setup.endpoint
    some(endpoint) -> endpoint.call(name, setup.api)
    none -> error("this session cannot change its provider")
  end
end

def run_shell(
  state: Session.State,
  request: Protocol.RunShell,
  reply: Actor.Reply[Result[Protocol.ShellAccepted]],
) -> Session.State
  if Session.busy?(state)
    Actor.reply(reply, error(Session.busy_reason(state), kind: Protocol.KIND_SESSION_BUSY))
    return state
  end

  # The user can stop the command, so it may run as long as a `bash` call can.
  input = JSON.object({"command": JSON.from(request.command), "timeout_ms": JSON.from(Tools.MAX_BASH_TIMEOUT_MS)})
  verdict = Turn.gate(state.setup.approver).map { |g| g.call(state.setup.ctx, Tools.BASH, input) }
  if verdict == some(Tools.Verdict.Deny)
    Actor.reply(reply, error("a rule of the config denies this command", kind: Protocol.KIND_SHELL_DENIED))
    return state
  end

  id = "shell-#{OpenSSL.Random.hex(4)}"
  inbox: Channel[Session.Msg] = Actor.inbox
  address = inbox.address
  ctx = state.setup.ctx
  started_ms = Time.monotonic_ms
  task = Task.spawn(
    -> {
      output = Tools.run(ctx, Tools.BASH, input)
      _ = Actor.cast(address, Session.Msg.ShellDone(id, output, Time.monotonic_ms - started_ms), Session.CALL_MS)
    },
  )

  Task.monitor(task, inbox) do |down| Session.Msg.ShellDown(id, down) end

  run = Session.ShellRun(
    id: id,
    command: request.command,
    context: request.context,
    task: task,
    started_ms: started_ms,
  )

  Actor.reply(reply, ok(Protocol.ShellAccepted(shell_id: id)))
  started = Protocol.ShellStarted(shell_id: id, command: request.command, context: request.context)
  Stream.emit(state.with(shell: some(run)), Protocol.Event.ShellStarted(started))
end

# The output goes to the model unless the command was stopped or the outputs waiting would pass the limits; the event
# says whether it does.
def shell_done(
  state: Session.State,
  id: String,
  output: Tools.Output,
  duration_ms: Int,
  stopped: Bool = false,
) -> Session.State
  case state.shell
    some(run) if run.id == id ->
      finished = Protocol.ShellFinished(
        shell_id: id,
        command: run.command,
        context: false,
        ok: not output.is_error,
        output: output.text,
        duration_ms: duration_ms,
      )

      text = Store.shell_context(finished)
      fits = state.shells.size < MAX_SHELLS and (state.shells + [text]).join("\n\n").bytesize <= MAX_SHELL_BYTES
      if run.context and not stopped and fits
        finished = finished.with(context: true)
      end

      if run.context and not stopped and not fits
        note = "[#{MAX_SHELLS} outputs or #{MAX_SHELL_BYTES} bytes already wait for the next message]"
        finished = finished.with(output: "#{output.text}\n#{note}")
      end

      done = Stream.emit(state.with(shell: none), Protocol.Event.ShellFinished(finished))
      return done if not finished.context or done.counter == state.counter

      done.with(shells: done.shells.push(text))
    _ -> state
  end
end

# A command whose task ended without its output (a crash, or an inbox too full for it) ends as failed.
def shell_down(state: Session.State, id: String, down: TaskDown) -> Session.State
  for run in option_list(state.shell)
    if run.id == id
      lost = Tools.Output(text: "the command ended without its output", is_error: true)
      return shell_done(state, id, lost, Time.monotonic_ms - run.started_ms, true)
    end
  end

  state
end

def stop_shell(state: Session.State) -> Session.State
  for run in option_list(state.shell)
    Task.cancel(run.task)
    stopped = Tools.Output(text: "stopped by the user", is_error: true)
    return shell_done(state, run.id, stopped, Time.monotonic_ms - run.started_ms, true)
  end

  state
end

def restore(setup: Session.Setup, saved: Store.Saved) -> Session.State
  events = saved.events
  changed = setup.with(model: saved.model.unwrap_or(setup.model))
  if saved.model.some?
    changed = changed.with(effort: saved.effort)
  end

  state = Session.State(
    setup: changed,
    counter: [saved.last_id, saved.reserved].max.unwrap!,
    reserved: [saved.last_id, saved.reserved].max.unwrap!,
    lost_below: lost_below(events),
    log: events.drop([events.size - setup.keep_events, 0].max.unwrap!),
    history: saved.history,
    marks: saved.marks,
    stripped: saved.stripped,
    display: saved.shown,
    title: saved.title,
    archived_ms: saved.archived_ms,
    shells: saved.shells,
    parked: (saved.parked + saved.pending).map { |p| Session.Parked(text: p.text, source: p.source) },
    job_receipts: Turn.job_receipts_of(saved.job_receipts, saved.parked.map { |p| p.source }),
    turns: saved.turns,
    approvals: saved.approvals,
    asked: saved.questions,
    resolved: resolved_ids(events),
    output: saved.usage.map { |u| u.output }.unwrap_or(0),
    context: Session.last_usage(events).context,
    usage: saved.usage,
    todos: Session.last_todos(events),
    cost: saved.usage.map { |u| u.session_cost }.unwrap_or(none),
    window: Session.window_of(changed),
  )

  # A user message after the last `turn_started` belongs to no turn of the events.
  turn_messages = state.history.size
  if saved.open_user
    turn_messages = turn_messages - 1
  end

  # The deltas of a cut turn after its last saved event are lost too, and so are the events of other branches after
  # the last of this one.
  cut_state = state
  on_branch = events.map { |logged| logged.id }.max.unwrap_or(0)
  if cut_turn(events).some? or saved.open_user or saved.last_id > on_branch
    cut_state = state.with(lost_below: state.counter)
  end

  ended_cut = case cut_turn(events)
    some(cut) -> end_cut_turn(cut_state, cut, turn_messages, saved.folded)
    none -> ended_shell(cut_state, events)
  end

  return ended_cut if not saved.open_user

  # The server stopped between the user message of a turn and its `turn_started`.
  turn_id = Turn.new_turn_id(ended_cut.turns)
  size = some(ended_cut.display.size)
  started = Stream.emit(
    ended_cut,
    Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: turn_id, history_size: size)),
  )

  end_cut_turn(started, Cut(turn_id: turn_id, approvals: []), started.history.size, none)
end

# A command that a restart cut ends as failed, its output not for the model, so the clients stop waiting for it.
def ended_shell(state: Session.State, events: List[Store.Logged]) -> Session.State
  cut: Optional[Protocol.ShellStarted] = none
  for logged in events
    case logged.event
      Protocol.Event.ShellStarted(started) -> cut = some(started)
      # A turn starts only once no command runs: one before it ended unseen (a file of an older server).
      Protocol.Event.ShellFinished(_), Protocol.Event.TurnStarted(_) -> cut = none
      _ -> nil
    end
  end

  for started in option_list(cut)
    finished = Protocol.ShellFinished(
      shell_id: started.shell_id,
      command: started.command,
      context: false,
      ok: false,
      output: "the server stopped while it ran",
      duration_ms: 0,
    )

    return Stream.emit(state, Protocol.Event.ShellFinished(finished))
  end

  state
end

# The last id that no saved event has, below the last saved one: a delta that was not saved.
def lost_below(events: List[Store.Logged]) -> Int
  lost = 0
  last = 0
  for logged in events
    if logged.id > last + 1
      lost = logged.id - 1
    end

    last = logged.id
  end

  lost
end

def resolved_ids(events: List[Store.Logged]) -> List[String]
  ids: List[String] = []
  for logged in events
    case logged.event
      Protocol.Event.ApprovalResolved(resolved) -> ids = ids.push(resolved.approval_id)
      _ -> nil
    end
  end

  ids
end

def cut_turn(events: List[Store.Logged]) -> Optional[Cut]
  cut: Optional[Cut] = none
  for logged in events
    case logged.event
      Protocol.Event.TurnStarted(started) -> cut = some(Cut(turn_id: started.turn_id, approvals: []))
      Protocol.Event.TurnFinished(_) -> cut = none
      Protocol.Event.ApprovalRequested(request) ->
        cut = cut.map { |c| c.with(approvals: c.approvals.push(request.approval_id)) }
      Protocol.Event.ApprovalResolved(resolved) ->
        cut = cut.map { |c| c.with(approvals: c.approvals.select { |a| a != resolved.approval_id }) }
      Protocol.Event.QuestionAsked(request) ->
        cut = cut.map { |c| c.with(questions: c.questions.push(request.question_id)) }
      Protocol.Event.QuestionResolved(resolved) ->
        cut = cut.map { |c| c.with(questions: c.questions.select { |q| q != resolved.question_id }) }
      _ -> nil
    end
  end

  cut
end

# The turn's messages are the first `messages` of the history; `folded` has its answer when it was compacted.
def end_cut_turn(state: Session.State, cut: Cut, messages: Int, folded: Optional[Store.Folded]) -> Session.State
  out = state
  for approval_id in cut.approvals
    resolved = Protocol.ApprovalResolved(
      approval_id: approval_id,
      decision: Protocol.Decision.Deny,
      source: Protocol.ApprovalSource.Stop,
    )

    out = Stream.emit(out.with(resolved: out.resolved.push(approval_id)), Protocol.Event.ApprovalResolved(resolved))
  end

  for question_id in cut.questions
    out = Questions.resolved(out, question_id, Protocol.ApprovalSource.Stop, none)
  end

  history = out.history.take(messages)
  texts = case folded
    some(f) -> f.texts + Turn.answer_texts(history.drop(f.at))
    none -> Turn.answer_texts(history.drop(Images.last_task(history) + 1))
  end

  Turn.ended(out, cut.turn_id, texts, Protocol.StopReason.Cancelled)
end
