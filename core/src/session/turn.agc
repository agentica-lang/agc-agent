## A turn of a session: it starts, reads the queued messages, asks the approvals, commits its messages and ends;
## and the compaction of the history.

import Actor from "std/actor"
import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Agent from "../agent/agent"
import Compaction from "../agent/compaction"
import Config from "../config/config"
import Extensions from "../config/registry"
import Images from "../providers/images"
import Spec from "../tools/spec"
import Spill from "../tools/spill"
import Questions from "questions"
import Session from "state"
import Store from "store"
import Stream from "stream"
import Todos from "../tools/todos"
import Tools from "../tools/tools"
import Logger from "std/logger"

## A wake from `source` (`child:ID` for a child's answer, `extension` otherwise). One that finds a running turn queues
## into it, like a user's message, and does not count. An idle one parks in the stop window, or past the cap, and
## starts a turn otherwise: only a wake that starts a turn counts. `answered` says that it is the child's answer.
def wake(
  state: Session.State,
  text: String,
  source: String,
  reply: Actor.Reply[Result[Protocol.MessageAccepted]],
  answered: Optional[String] = none,
) -> Session.State
  # A job's note is received once: a retry of its wake (the first acceptance's reply lost) is answered as
  # received, with no turn and no queue entry, instead of delivering the note twice.
  for job in option_list(job_id_of(source))
    if state.job_receipts.include?(job)
      answer(some(reply), ok(Protocol.MessageAccepted(turn_id: "")))
      return state
    end
  end

  # A child that detached work keeps is let go at its answer only (a wake of its own extension keeps it), and the
  # turn its wakes start or join is detached work too.
  child = child_id_of(source)
  kept = option_list(child).any? { |id| state.detached_children.include?(id) }
  woken = state
  for turn in option_list(answered)
    for id in option_list(child)
      woken = state.with(
        detached_children: state.detached_children.select { |other| other != id },
        answered_turns: state.answered_turns.put(id, turn),
      )
    end
  end

  for _running in option_list(woken.turn)
    return park(woken, text, source, reply) if woken.stop_window

    return start_turn(woken, text, some(reply), some(source), detached: kept)
  end

  if woken.stop_window or (woken.setup.wakes_max > 0 and woken.wakes >= woken.setup.wakes_max)
    return park(woken, text, source, reply)
  end

  # Past the disconnect grace no client is there to read a subagent's answer: it parks, durable, and the next user
  # message takes it. A wake that finds the turn running still joins it (the running turn is the one the rule lets
  # continue), and the sweep's own `cancelled` wakes land here with the parent idle. Job notes and extension wakes
  # start their turn as ever. Presence is pruned first, since no event may have come since the last client left.
  pruned = Stream.prune(woken)
  return park(pruned, text, source, reply) if child.some? and not kept and Stream.beyond_grace(pruned)

  start_turn(pruned, text, some(reply), some(source), detached: kept)
end

## A wake that waits for the next user message: accepted and kept, with an empty `turn_id` for the clients. The
## parked record is saved first, so a crash between the two saves leaves at most an extra parked wake, never a
## lost one; the next user message takes it with its own record.
def park(
  state: Session.State,
  text: String,
  source: String,
  reply: Actor.Reply[Result[Protocol.MessageAccepted]],
) -> Session.State
  case Stream.save(state, -> { Store.append_parked(state.setup.file, text, source) })
    ok(_) -> nil
    error(e) ->
      Actor.reply(
        reply,
        error("the session file cannot be written: #{e.message}", kind: Protocol.KIND_SESSION_STORAGE),
      )

      return state.with(broken: some(e.message))
  end

  parked = state.parked.push(Session.Parked(text: text, source: source))
  Actor.reply(reply, ok(Protocol.MessageAccepted(turn_id: "")))
  queued = Protocol.MessageQueued(turn_id: "", text: text, source: some(source))
  Stream.emit(noted(state.with(parked: parked), some(source)), Protocol.Event.MessageQueued(queued))
end

## A message sent while a turn runs waits in the queue, which the turn reads before its next model call. The user's
## `/name` of a skill puts its content before the message, unless the session has it already. `source` is who sent it
## when the user did not: a wake that queues into the running turn, or starts the next one from `next_turn`.
def start_turn(
  state: Session.State,
  typed: String,
  reply: Optional[Actor.Reply[Result[Protocol.MessageAccepted]]],
  source: Optional[String] = none,
  pending_taken: List[Session.Parked] = [],
  detached: Bool = false,
  user_id: Optional[String] = none,
  merged: List[Session.Unread] = [],
  images: List[Images.Attached] = [],
) -> Session.State
  # A message id the session has is answered as it was and starts nothing, whatever the session does now.
  for given in option_list(user_id)
    for again in option_list(accepted_again(state, given))
      answer(reply, ok(again))
      return state
    end
  end

  id = user_id.unwrap_or(new_message_id())
  parts = merged.map { |waiting|
    Store.Part(id: waiting.user_id, text: waiting.text, images: waiting.images.map { |image| Images.info(image) })
  }

  carried = images + merged.flat_map { |waiting| waiting.images }
  if state.compacting or state.shell.some?
    answer(reply, error(Session.busy_reason(state), kind: Protocol.KIND_SESSION_BUSY))
    return state
  end

  if not state.setup.refused.empty?
    answer(reply, error(state.setup.refused, kind: Protocol.KIND_SESSION_UNAVAILABLE))
    return state
  end

  if not state.setup.profile_refused.empty?
    answer(reply, error(state.setup.profile_refused, kind: Protocol.KIND_SESSION_UNAVAILABLE))
    return state
  end

  case admitted(state, carried)
    error(e) ->
      answer(reply, error(e.message, kind: e.kind))
      return told_dropped(state, source, e.message)
    ok(_) -> nil
  end

  for running in option_list(state.turn)
    if state.queued.size >= MAX_QUEUED or (texts(state.queued) + [typed]).join("\n\n").bytesize > MAX_QUEUED_BYTES
      message = "a turn is running and its queue is full (#{MAX_QUEUED} messages, #{MAX_QUEUED_BYTES} bytes)"
      answer(reply, error(message, kind: Protocol.KIND_SESSION_BUSY))
      return state
    end

    # The queue is committed as one record, with the skill a message names expanded: the texts and images that wait
    # stay under the line of the file, since a message accepted here has no one to tell when they do not.
    held = state.queued.flat_map { |waiting| waiting.images } + images
    if not held.empty?
      named = Extensions.noted(state.setup.builtins, typed, state.marks).text
      if too_large?(texts(state.queued) + [named], held)
        answer(reply, record_too_large())
        return state
      end
    end

    message_id = "#{running.id}.#{running.queued + 1}"
    case job_id_of(source.unwrap_or(""))
      some(_) ->
        case Stream.save(state, -> { Store.append_pending(state.setup.file, typed, source.unwrap!) })
          ok(_) -> nil
          error(e) ->
            answer(
              reply,
              error("the session file cannot be written: #{e.message}", kind: Protocol.KIND_SESSION_STORAGE),
            )

            return state.with(broken: some(e.message))
        end

      none -> nil
    end

    answer(reply, ok(Protocol.MessageAccepted(turn_id: running.id, message_id: some(message_id), id: some(id))))
    # Detached work (a user message sent with `detach`, or the answer of a child it keeps): a user message marks
    # the turn it joins until it ends, and either carries the mark to the next turn it starts.
    arrived = source.none? and detached
    waiting = state.queued.push(
      Session.Unread(id: message_id, text: typed, source: source, detached: detached, user_id: id, images: images),
    )

    cleared = state
    if source.none?
      cleared = state.with(wakes: 0, stop_window: false)
    end

    queued = cleared.with(turn: some(running.with(queued: running.queued + 1)), queued: waiting)
    if arrived
      queued = queued.with(detached_turn: some(running.id))
    end

    event = Protocol.MessageQueued(
      turn_id: running.id,
      text: typed,
      message_id: some(message_id),
      source: source,
      id: some(id),
      images: images.map { |image| Images.info(image) },
    )

    return Stream.emit(noted(queued, source), Protocol.Event.MessageQueued(event))
  end

  case route(state.setup)
    error(e) ->
      answer(reply, error(e.message, kind: Protocol.KIND_INVALID))
      return state
    ok(_) -> nil
  end

  handled = on_message(state.setup, typed, state.marks)
  if not handled.ok?
    Logger.warning("session #{state.setup.id}: #{handled.message}")
    answer(reply, error("an extension refused the message: #{handled.message}", kind: Protocol.KIND_INVALID))
    return state
  end

  expanded = handled.unwrap!

  shells = not state.shells.empty?
  # The parked wakes go before the user's own message; a wake starts with no parked one. The user record carries
  # the parked wakes it takes, so the same record both starts the turn and consumes them exactly once; it keeps
  # no shells, which the next load reads again from their own events.
  take: List[Session.Parked] = []
  if source.none?
    take = state.parked
  end

  taken = take.map { |parked| parked.text }
  own = (taken + [expanded.text]).join("\n\n")
  text = Store.with_shells(state.shells, own)
  if too_large?([text], carried)
    answer(reply, record_too_large())
    return state
  end

  stored = take.map { |parked| Store.Parked(text: parked.text, source: parked.source) }
  # The job wakes `next_turn` took from its queue are recorded with this turn's user record, so the `pending`
  # records they queued under are consumed on a load instead of being parked a second time.
  taken_pending = pending_taken.map { |wake| Store.Parked(text: wake.text, source: wake.source) }
  case Stream.save(
    state,
    -> {
      Store.append_user(
        state.setup.file,
        own,
        typed,
        expanded.names,
        shells,
        source,
        stored,
        taken_pending,
        some(id),
        parts,
        carried,
      )
    },
  )
    ok(_) -> state = state.with(marks: state.marks + expanded.names)
    error(e) ->
      answer(reply, error("the session file cannot be written: #{e.message}", kind: Protocol.KIND_SESSION_STORAGE))

      return state.with(broken: some(e.message))
  end

  turn_id = new_turn_id(state.turns + 1)
  inbox: Channel[Session.Msg] = Actor.inbox
  address = inbox.address
  setup = routed(state.setup)
  storage = artifacts(setup)
  ctx = Spec.snapshot(setup.ctx)
  for port in option_list(storage)
    ctx = ctx.with(tools: [Spill.tool(port)] + ctx.tools)
  end

  model = Session.model_key(setup)
  measured = known_to(state)
  link = Agent.Link(
    emit: ->(event) { tell(address, Session.Msg.Emit(turn_id, event)) },
    approve: ->(call) { wait_approval(address, turn_id, call, setup.approval_timeout_ms) },
    ask: ->(call_id, questions) { Questions.wait(address, turn_id, call_id, questions) },
    commit: ->(history, marks, read) { tell(address, Session.Msg.Commit(turn_id, history, marks, read)) },
    take: ->(after) { taken(address, turn_id, after, setup.take_ms) },
    compacted: ->(compaction) { tell(address, Session.Msg.Compacted(turn_id, compaction)) },
    window: ->(window) { tell(address, Session.Msg.Window(model, window)) },
    stripped: -> { tell(address, Session.Msg.Stripped(turn_id)) },
    renewed: ->(provider) { tell(address, Session.Msg.Renewed(setup.provider_name, provider)) },
  )

  turn = Agent.Turn(
    id: turn_id,
    provider: setup.provider,
    model: setup.model,
    system: setup.system,
    history: state.history,
    text: text,
    images: carried,
    image_limits: setup.image_limits,
    image_models: setup.image_models,
    ctx: ctx,
    link: link,
    extra: setup.extra,
    cache: setup.cache,
    headers: headers_of(setup),
    cache_key: cache_key(setup),
    refresh: setup.refresh,
    max_rounds: setup.max_rounds,
    stripped: state.stripped,
    source: "#{setup.provider_name}/#{setup.api}",
    origin: setup.origin,
    compaction: compaction_of(state.setup, state.window),
    holder: holder(state.with(measured: measured)),
    last_context: state.context,
    code_mode: setup.code_mode,
    max_tokens: setup.max_tokens,
    catalog: setup.catalog,
    catalog_provider: setup.catalog_provider,
    catalog_wait_ms: setup.catalog_wait_ms,
    turn_tools: Extensions.turn_tools(setup.builtins),
    marks: state.marks,
    on_fold: some(on_fold(setup)),
    todos: todos_of(state),
    shows: some(Questions.shown(setup)),
    effort: setup.effort,
    gate: gate(setup.approver),
    artifacts: storage,
  )

  task = Task.spawn(&run_turn, Job(turn: turn, address: address))
  # A user's turn takes the parked wakes and resets the count; a wake's turn counts and keeps them (none wait).
  # The caller says whether the work is detached (a user message sent with `detach`, or the answer of a child that
  # detached work keeps): `detached` marks the turn, and the disconnect rule leaves it alone while it runs.
  wakes = state.wakes
  fresh_parked = state.parked
  window = state.stop_window
  marked = state.detached_turn
  if source.none?
    wakes = 0
    fresh_parked = []
    window = false
  end

  if detached
    marked = some(turn_id)
  end

  for _source in option_list(source)
    wakes = state.wakes + 1
  end

  items = [
    Protocol.Message(
      role: Protocol.Role.User,
      text: typed,
      id: some(id),
      images: carried.map { |image| Images.info(image) },
    ),
  ]

  if parts.size > 1
    items = (0...parts.size).to_a.map { |at|
      Protocol.Message(
        role: Protocol.Role.User,
        text: parts[at].text,
        id: some(parts[at].id),
        queued: at > 0,
        images: parts[at].images,
      )
    }
  end

  running = Session.Running(
    id: turn_id,
    task: task,
    started_ms: Time.monotonic_ms,
    from_event_id: state.counter,
    shown: state.display.size + items.size,
    first_item: state.display.size,
    round_at: state.display.size + items.size,
    setup: some(state.setup),
  )

  started = state.with(
    turn: some(running),
    turns: state.turns + 1,
    turn_cost: 0.0,
    measured: measured,
    wakes: wakes,
    parked: fresh_parked,
    detached_turn: marked,
    stop_window: window,
    history: state.history.push(LLM.Message(role: LLM.Role.User, content: Images.blocks(text, carried))),
    display: state.display + items,
    broken: none,
    shells: [],
  )

  answer(reply, ok(Protocol.MessageAccepted(turn_id: turn_id, id: some(id))))
  begun = Protocol.TurnStarted(
    turn_id: turn_id,
    history_size: some(started.display.size),
    source: source,
    message_id: items[items.size - 1].id,
    model: some(state.setup.model),
    provider: some(provider_of(state.setup)),
    messages: items.map { |m| Protocol.StartedMessage(id: m.id.unwrap_or(""), text: m.text, images: m.images) },
  )

  Stream.emit(noted(started, source), Protocol.Event.TurnStarted(begun))
end

# The provider a client knows the session by: its name, or its API when it has none.
def provider_of(setup: Session.Setup) -> String
  return setup.api if setup.provider_name.empty?

  setup.provider_name
end

# The turn that `next_turn` starts from messages already answered has no one to reply to.
def answer(
  reply: Optional[Actor.Reply[Result[Protocol.MessageAccepted]]],
  value: Result[Protocol.MessageAccepted],
) -> Void
  for waiting in option_list(reply)
    _ = Actor.reply(waiting, value)
  end
end

## The queued messages after the first `after`, each with the content of the skills it names. Nothing changes here: the
## commit of the turn that read them takes them out of the queue.
def take(state: Session.State, turn_id: String, after: Int, reply: Actor.Reply[List[Agent.Queued]]) -> Session.State
  current = state.turn.map { |t| t.id == turn_id }.unwrap_or(false)
  read: List[Agent.Queued] = []
  if current
    marks = state.marks
    for waiting in state.queued.drop(after)
      typed = waiting.text
      # Accepted already: a handler that fails leaves it as the skills made it.
      handled = on_message(state.setup, typed, marks)
      if not handled.ok?
        Logger.warning("session #{state.setup.id}: #{handled.message}")
      end

      expanded = handled.unwrap_or(Extensions.noted(state.setup.builtins, typed, marks))

      read = read.push(
        Agent.Queued(id: waiting.id, typed: typed, text: expanded.text, names: expanded.names, images: waiting.images),
      )

      marks = marks + expanded.names
    end
  end

  Actor.reply(reply, read)
  state
end

## The endpoint of the API that serves the model of `setup`, when its provider gives each model its own; none for
## another provider. An error says why the model cannot be used.
def route(setup: Session.Setup) -> Result[Optional[Session.Endpoint]]
  for find in option_list(setup.routed)
    return find.call(setup.provider_name, setup.model)
  end

  ok(none)
end

## `setup` on the API that serves its model.
def routed(setup: Session.Setup) -> Session.Setup
  case route(setup)
    ok(found) -> with_endpoint(setup, found)
    error(_) -> setup
  end
end

def with_endpoint(setup: Session.Setup, found: Optional[Session.Endpoint]) -> Session.Setup
  for endpoint in option_list(found)
    return setup.with(
      api: endpoint.api,
      provider: endpoint.provider,
      extra: endpoint.extra,
      cache: endpoint.cache,
      headers: endpoint.headers,
      refresh: endpoint.refresh,
    )
  end

  setup
end

## What writes the summary of a compaction: the compaction model, on the API that serves it.
def compaction_of(setup: Session.Setup, window: Int) -> Compaction.Settings
  asked = setup.with(model: compact_model(setup))
  limits = compact_limits(setup)
  settings = Compaction.Settings(
    window: window,
    model: asked.model,
    compact_at: limits.compact_at,
    percent: limits.compact_percent,
    props_url: setup.props_url,
    api_key: setup.api_key,
    extra: setup.extra,
    headers: headers_of(setup),
    cache_key: cache_key(setup),
    artifacts: artifacts(setup),
  )

  mine: Optional[Session.Endpoint] = none
  case route(setup)
    ok(found) -> mine = found
    error(_) -> nil
  end

  case route(asked)
    ok(found) ->
      for endpoint in option_list(found)
        settings = settings.with(
          provider: some(endpoint.provider),
          extra: endpoint.extra,
          headers: headers_of(asked.with(headers: endpoint.headers)),
        )
      end

      # A summary model the catalog does not list takes the provider's own API, not the one of the session's model.
      if found.none? and mine.some?
        settings = settings.with(provider: some(setup.provider))
      end

    error(e) -> settings = settings.with(refused: e.message)
  end

  settings
end

## The model that held the context when the session is on another one now. A configured compaction model goes first.
def holder(state: Session.State) -> Optional[Agent.Writer]
  return none if not state.setup.compact_model.empty?

  for by in option_list(state.measured)
    next if Session.model_key(by.setup) == Session.model_key(state.setup)

    for setup in option_list(offered(by.setup))
      # The model itself: a compaction model of its provider never held the context. One try, since the user may have
      # left it because it does not answer.
      held = writer(setup.with(compact_model: ""), 0)
      return some(held.with(known: by.known, settings: held.settings.with(tries: some(1))))
    end
  end

  none
end

# The setup with what its provider is now; none when the server no longer offers it (a logout).
def offered(setup: Session.Setup) -> Optional[Session.Setup]
  for find in option_list(setup.endpoint)
    case find.call(setup.provider_name, setup.api)
      ok(now) -> return some(setup.with(provider: now.provider, refresh: now.refresh, api_key: now.api_key))
      error(_) -> return none
    end
  end

  some(setup)
end

# At the start of a turn: what a turn of another model adds to the history is not for the one that measured it.
def known_to(state: Session.State) -> Optional[Session.Measured]
  case state.measured
    some(by) if Session.model_key(by.setup) == Session.model_key(state.setup) -> some(by)
    some(by) -> some(by.with(known: some(by.known.unwrap_or(state.history.size))))
    none -> none
  end
end

def writer(setup: Session.Setup, window: Int) -> Agent.Writer
  served = routed(setup)
  Agent.Writer(provider: served.provider, refresh: served.refresh, settings: compaction_of(setup, window))
end

def artifacts(setup: Session.Setup) -> Optional[Spill.Port]
  for shows in option_list(setup.shows)
    return none if not shows.call(Spill.NAME)
  end

  some(Store.artifacts(setup.file))
end

def gate(approver: Optional[Extensions.Approver]) -> Optional[Fn[Tools.Context, String, JSON.Value, Tools.Verdict]]
  case approver
    some(a) -> a.verdict
    none -> none
  end
end

def ask(state: Session.State, call: Agent.Ask, reply: Channel[Protocol.Decision]) -> Session.State
  allowed = state.setup.approver.map { |a| a.allows.call(call.tool, call.target) }.unwrap_or(false)
  allowed = allowed or parent_allows?(state, call.tool, call.target)
  if allowed
    _ = reply.send(Protocol.Decision.Allow, 0)
    return state
  end

  request = Protocol.ApprovalRequested(
    approval_id: approval_id_of(state),
    call_id: call.call_id,
    tool: call.tool,
    preview: call.target,
    detail: call.detail,
    prefix: state.setup.approver.map { |a| a.prefix.call(call.tool, call.target) }.unwrap_or(none),
  )

  waiting = Session.Waiting(request: request, reply: reply, asked_ms: Time.monotonic_ms)
  asked = state.with(pending: state.pending.push(waiting), approvals: state.approvals + 1)
  forwarded = Stream.emit(asked, Protocol.Event.ApprovalRequested(request))
  forward_to_parent(forwarded, Protocol.Event.ApprovalRequested(request))
  forwarded
end

## The id of the next approval of a session. A child names its owner (`SESSION:aN`), so the parent's route stays
## unambiguous across concurrent siblings; a session of its own keeps the bare `aN` it always had.
def approval_id_of(state: Session.State) -> String
  local = "a#{state.approvals + 1}"
  for _parent in option_list(state.setup.parent)
    return "#{state.setup.id}:#{local}"
  end

  local
end

def answer_approval(
  state: Session.State,
  approval_id: String,
  decision: Protocol.Decision,
  reply: Actor.Reply[Result[Void]],
) -> Session.State
  if not state.pending.any? { |w| w.request.approval_id == approval_id }
    kind = Protocol.KIND_APPROVAL_NOT_FOUND
    if state.resolved.include?(approval_id)
      kind = Protocol.KIND_APPROVAL_RESOLVED
    end

    Actor.reply(reply, error("approval #{approval_id} is not waiting", kind: kind))
    return state
  end

  Actor.reply(reply, ok())
  resolve(state, approval_id, decision, Protocol.ApprovalSource.Client)
end

def expire(state: Session.State) -> Session.State
  pruned = Stream.prune(state)
  now = Time.monotonic_ms
  out = pruned
  for alone in option_list(accompanied(pruned))
    for waiting in pruned.pending
      if now >= [waiting.asked_ms, alone].max.unwrap! + state.setup.approval_timeout_ms
        out = resolve(out, waiting.request.approval_id, Protocol.Decision.Deny, Protocol.ApprovalSource.Timeout)
      end
    end
  end

  out
end

## An event of a turn for the session's stream, and for its parent's when it is one of the five the parent keeps.
## A stale turn's events are dropped, on both streams.
def emit_turn(state: Session.State, turn_id: String, event: Protocol.Event) -> Session.State
  current = state.turn.map { |t| t.id == turn_id }.unwrap_or(false)
  return state if not current

  out = Stream.emit_counted(state, event)
  forward_to_parent(out, event)
  case event
    Protocol.Event.TextDelta(delta) -> note_streamed(out, turn_id, delta.text, false)
    Protocol.Event.ThinkingDelta(delta) -> note_streamed(out, turn_id, delta.text, true)
    _ -> out
  end
end

def note_streamed(state: Session.State, turn_id: String, text: String, thinking: Bool) -> Session.State
  case state.turn
    some(turn) if turn.id == turn_id and thinking ->
      state.with(turn: some(turn.with(thought: turn.thought.push(text))))
    some(turn) if turn.id == turn_id -> state.with(turn: some(turn.with(streamed: turn.streamed.push(text))))
    _ -> state
  end
end

## What the round that a stop or a failure cut added to the turn's lines: how many and its thinking.
def round_cut(state: Session.State) -> Store.Cut
  for turn in option_list(state.turn)
    return Store.Cut(size: state.display.size - turn.round_at, thought: turn.thought.join(""))
  end

  Store.Cut()
end

## The lines of the round that a stop or a failure cut, as the history would show it had it ended: its thinking before
## its calls and its text as the lead of the first of them (see `Store.with_thinking`), when it said any text: the
## history keeps that text alone, and the file the size of the round and its thinking (`Store.Cut`).
def show_cut_round(state: Session.State) -> Session.State
  for turn in option_list(state.turn)
    said = turn.streamed.join("")
    return state if Store.blank?(said)

    return state.with(display: Store.with_cut(state.display, round_cut(state), said))
  end

  state
end

## A stop keeps the text that the model had streamed in the call that did not end: an assistant message of the
## history and of the file, which the `cancelled` end of the turn follows. A failure that ended a call keeps it the
## same way. A tool call that did not end is never in it (a round is committed with its results), nor is thinking, which
## a provider may refuse to see again; the file names the size of the round and its thinking, to read them in order.
def keep_streamed(state: Session.State) -> Session.State
  cut = round_cut(state)
  shown = show_cut_round(state)
  for turn in option_list(shown.turn)
    text = turn.streamed.join("")
    return shown if Store.blank?(text)

    message = LLM.Message(role: LLM.Role.Assistant, content: [Agent.text_block(text)])
    case Stream.save(shown, -> { Store.append_messages(shown.setup.file, [message], cut: some(cut)) })
      ok(_) ->
        kept = turn.with(texts: turn.texts + [text], streamed: [])
        return shown.with(history: shown.history.push(message), turn: some(kept), broken: none)
      error(e) -> return Stream.broke(shown, e)
    end
  end

  shown
end

## An event of the child session `child` on its parent's stream: stamped with the child's id for its provenance,
## and saved with the parent's own events, so a replay shows it. The child's cost adds to the parent's sums, while
## the parent keeps its own `context`. Anything but the tool, approval and usage events is dropped: the child's
## text and thinking deltas never reach the parent.
def child_emit(state: Session.State, child: String, event: Protocol.Event) -> Session.State
  case event
    Protocol.Event.ToolStarted(started) ->
      Stream.emit(state, Protocol.Event.ToolStarted(started.with(session: some(child))))
    Protocol.Event.ToolFinished(done) ->
      Stream.emit(state, Protocol.Event.ToolFinished(done.with(session: some(child))))
    Protocol.Event.ApprovalRequested(request) ->
      Stream.emit(state, Protocol.Event.ApprovalRequested(request.with(session: some(child))))
    Protocol.Event.ApprovalResolved(_) -> Stream.emit(state, event)
    Protocol.Event.Usage(usage) -> Stream.emit_child_usage(state, child, usage)
    _ -> state
  end
end

def stop_turn(state: Session.State) -> Session.State
  case state.turn
    some(turn) ->
      Task.cancel(turn.task)
      denied = state
      for waiting in state.pending
        denied = resolve(denied, waiting.request.approval_id, Protocol.Decision.Deny, Protocol.ApprovalSource.Stop)
      end

      finish(denied, Protocol.StopReason.Cancelled, none)
    none -> state
  end
end

def finish(from: Session.State, reason: Protocol.StopReason, limit: Optional[Int]) -> Session.State
  state = Questions.closed(from)
  case state.turn
    some(_) if reason == Protocol.StopReason.Cancelled ->
      kept = keep_streamed(state)
      return kept if kept.turn.none?

      turn = kept.turn.unwrap!
      ended(dropped(kept), turn.id, turn.texts, reason).with(
        turn: none,
        detached_turn: cleared_detached(kept, turn.id),
      )
    some(turn) ->
      kept = state
      if reason == Protocol.StopReason.Other("error")
        kept = keep_streamed(state)
        return kept if kept.turn.none?
      end

      next_turn(
        ended(kept, turn.id, kept.turn.map { |t| t.texts }.unwrap_or(turn.texts), reason, limit).with(
          turn: none,
          detached_turn: cleared_detached(state, turn.id),
        ),
      )
    none -> state
  end
end

## Keeps the child `id` that the running turn started or sent to past the disconnect grace, when that turn is
## detached work and the child's `reached` turn has not answered yet.
def detached_child(state: Session.State, id: String, reached: String) -> Session.State
  return state if state.answered_turns.get(id) == some(reached)

  for turn in option_list(state.turn)
    if state.detached_turn == some(turn.id) and not state.detached_children.include?(id)
      return state.with(detached_children: state.detached_children.push(id))
    end
  end

  state
end

# The detached marker once `turn_id` ends: gone when it was that turn's, kept otherwise.
def cleared_detached(state: Session.State, turn_id: String) -> Optional[String]
  if state.detached_turn == some(turn_id)
    none
  else
    state.detached_turn
  end
end

def start_fold(state: Session.State, reply: Actor.Reply[Result[Session.Fold]]) -> Session.State
  if Session.busy?(state)
    Actor.reply(reply, error(Session.busy_reason(state), kind: Protocol.KIND_SESSION_BUSY))
    return state
  end

  fold = Session.Fold(
    provider_name: state.setup.provider_name,
    own: writer(state.setup, state.window),
    holder: holder(state),
    history: state.history,
    span: Compaction.span(state.history),
  )

  Actor.reply(reply, ok(fold))
  state.with(compacting: true)
end

def end_fold(
  state: Session.State,
  found: Optional[Compaction.Compaction],
  reply: Actor.Reply[Result[Void]],
) -> Session.State
  done = state.with(compacting: false)
  for summary in option_list(found)
    staying = Compaction.staying(done.history, summary)
    extra = on_fold(done.setup).call(done.marks, staying)
    extra = "#{extra}#{Agent.folded_todos(staying, todos_of(done))}"
    folded = compact(done, summary.with(summary: "#{summary.summary}#{extra}"), Protocol.COMPACTION_MANUAL)
    if folded.broken.some?
      Actor.reply(reply, error("the session file cannot be written", kind: Protocol.KIND_SESSION_STORAGE))
      return folded
    end

    Actor.reply(reply, ok())
    return folded
  end

  Actor.reply(reply, ok())
  done
end

## The fold applied: the record is in the file, and the event is emitted so the clients (and the compat hub) learn
## that the history changed; `reason` is `manual` for a compact a client sent, `auto` for a turn past its limit.
def compact(state: Session.State, compaction: Compaction.Compaction, reason: String) -> Session.State
  answer = state.turn.map { |t| t.texts }.unwrap_or([])
  case Stream.save(state, -> { Store.append_compaction(state.setup.file, compaction, answer) })
    ok(_) ->
      folded = state.with(
        history: Compaction.apply(state.history, compaction),
        context: 0,
        measured: none,
        broken: none,
        stripped: false,
      )

      Logger.info("session #{state.setup.id} compacted messages #{compaction.from} to #{compaction.to} (#{reason})")
      Stream.emit(
        folded,
        Protocol.Event.CompactionFinished(
          Protocol.CompactionFinished(
            reason: reason,
            text: compaction.summary,
            from: compaction.from,
            to: compaction.to,
          ),
        ),
      )

    error(e) -> Stream.broke(state, e)
  end
end

def stripped(state: Session.State) -> Session.State
  case Stream.save(state, -> { Store.append_stripped(state.setup.file) })
    ok(_) -> state.with(stripped: true, broken: none)
    error(e) -> Stream.broke(state, e)
  end
end

## The history of a turn only grows, so only its new messages go to the file.
## The messages the turn read from the queue leave it here, shown after the answer of the turn so far. A crash between
## their `queued` records and the messages record leaves a shown message that the history lacks.
def commit(
  state: Session.State,
  history: List[LLM.Message],
  marks: List[String],
  read: List[Agent.Queued],
) -> Session.State
  added = history.drop(state.history.size)
  return state if added.empty?

  shown = state
  if not read.empty?
    shown = answer_so_far(state)
    return shown if shown.broken.some?
  end

  for queued in read
    source: Optional[String] = none
    user_id = new_message_id()
    for waiting in state.queued
      if waiting.id == queued.id
        source = waiting.source
        user_id = waiting.user_id
      end
    end

    shown_images = queued.images.map { |image| Images.info(image) }
    case Stream.save(
      shown,
      -> { Store.append_queued(state.setup.file, queued.typed, source, some(user_id), shown_images) },
    )
      ok(_) ->
        message = Protocol.Message(
          role: Protocol.Role.User,
          text: queued.typed,
          id: some(user_id),
          queued: true,
          images: shown_images,
        )

        shown = shown.with(display: shown.display.push(message), queued: shown.queued.drop(1))
        shown = delivered(shown, queued.id, queued.typed, user_id, shown_images)
        return shown if shown.broken.some?
      error(e) -> return Stream.broke(shown, e)
    end
  end

  case Stream.save(shown, -> { Store.append_messages(state.setup.file, added, marks) })
    ok(_) ->
      display = Store.with_thinking(shown.display, added)
      turn = shown.turn.map { |t|
        t.with(texts: t.texts + answer_texts(added), streamed: [], thought: [], round_at: display.size)
      }

      shown.with(history: history, turn: turn, broken: none, marks: shown.marks + marks, display: display)
    error(e) -> Stream.broke(shown, e)
  end
end

## The running turn sends the queued message `id` with its next call: the clients show it as a user message.
def delivered(
  state: Session.State,
  id: String,
  typed: String,
  user_id: String,
  images: List[Protocol.ImageInfo] = [],
) -> Session.State
  for running in option_list(state.turn)
    event = Protocol.MessageDelivered(
      turn_id: running.id,
      text: typed,
      message_id: some(id),
      id: some(user_id),
      images: images,
    )

    return Stream.emit(state, Protocol.Event.MessageDelivered(event))
  end

  state
end

def texts(queued: List[Session.Unread]) -> List[String] = queued.map { |w| w.text }

## Shows the answer of the turn, its `texts` together, then ends the turn.
def ended(
  state: Session.State,
  turn_id: String,
  texts: List[String],
  reason: Protocol.StopReason,
  limit: Optional[Int] = none,
) -> Session.State
  text = texts.join("\n\n")
  shown = state
  if not text.empty?
    case Stream.save(state, -> { Store.append_answer(state.setup.file, text) })
      ok(_) ->
        answer = Protocol.Message(role: Protocol.Role.Assistant, text: text)
        shown = state.with(display: state.display.push(answer), broken: none)
      error(e) -> return Stream.broke(state, e)
    end
  end

  finished = Protocol.TurnFinished(
    turn_id: turn_id,
    stop_reason: reason,
    history_size: some(shown.display.size),
    max_tokens: limit,
  )

  Stream.emit(shown, Protocol.Event.TurnFinished(finished))
end

def answer_texts(messages: List[LLM.Message]) -> List[String]
  said = messages.select { |m| m.role == LLM.Role.Assistant }.map { |m| Agent.assistant_text(m) }
  said.select { |t| not Store.blank?(t) }
end

## The turn of the message of this id and its place in the queue: the running turn for a message that waits in its
## queue or came after the turn started, none for one that an earlier turn took (the turn is not kept for it).
def accepted_again(state: Session.State, id: String) -> Optional[Protocol.MessageAccepted]
  for waiting in state.queued.select { |unread| unread.user_id == id }
    return some(Protocol.MessageAccepted(turn_id: running_id(state), message_id: some(waiting.id), id: some(id)))
  end

  for at in (0...state.display.size).to_a
    next if state.display[at].id != some(id)

    mine = state.turn.map { |running| at >= running.first_item }.unwrap_or(false)
    turn_id = ""
    if mine
      turn_id = running_id(state)
    end

    return some(Protocol.MessageAccepted(turn_id: turn_id, id: some(id)))
  end

  none
end

def running_id(state: Session.State) -> String = state.turn.map { |running| running.id }.unwrap_or("")

def new_message_id() -> String = "msg_#{format("%012x", Time.now_ms)}#{OpenSSL.Random.hex(6)}"

## The number of the turn and a random part: a server that lost the last records of a session never gives a turn the id
## of another.
def new_turn_id(number: Int) -> String = "turn-#{number}-#{OpenSSL.Random.hex(4)}"

## The job id a wake source names (`job:<id>`), none for any other source.
def job_id_of(source: String) -> Optional[String]
  if source.start_with?("job:")
    some(source.slice(4, source.length - 4))
  else
    none
  end
end

## The child id a wake source names (`child:<id>`), none for any other source.
def child_id_of(source: String) -> Optional[String]
  if source.start_with?("child:")
    some(source.slice(6, source.length - 6))
  else
    none
  end
end

## The job receipts of a load: `known` with each job the wakes its parked list still holds folded in (their
## notes were accepted once); a job `known` already holds stays once.
def job_receipts_of(known: List[String], sources: List[String]) -> List[String]
  receipts = known
  for source in sources
    for job in option_list(job_id_of(source))
      receipts = receipt_of(receipts, job)
    end
  end

  receipts
end

## `state` with the receipt of a job wake with `source`, once it was accepted (queued, parked or turn started).
def noted(state: Session.State, source: Optional[String]) -> Session.State
  for named in option_list(source)
    for job in option_list(job_id_of(named))
      return state.with(job_receipts: receipt_of(state.job_receipts, job))
    end
  end

  state
end

def receipt_of(receipts: List[String], job: String) -> List[String]
  return receipts if receipts.include?(job)

  kept = receipts.push(job)
  if kept.size > MAX_JOB_RECEIPTS
    kept.drop(kept.size - MAX_JOB_RECEIPTS)
  else
    kept
  end
end

private

MAX_QUEUED = 20
## The queued messages together, as the next turn would get them, are at most one message's size.
MAX_QUEUED_BYTES = 1_048_576
## The job receipts a session remembers, oldest dropped past this many.
MAX_JOB_RECEIPTS = 1024

struct Job
  turn: Agent.Turn
  address: Address[Session.Msg]
end

# Images go to a model that takes them, within the limits of the request: those of the session's history, those that
# wait in its queue and the `added` ones. Nothing is stored or sent before this passes. The running turn keeps its own
# model whatever the session's is now, so a message queued into it is checked against that one; the next turn is
# checked again with the model it gets. A model that is not known to take images refuses new images only: those that
# are there already are refused on a known "no".
def admitted(state: Session.State, added: List[Images.Attached]) -> Result[Void]
  waiting = state.queued.flat_map { |unread| unread.images }
  return ok() if added.empty? and waiting.empty? and Images.sent_images(state.history).empty?

  setup = state.setup
  for running in option_list(state.turn)
    setup = running.setup.unwrap_or(setup)
  end

  models = Images.Models(
    catalog: setup.catalog,
    provider: setup.catalog_provider,
    listed: setup.image_models,
    wait_ms: setup.catalog_wait_ms,
  )

  try Images.unsupported(setup.model, Images.takes(models, setup.model), not added.empty?)
  return ok() if added.empty? and waiting.empty?

  Images.fit(state.setup.image_limits.unwrap_or(Images.Limits()), state.history, waiting, added)
end

def run_turn(job: Job) -> Void
  outcome = Agent.run(job.turn)
  _ = Actor.cast(job.address, Session.Msg.Finished(job.turn.id, outcome.reason, outcome.max_tokens), Session.CALL_MS)
end

# A session that is gone cannot take the turn's events: the turn ends.
def tell(address: Address[Session.Msg], msg: Session.Msg) -> Void
  if not Actor.cast(address, msg, Session.CALL_MS).ok?
    Task.cancel(Task.current)
  end
end

# The session denies an approval once no client has been attached for `timeout_ms`; the turn asks it to check now and
# then.
def taken(address: Address[Session.Msg], turn_id: String, after: Int, wait_ms: Int) -> List[Agent.Queued]
  none_taken: List[Agent.Queued] = []
  taken: Result[List[Agent.Queued]] = Actor.call(address, wait_ms) do |reply|
    Session.Msg.Take(turn_id, after, reply)
  end

  taken.unwrap_or(none_taken)
end

def wait_approval(
  address: Address[Session.Msg],
  turn_id: String,
  call: Agent.Ask,
  timeout_ms: Int,
) -> Protocol.Decision
  reply: Channel[Protocol.Decision] = Channel.new(1)
  return Protocol.Decision.Deny if not Actor.cast(address, Session.Msg.Ask(turn_id, call, reply), Session.CALL_MS).ok?

  poll_ms = [timeout_ms, 1000].min.unwrap!
  while true
    case reply.recv(poll_ms)
      ok(decision) -> return decision
      error(_) if reply.closed? -> return Protocol.Decision.Deny
      error(_) ->
        return Protocol.Decision.Deny if not Actor.cast(address, Session.Msg.Expire(turn_id), Session.CALL_MS).ok?
    end
  end

  Protocol.Decision.Deny
end

# A message after the skills it names and the `message` handlers of the extensions.
def on_message(setup: Session.Setup, typed: String, marks: List[String]) -> Result[Extensions.Noted]
  expanded = Extensions.noted(setup.builtins, typed, marks)
  case setup.registry
    some(registry) -> ok(expanded.with(text: try Extensions.message(registry, expanded.text)))
    none -> ok(expanded)
  end
end

# The session's todo list, as the tools read it.
def todos_of(state: Session.State) -> List[Todos.Todo]
  state.todos.map { |t| Todos.Todo(content: t.content, status: t.status) }
end

# What a fold adds after the summary: the skills in use, then the `fold` handlers of the extensions.
def on_fold(setup: Session.Setup) -> Fn[List[String], List[LLM.Message], String]
  ->(marks: List[String], staying: List[LLM.Message]) {
    (
      "#{Extensions.folded(setup.builtins, marks, staying)}#{setup.registry.map { |r| Extensions.fold(r, staying) }.unwrap_or("")}"
    )
  }
end

def resolve(
  state: Session.State,
  approval_id: String,
  decision: Protocol.Decision,
  source: Protocol.ApprovalSource,
) -> Session.State
  found = state.pending.find { |w| w.request.approval_id == approval_id }
  case found
    ok(waiting) ->
      _ = waiting.reply.send(decision, 0)
      asked = waiting.request
      name = Protocol.decision_name(decision)
      approver = state.setup.approver.map { |a| a.answered.call(name, asked.tool, asked.preview) }
      next_state = state.with(
        setup: state.setup.with(approver: approver),
        pending: state.pending.select { |w| w.request.approval_id != approval_id },
        resolved: state.resolved.push(approval_id),
      )

      resolved = Protocol.ApprovalResolved(approval_id: approval_id, decision: decision, source: source)
      resolved_state = Stream.emit(next_state, Protocol.Event.ApprovalResolved(resolved))
      forward_to_parent(resolved_state, Protocol.Event.ApprovalResolved(resolved))
      resolved_state
    error(_) -> state
  end
end

## The child's event for its parent's stream: a cast, never a call, so the child's turn never waits for the parent
## and no actor waits for another. A send to a parent that is gone is dropped, as its delete takes the children.
def forward_to_parent(state: Session.State, event: Protocol.Event) -> Void
  for _parent in option_list(state.setup.parent)
    for at in option_list(state.setup.parent_at)
      if forwardable?(event)
        _ = Actor.cast(at, Session.Msg.ChildEmit(state.setup.id, event), Session.CALL_MS)
      end
    end
  end
end

# Only the tool, approval and usage events go to the parent's stream; the child's text and thinking deltas never do.
def forwardable?(event: Protocol.Event) -> Bool
  case event
    Protocol.Event.ToolStarted(_) -> true
    Protocol.Event.ToolFinished(_) -> true
    Protocol.Event.ApprovalRequested(_) -> true
    Protocol.Event.ApprovalResolved(_) -> true
    Protocol.Event.Usage(_) -> true
    _ -> false
  end
end

# Whether the parent's answers allow the child's call of `tool` on `target` again. The parent's accept-edits mode
# never counts: `AllowsChild` strips it before it answers.
def parent_allows?(state: Session.State, tool: String, target: String) -> Bool
  for _parent in option_list(state.setup.parent)
    for at in option_list(state.setup.parent_at)
      replied: Result[Bool] = Actor.call(at, Session.CALL_MS) do |reply|
        Session.Msg.AllowsChild(tool, target, reply)
      end

      return replied.unwrap_or(false)
    end
  end

  false
end

# Since when the session is unattended: its own clients, and its parent's for a child, so a child's asks do not
# time out while a client watches the parent. A parent that is gone leaves the child's own time.
def accompanied(state: Session.State) -> Optional[Int]
  alone = state.alone_since
  for _parent in option_list(state.setup.parent)
    for at in option_list(state.setup.parent_at)
      replied: Result[Optional[Int]] = Actor.call(at, Session.CALL_MS) do |reply| Session.Msg.AloneSince(reply) end

      parent_alone = replied.unwrap_or(alone)
      if alone.none? or parent_alone.none?
        alone = none
      else
        both = option_list(alone) + option_list(parent_alone)
        alone = some(both.max.unwrap!)
      end
    end
  end

  alone
end

# The user's messages queued for a stopped turn are not sent; an `error` event says so. A wake (a child's answer, a
# job's note) survives the stop, since nobody sends it again: it parks for the next user message. One that cannot be
# saved stays queued.
def dropped(state: Session.State) -> Session.State
  return state if state.queued.empty?

  parked = state.parked
  kept: List[Session.Unread] = []
  lost = 0
  for waiting in state.queued
    case waiting.source
      some(source) ->
        case Stream.save(state, -> { Store.append_parked(state.setup.file, waiting.text, source) })
          ok(_) -> parked = parked.push(Session.Parked(text: waiting.text, source: source))
          error(e) ->
            Logger.warning("the note of #{source} could not be parked: #{e.message}")
            kept = kept.push(waiting)
        end

      none -> lost = lost + 1
    end
  end

  retained = state.with(queued: kept, parked: parked)
  return retained if lost == 0

  message = "#{lost} queued message(s) were not sent: the turn stopped first"
  failure = Protocol.Failure(kind: Protocol.KIND_QUEUE_DROPPED, message: message)
  Stream.emit(retained, Protocol.Event.Error(failure))
end

# Messages that came after the turn's last read start the next turn, together. When the first of them is a wake, it
# starts the turn and counts; a user's first message takes the parked wakes before its own.
def next_turn(state: Session.State) -> Session.State
  return state if state.queued.empty?
  return Stream.unsent(state) if state.broken.some?

  # The model may have changed since the messages were queued: the queue that its images or the history's make
  # impossible to send is dropped, told as a stop does.
  idle = state.with(queued: [])
  case admitted(idle, state.queued.flat_map { |waiting| waiting.images })
    error(e) -> return not_sent(idle, state.queued.size, e.message)
    ok(_) -> nil
  end

  first: Optional[String] = none
  for waiting in state.queued.take(1)
    first = waiting.source
  end

  consumed: List[Session.Parked] = []
  for waiting in state.queued
    for sent in option_list(waiting.source)
      for _job in option_list(job_id_of(sent))
        consumed = consumed.push(Session.Parked(text: waiting.text, source: sent))
      end
    end
  end

  started = start_turn(
    idle,
    texts(state.queued).join("\n\n"),
    none,
    first,
    consumed,
    state.queued.any? { |waiting| waiting.detached },
    some(state.queued[0].user_id),
    state.queued,
  )

  return Stream.unsent(started.with(queued: state.queued)) if started.turn.none?

  # The turn starts with all of them, as one message for the model and one item each for the display: each is
  # delivered now. A client that attaches meanwhile gets the history without them, and draws them from the events.
  started = started.with(turn: started.turn.map { |t| t.with(shown: t.shown - state.queued.size) })
  for waiting in state.queued
    started = delivered(
      started,
      waiting.id,
      waiting.text,
      waiting.user_id,
      waiting.images.map { |image| Images.info(image) },
    )
  end

  started
end

# Whether the record of messages with these texts, as the file keeps them, and images would pass the line of the file.
def too_large?(texts: List[String], held: List[Images.Attached]) -> Bool
  not held.empty? and Images.record_bytes(texts, held) > Images.RECORD_BYTES
end

def record_too_large() -> Result[Protocol.MessageAccepted]
  message = "the message and its images would not fit a record of the session file (#{Images.RECORD_BYTES} bytes)"
  error(message, kind: Protocol.KIND_IMAGE_TOO_LARGE)
end

# A wake that cannot start a turn (the model cannot take the history's images) is told to the user, who has no other
# way to know that it was not sent.
def told_dropped(state: Session.State, source: Optional[String], why: String) -> Session.State
  for from in option_list(source)
    message = "a note from #{from} was not sent: #{why}"
    failure = Protocol.Failure(kind: Protocol.KIND_QUEUE_DROPPED, message: message)
    return Stream.emit(state, Protocol.Event.Error(failure))
  end

  state
end

def not_sent(state: Session.State, count: Int, why: String) -> Session.State
  message = "#{count} queued message(s) were not sent: #{why}"
  Stream.emit(state, Protocol.Event.Error(Protocol.Failure(kind: Protocol.KIND_QUEUE_DROPPED, message: message)))
end

# A subagent uses the key of its parent.
def cache_key(setup: Session.Setup) -> String = setup.parent.unwrap_or(setup.id)

# The headers of the provider's calls, with the id of the session and its cache key where they ask for them.
def headers_of(setup: Session.Setup) -> Map[String, String]
  out: Map[String, String] = {}
  for name in setup.headers.keys
    value = setup.headers[name].replace("${session}", setup.id).replace("${cache_key}", cache_key(setup))
    out = out.put(name, value)
  end

  out
end

def compact_model(setup: Session.Setup) -> String
  return setup.model if setup.compact_model.empty?

  setup.compact_model
end

# Where a session on the model of `setup` compacts: the limits of the model when it has any, else the server's.
def compact_limits(setup: Session.Setup) -> Config.ModelLimits
  limits = Session.limits_of(setup)
  if limits.compact_at == 0 and limits.compact_percent == 0
    limits = Config.ModelLimits(compact_at: setup.compact_at, compact_percent: setup.compact_percent)
  end

  return limits if limits.compact_percent > 0

  limits.with(compact_percent: Compaction.PERCENT)
end

def answer_so_far(state: Session.State) -> Session.State
  for turn in option_list(state.turn)
    text = turn.texts.join("\n\n")
    next if text.empty?

    case Stream.save(state, -> { Store.append_answer(state.setup.file, text) })
      ok(_) ->
        answer = Protocol.Message(role: Protocol.Role.Assistant, text: text)
        return state.with(display: state.display.push(answer), turn: some(turn.with(texts: [])))
      error(e) -> return Stream.broke(state, e)
    end
  end

  state
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end
