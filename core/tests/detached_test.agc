## Detached work and the disconnect grace: a send with `detach: true` (as `finn -p --detach` makes it) is exempt,
## and so are the subagents it reaches and the turns their answers start; a send without it never is, whoever was
## attached when it came. The grace is short here; a sleep that waits it out is the rule under test.

import Protocol from "pkg/protocol/protocol"
import Agents from "../src/ext/agents"
import Core from "../src/core"
import Spec from "../src/tools/spec"
import H from "support/harness"

# A short grace: the sweep ticks every 25 ms, so a wait of `PAST_MS` is past the grace and at least one tick.
GRACE_MS = 100

PAST_MS = 200

# Detached work is exempt: its turn keeps its subagents past the grace, even after a brief attach-and-send comes
# and goes. The sleeps wait out the grace.
def test_detached_work_survives_the_disconnect_grace() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse@hold", "text.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, disconnect_grace_ms: GRACE_MS)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    _ = try H.send_detached(h, parent, "Go.")
    for _i in 1..3
      _ = try H.next_request(h)
    end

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
    _ = try H.until_history(h, parent, ["[subagent #{child}]"])
    _ = try H.idle(h, parent)
    ok()
  end
end

# The subagents a detached turn starts outlive that turn: past the grace after it ended, the child still runs and
# its answer starts a detached turn of the parent instead of parking, whose own subagent outlives it too. A send to
# a child from outside the detached work is refused, as any send past the grace is. The sleeps wait out the grace.
def test_the_subagents_of_detached_work_outlive_its_turn() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "agent_retain.sse", "text.sse@hold", "agent_retain.sse", "text.sse@hold", "text.sse"]
  H.using(setup_of(replies, with_spawn(calls))) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.send_detached(h, parent, "Delegate.")
    for _i in 1..2
      _ = try H.next_request(h)
    end

    _ = try H.idle(h, parent)
    child = (try host.retained.call())[0]
    Task.sleep(PAST_MS)
    try Test.assert((try H.session(h, child)).turn_id.some?, "the detached work's child was stopped")
    sent = send_to(host, parent, h.work, child, "Steer.")
    try Test.assert(message_of(sent).include?("disconnect grace"), "a send past the grace was taken: #{sent}")
    H.release(h)
    body = (try H.next_request(h)).body
    try Test.assert(body.include?("[retained as #{child}]"), "the child's answer did not start a turn: #{body}")
    try Test.assert(not body.include?("Steer."), "the refused send reached a model")
    _ = try H.next_request(h)
    _ = try H.idle(h, parent)
    second = (try host.retained.call()).select { |id| id != child }[0]
    Task.sleep(PAST_MS)
    try Test.assert((try H.session(h, second)).turn_id.some?, "the answer's turn was not detached work")
    H.release(h)
    _ = try H.next_request(h)
    _ = try H.idle(h, parent)
    ok()
  end
end

# A send without `detach` is never detached work, even when no subscription has reached the server yet (a client
# that posts right after it opens its event stream): the subagents its turn starts stop past the grace.
def test_a_send_without_detach_is_not_detached_work() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "agent_retain.sse", "text.sse@hold", "text.sse"]
  H.using(setup_of(replies, with_spawn(calls))) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.send(h, parent, "Delegate.")
    for _i in 1..2
      _ = try H.next_request(h)
    end

    _ = try H.idle(h, parent)
    c = try H.subscribe(h, (try host.retained.call())[0])
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    H.release(h)
    Test.eq(H.stop_reason(c), "cancelled")
  end
end

# Only a send that reached the child keeps it for detached work: one the cap refused leaves it out, so a later
# send from attached work is stopped past the grace like any other.
def test_a_refused_send_of_detached_work_keeps_no_child() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse@hold", "text.sse@hold", "text.sse"]
  H.using(setup_of(replies, with_spawn(calls))) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.send_detached(h, parent, "Work.")
    _ = try H.next_request(h)
    child = try host.create.call(Core.NewChild())
    resuming: ATS[String, Bool] = ATS.new()
    resuming.put("$slot-held", true)
    send = capped_send(resuming)
    ctx = retained_ctx(host, parent, h.work)
    input = try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Start.\"}")
    refused = send.run.call(ctx, input)
    try Test.assert(message_of(refused).include?("at most 1"), "the send was not capped: #{refused}")
    H.release(h)
    _ = try H.idle(h, parent)
    resuming.delete("$slot-held")
    a = try H.subscribe(h, parent)
    _ = try send.run.call(ctx, input)
    _ = try H.next_request(h)
    c = try H.subscribe(h, child)
    H.close(a)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    H.release(h)
    Test.eq(H.stop_reason(c), "cancelled")
  end
end

# A steer that the child refuses (its running turn is not the one the steer names) queues nothing and keeps no child
# for the detached work that sent it, so the child's turn is stopped past the grace like any other.
def test_a_refused_steer_keeps_no_child() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  gate: Channel[Bool] = Channel.new(2)
  _ = gate.send(true, 0)
  replies = ["spawn.sse", "spawn.sse", "text.sse@hold"]
  H.using(setup_of(replies, Core.registry() |> Core.add_tool(spawn_tool(calls, some(gate))))) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    # The detached turn waits in its `spawn` call while the child runs.
    _ = try H.send_detached(h, parent, "Work.")
    _ = try H.next_request(h)
    _ = try calls.recv(5000)
    child = try host.create.call(Core.NewChild())
    _ = try H.send(h, child, "Go.")
    _ = try H.next_request(h)
    refused = try (try host.steer.to_result("no steer")).call(child, "Steer.", "an-earlier-turn")
    try Test.eq(refused.turn_id, "")
    _ = gate.send(true, 0)
    _ = try H.idle(h, parent)
    a = try H.subscribe(h, parent)
    c = try H.subscribe(h, child)
    H.close(a)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    H.release(h)
    Test.eq(H.stop_reason(c), "cancelled")
  end
end

# A steer that reaches a turn whose answer already woke the parent (its timeout claimed it first) keeps no child for
# the detached work that sent it, so the child's turn is stopped past the grace like any other.
def test_a_steer_into_an_answered_turn_keeps_no_child() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  gate: Channel[Bool] = Channel.new(2)
  _ = gate.send(true, 0)
  replies = ["spawn.sse", "spawn.sse", "text.sse@hold", "text.sse"]
  H.using(setup_of(replies, Core.registry() |> Core.add_tool(spawn_tool(calls, some(gate))))) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.send_detached(h, parent, "Work.")
    _ = try H.next_request(h)
    _ = try calls.recv(5000)
    child = try host.create.call(Core.NewChild())
    _ = try H.send(h, child, "Go.")
    _ = try H.next_request(h)
    turn = (try H.session(h, child)).turn_id.unwrap_or("")
    _ = try (try host.answer.to_result("no answer")).call(parent, child, turn, "Timed out.")
    steered = try (try host.steer.to_result("no steer")).call(child, "Steer.", turn)
    try Test.eq(steered.turn_id, turn)
    _ = gate.send(true, 0)
    c = try H.subscribe(h, child)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    H.release(h)
    try Test.eq(H.stop_reason(c), "cancelled")
    _ = try H.until_history(h, parent, ["Timed out."])
    _ = try H.idle(h, parent)
    ok()
  end
end

# A wake from a kept child's own extension is not its answer: the child stays kept past the grace, and only its
# answer lets it go. The sleeps wait out the grace.
def test_only_the_answer_of_a_kept_child_lets_it_go() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  gate: Channel[Bool] = Channel.new(2)
  _ = gate.send(true, 0)
  replies = ["spawn.sse", "agent_retain.sse", "spawn.sse", "text.sse", "text.sse"]
  H.using(setup_of(replies, Core.registry() |> Core.add_tool(spawn_tool(calls, some(gate))))) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.send_detached(h, parent, "Delegate.")
    for _i in 1..2
      _ = try H.next_request(h)
    end

    # The child's own handle, while its `spawn` call waits on the gate.
    own = try host_of(calls)
    child = (try host.retained.call())[0]
    _ = try H.idle(h, parent)
    Task.sleep(PAST_MS)
    _ = try own.send.call(parent, "A note.")
    try Test.assert((try H.next_request(h)).body.include?("A note."), "the note's turn did not read it")
    _ = try H.idle(h, parent)
    Task.sleep(PAST_MS)
    try Test.assert((try H.session(h, child)).turn_id.some?, "the note let the kept child go")
    _ = gate.send(true, 0)
    body = (try H.next_request(h)).body
    try Test.assert(body.include?("[retained as #{child}]"), "the child's answer did not start a turn: #{body}")
    _ = try H.idle(h, parent)
    ok()
  end
end

private

def setup_of(replies: List[String], registry: Core.Registry) -> H.Setup
  H.Setup(
    replies: replies,
    registry: some(registry),
    approvals: false,
    disconnect_grace_ms: GRACE_MS,
    max_rounds: some(1),
  )
end

# `agent_send` on fresh tables.
def send_to(host: Core.Host, parent: String, root: String, child: String, text: String) -> Result[String]
  input = try JSON.parse("{\"id\": \"#{child}\", \"text\": #{text.inspect}}")
  capped_send(ATS.new(), 0).run.call(retained_ctx(host, parent, root), input)
end

# `agent_send` with a cap of `max` (0: none), whose slots `resuming` holds.
def capped_send(resuming: ATS[String, Bool], max: Int = 1) -> Spec.Tool
  tools = Agents.tools(
    -> { [] },
    Agents.Limits(max: max, timeout_ms: 0),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
    [],
    some(resuming),
  )

  tools[1]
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

# A tool that gives the test its call, and with `gate` waits for a value of it before it answers.
def spawn_tool(calls: Channel[Core.Call], gate: Optional[Channel[Bool]] = none) -> Core.Tool
  Core.Tool(
    name: "spawn",
    description: "Gives the test its call.",
    input_schema: JSON.object({"type": JSON.from("object")}),
    asks: false,
    run: ->(call: Core.Call) {
      _ = calls.send(call, 1000)
      for waiting in option_list(gate)
        _ = waiting.recv(5000)
      end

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

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end
