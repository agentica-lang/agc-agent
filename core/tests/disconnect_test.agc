## The disconnect grace (`disconnect_grace_ms`): a session that had a client and then has none past the grace has its
## running subagent turns stopped, starts or sends to none, and parks its subagents' wakes, while detached work,
## extension wakes and the children's own wakes are left alone. The grace is short here; a sleep that waits it out is the rule under
## test, and each one says so.

import Protocol from "pkg/protocol/protocol"
import Agents from "../src/ext/agents"
import Core from "../src/core"
import Spec from "../src/tools/spec"
import H from "support/harness"

ANSWER = "Hello! It's a pleasure to meet you."

# A short grace: the sweep ticks every 25 ms, so a wait of `PAST_MS` is past the grace and at least one tick.
GRACE_MS = 100

PAST_MS = 200

# Dropping one of two subscribers leaves the child's turn untouched past the grace; once the last one leaves, the
# sweep stops the child while the parent turn itself continues, and a reconnect replays the wake.
def test_subagent_turns_stop_when_the_last_client_stays_disconnected_past_the_grace() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, disconnect_grace_ms: GRACE_MS)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a1 = try H.subscribe(h, parent)
    a2 = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a1 = try H.until(a1, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a1)).strip()
    for _i in 1..3
      _ = try H.next_request(h)
    end

    child_turn = (try H.session(h, child)).turn_id
    try Test.assert(child_turn.some?, "the child's turn is not running")
    c = try H.subscribe(h, child)
    H.close(a2)
    # One subscriber left, past the grace: the child's turn is untouched.
    Task.sleep(PAST_MS)
    try Test.eq((try H.session(h, child)).turn_id, child_turn)
    H.close(a1)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "cancelled")
    try Test.assert((try H.session(h, parent)).turn_id.some?, "the parent turn was stopped with the child")
    a3 = try H.subscribe(h, parent, some(0))
    a3 = try H.until(a3, Protocol.EventKind.MessageQueued)
    queued = case a3.seen.last.event
      Protocol.Event.MessageQueued(message) -> message
      _ -> Protocol.MessageQueued(turn_id: "none", text: "")
    end

    try Test.assert(queued.text.include?("cancelled"), "the replayed wake does not say cancelled: #{queued.text}")
    H.release(h)
    H.release(h)
    a3 = try H.until(a3, Protocol.EventKind.TurnFinished)
    H.close(a3)
    body = (try H.next_request(h)).body
    Test.assert(body.include?("cancelled"), "the parent turn never read the child's wake")
  end
end

# A client that reconnects within the grace starts it again: the grace counts from the last client that left, not
# from the first. The sleeps are the rule under test: together they are past the grace and a tick from the first
# close, while the second alone stays a quarter of the grace short of it.
def test_a_reconnect_within_the_grace_counts_it_again() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, disconnect_grace_ms: 400, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a1 = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a1 = try H.until(a1, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a1)).strip()
    for _i in 1..2
      _ = try H.next_request(h)
    end

    child_turn = (try H.session(h, child)).turn_id
    try Test.assert(child_turn.some?, "the child's turn is not running")
    H.close(a1)
    Task.sleep(250)
    a2 = try H.subscribe(h, parent)
    H.close(a2)
    Task.sleep(300)
    try Test.eq((try H.session(h, child)).turn_id, child_turn)
    a3 = try H.subscribe(h, parent)
    H.release(h)
    a3 = try H.until(a3, Protocol.EventKind.TurnFinished)
    H.close(a3)
    body = (try H.next_request(h)).body
    Test.assert(body.include?(ANSWER), "the child's answer never woke the parent: #{body}")
  end
end

# Detached work is exempt: a turn queued while no client was attached (the shape of `finn -p --detach`) keeps its
# subagents past the grace, even after a brief attach-and-send comes and goes. The sleeps wait out the grace.
def test_detached_work_survives_the_disconnect_grace() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse@hold", "text.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, disconnect_grace_ms: GRACE_MS)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    _ = try H.send(h, parent, "Go.")
    for _i in 1..3
      _ = try H.next_request(h)
    end

    # No client ever attached: past the grace, the child's turn is untouched.
    Task.sleep(PAST_MS)
    a = try H.subscribe(h, parent, some(0))
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a)).strip()
    child_turn = (try H.session(h, child)).turn_id
    try Test.assert(child_turn.some?, "the child's turn is not running")
    _ = try H.send(h, parent, "Also.")
    H.close(a)
    # The brief attach came and went; the detached turn still runs, so past the grace the child survives.
    Task.sleep(PAST_MS)
    try Test.eq((try H.session(h, child)).turn_id, child_turn)
    try Test.assert((try H.session(h, parent)).turn_id.some?, "the detached parent turn ended")
    H.release(h)
    H.release(h)
    _ = try H.idle(h, child)
    _ = try H.idle(h, parent)
    ok()
  end
end

# The subagents a detached turn starts outlive that turn: past the grace after it ended, the child still runs and
# its answer starts a turn of the parent instead of parking. A send to it from outside the detached work is
# refused, as any send past the grace is. The sleep waits out the grace.
def test_the_subagents_of_detached_work_outlive_its_turn() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "agent_retain.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(
    replies: replies,
    registry: some(with_spawn(calls)),
    approvals: false,
    disconnect_grace_ms: GRACE_MS,
    max_rounds: some(1),
  )

  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    # No client is attached now: this is detached work, and its turn ends right after the `agent` call.
    _ = try H.send(h, parent, "Delegate.")
    for _i in 1..2
      _ = try H.next_request(h)
    end

    _ = try H.idle(h, parent)
    child = (try host.retained.call())[0]
    Task.sleep(PAST_MS)
    try Test.assert((try H.session(h, child)).turn_id.some?, "the detached work's child was stopped")
    tools = retained_tools()
    sent = tools.send.run.call(
      retained_ctx(host, parent, h.work),
      try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Steer.\"}"),
    )

    try Test.assert(message_of(sent).include?("disconnect grace"), "a send past the grace was taken: #{sent}")
    H.release(h)
    body = (try H.next_request(h)).body
    try Test.assert(body.include?("[retained as #{child}]"), "the child's answer did not start a turn: #{body}")
    try Test.assert(not body.include?("Steer."), "the refused send reached a model")
    _ = try H.idle(h, parent)
    ok()
  end
end

# With the grace at 0 the disconnect rule is disabled: losing the last client stops nothing.
def test_no_disconnect_rule_when_the_grace_is_zero() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse@hold", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, disconnect_grace_ms: 0)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a)).strip()
    for _i in 1..3
      _ = try H.next_request(h)
    end

    child_turn = (try H.session(h, child)).turn_id
    H.close(a)
    # A wait past the default tick: with the rule disabled the child's turn is untouched.
    Task.sleep(PAST_MS)
    try Test.eq((try H.session(h, child)).turn_id, child_turn)
    H.release(h)
    H.release(h)
    _ = try H.idle(h, child)
    _ = try H.idle(h, parent)
    ok()
  end
end

# A child's completion that lands past the disconnect grace starts no turn of the parent's own: the answer parks
# (durable, the empty `turn_id` a client sees) and the next user message takes it. `max_rounds: 1` ends the parent's
# turn right after its call, so the wake finds it idle once the sweep stops the child's held turn.
def test_a_completion_past_the_disconnect_grace_parks_instead_of_starting_a_turn() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, disconnect_grace_ms: GRACE_MS, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a)).strip()
    for _i in 1..2
      _ = try H.next_request(h)
    end

    c = try H.subscribe(h, child)
    H.close(a)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "cancelled")
    _ = try parked(h, parent, "cancelled")
    try Test.eq((try H.session(h, parent)).turn_id, none)
    # The next user message takes the parked wake, so the answer is kept for whoever sends again.
    b = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Next.")
    b = try H.until(b, Protocol.EventKind.TurnFinished)
    H.close(b)
    body = (try H.next_request(h)).body
    try Test.assert(body.include?("cancelled"), "the parked completion never reached the parent: #{body}")
    H.release(h)
    ok()
  end
end

# Only subagent wakes park: an extension's wake past the grace starts a turn as before. The loaded child makes the
# sweep look at the session, so its presence is up to date; the sleep waits out the grace.
def test_an_extension_wake_past_the_grace_starts_a_turn() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse"]
  setup = H.Setup(
    replies: replies,
    registry: some(with_spawn(calls)),
    approvals: false,
    disconnect_grace_ms: GRACE_MS,
    max_rounds: some(1),
  )

  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try host.create.call(Core.NewChild())
    Task.sleep(PAST_MS)
    accepted = try host.send.call(parent, "A note.")
    try Test.assert(not accepted.turn_id.empty?, "the extension's wake parked")
    try Test.assert((try H.next_request(h)).body.include?("A note."), "the wake's turn did not read it")
    _ = try H.idle(h, parent)
    ok()
  end
end

# A child's own wakes follow its parent's presence, not the child's: with a client on the parent, a wake of the
# child that a client watched and left past the grace still starts its turn. The sleep waits out the grace.
def test_a_childs_own_wake_starts_a_turn_while_its_parent_is_watched() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "spawn.sse@hold", "text.sse"]
  setup = H.Setup(
    replies: replies,
    registry: some(with_spawn(calls)),
    approvals: false,
    disconnect_grace_ms: GRACE_MS,
    max_rounds: some(1),
  )

  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    child = try host.create.call(Core.NewChild())
    c = try H.subscribe(h, child)
    _ = try H.send(h, child, "Go.")
    _ = try H.next_request(h)
    # The client leaves while the child's turn runs, so the child's events after it find it gone.
    H.close(c)
    H.release(h)
    own = try host_of(calls)
    _ = try H.idle(h, child)
    Task.sleep(PAST_MS)
    accepted = try own.send.call(child, "A note.")
    try Test.assert(not accepted.turn_id.empty?, "the child's own wake parked while its parent is watched")
    try Test.assert((try H.next_request(h)).body.include?("A note."), "the wake's turn did not read it")
    _ = try H.idle(h, child)
    H.close(a)
    ok()
  end
end

# Past the disconnect grace, starting a subagent is refused with the disconnect named (and a retained child the
# sweep stopped is stopped, not deleted: its file and session stay); a send to the child, idle by then, is refused
# the same way, so no new subagent turn starts unattended.
def test_starting_a_subagent_past_the_disconnect_grace_is_refused() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, disconnect_grace_ms: GRACE_MS)

  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    started = try tools.agent.run.call(
      ctx,
      try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\", \"retain\": true}]}"),
    )

    child = started.split("\n")[0].split(" ")[0]
    _ = try H.next_request(h)
    c = try H.subscribe(h, child)
    H.close(a)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "cancelled")
    try Test.eq((try H.get(h, Protocol.session_path(child))).status, 200)
    try Test.assert(File.stat(H.session_file(h, child)).ok?, "the retained child's file is gone")
    refused = tools.agent.run.call(ctx, try JSON.parse("{\"tasks\": [{\"prompt\": \"Again.\", \"retain\": true}]}"))
    try Test.assert(message_of(refused).include?("disconnect grace"), "the start names no disconnect: #{refused}")
    sent = tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Again.\"}"))
    try Test.assert(message_of(sent).include?("disconnect grace"), "the send names no disconnect: #{sent}")
    try Test.eq((try H.session(h, child)).turn_id, none)
    _ = try H.idle(h, parent)
    H.release(h)
    ok()
  end
end

# The disconnect rule is the session's, not the child's retention: a follow-up that would start a turn on an idle
# child without `retain` is refused too. The sleep waits out the grace.
def test_an_idle_child_without_retain_is_not_sent_past_the_disconnect_grace() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, disconnect_grace_ms: GRACE_MS)

  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    child = try host.create.call(Core.NewChild())
    H.close(a)
    Task.sleep(PAST_MS)
    sent = retained_tools().send.run.call(
      retained_ctx(host, parent, h.work),
      try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Again.\"}"),
    )

    try Test.assert(message_of(sent).include?("disconnect grace"), "the send names no disconnect: #{sent}")
    Test.eq((try H.session(h, child)).turn_id, none)
  end
end

private

## The `agent` and `agent_send` tools on fresh tables.
struct Tools
  agent: Spec.Tool
  send: Spec.Tool
end

# The parent's session file once it holds a `parked` record naming `needle`: a parked wake is saved there, never in
# the history, so no event says that it arrived.
def parked(h: H.Harness, parent: String, needle: String) -> Result[String]
  text = ""
  for _i in 1..100
    text = try File.read_text(H.session_file(h, parent))
    return ok(text) if text.include?("\"parked\"") and text.include?(needle)

    Task.sleep(50)
  end

  error("no parked record names #{needle}: #{text}")
end

def retained_tools() -> Tools
  tools = Agents.tools(
    -> { [] },
    Agents.Limits(max: 0, timeout_ms: 0),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
  )

  Tools(agent: tools[0], send: tools[1])
end

def retained_ctx(host: Core.Host, session: String, root: String) -> Spec.Context
  Spec.Context(root: root, env: ->(_name: String) { error("no env") }, host: some(host), session: some(session))
end

# The host of a turn of `parent` with a client attached that leaves after it: the model calls `spawn`.
def host_of_after(h: H.Harness, parent: String, calls: Channel[Core.Call]) -> Result[Core.Host]
  b = try H.subscribe(h, parent)
  _ = try H.send(h, parent, "Ping.")
  b = try H.until(b, Protocol.EventKind.TurnFinished)
  H.close(b)
  host_of(calls)
end

def with_spawn(calls: Channel[Core.Call]) -> Core.Registry = Core.registry() |> Core.add_tool(spawn_tool(calls))

def spawn_tool(calls: Channel[Core.Call]) -> Core.Tool
  Core.Tool(
    name: "spawn",
    description: "Gives the test its call.",
    input_schema: JSON.object({"type": JSON.from("object")}),
    asks: false,
    run: ->(call: Core.Call) {
      _ = calls.send(call, 1000)
      ok("ok")
    },
    target: ->(_call: Core.Call) { ok("") },
  )
end

def host_of(calls: Channel[Core.Call]) -> Result[Core.Host] = (try calls.recv(5000)).host.to_result("no host")

def message_of[T](result: Result[T]) -> String
  case result
    ok(_) -> ""
    error(e) -> e.message
  end
end
