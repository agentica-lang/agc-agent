## The built-in subagent tools (`agent`, `agent_send`, `agent_stop`): the wake of each answer, the roster and the
## provider and tool ceilings, the cap, the timeout, and the refused inputs. `max_rounds: 1` ends the parent's turn
## right after its call, so each wake starts a turn of its own and the fake's replies go out in a fixed order.

import Protocol from "pkg/protocol/protocol"
import Agents from "../src/ext/agents"
import Core from "../src/core"
import Spec from "../src/tools/spec"
import H from "support/harness"

ANSWER = "Hello! It's a pleasure to meet you."

FAIL_STOP = "fail-stop"
FAILED_TURN = "failed-turn"

HOLD_STOP = "hold-stop"

HOLD_STEER = "hold-steer"

SNAPSHOT_GONE = "snapshot-gone"
FAIL_SNAPSHOT_ONCE = "fail-snapshot-once"
FINISH_DURING_SEND = "finish-during-send"

# `agent` with two tasks answers at once with both ids, and each child's answer wakes the parent, under its name and
# with its id, so two children of one profile stay apart.
def test_agent_with_two_tasks_wakes_the_parent_with_both_answers() -> Result[Void]
  replies = ["agent_two.sse", "text.sse", "text.sse", "text.sse", "text.sse"]
  H.using(H.Setup(replies: replies, approvals: false, max_rounds: some(1))) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    H.close(a)
    ids = (try H.tool_output(a)).split("\n").map { |line| line.split(" ")[0] }
    try Test.eq(ids.size, 2)
    tags = ids.map { |id| "[subagent #{id}]" }
    texts = try H.until_history(h, parent, ["build (local/", "plan (local/"] + tags)
    Test.assert(texts.include?("#{ANSWER}"), "the wakes carried no answer")
  end
end

# A user profile runs on its own provider; a project profile stays on the session's.
def test_a_user_profile_runs_on_its_provider_and_a_project_profile_stays() -> Result[Void]
  try user_profile_runs_on_its_provider()
  project_profile_stays_on_the_sessions_provider()
end

def user_profile_runs_on_its_provider() -> Result[Void]
  replies = ["agent_other.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, providers: ["other"], approvals: false, profiles: true, max_rounds: some(1))
  H.using(setup) do |h|
    try write("#{h.base}/config/finn/profiles/fast.md", "---\ndescription: quick\nmodel: other/small\n---\n")
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    try Test.eq((try H.next_request(h)).path.start_with?("/other/"), true)
    body = (try H.next_request(h)).body
    Test.assert(body.include?("fast (other/small): end_turn"), "no headed answer on the profile's provider")
  end
end

def project_profile_stays_on_the_sessions_provider() -> Result[Void]
  replies = ["agent_other.sse", "text.sse", "text.sse"]
  setup = H.Setup(
    replies: replies,
    providers: ["other"],
    approvals: false,
    profiles: true,
    skills: true,
    max_rounds: some(1),
  )

  H.using(setup) do |h|
    dir = "#{h.work}/.finn/profiles"
    try write("#{dir}/fast.md", "---\ndescription: project model\nmodel: other/small\n---\n")
    parent = try H.new_session_in(h, h.work)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    try Test.eq((try H.next_request(h)).path.start_with?("/other/"), false)
    body = (try H.next_request(h)).body
    Test.assert(body.include?("fast (local/"), "no headed answer on the session's provider")
  end
end

# `agent` answers with the ids, and the child's answer wakes the parent once it is idle.
def test_agent_answers_with_the_ids_and_the_answer_wakes_the_parent() -> Result[Void]
  replies = ["agent_one.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    b = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(b)
    child = try child_from_file(h, parent)
    try Test.eq(started_source(b), "child:#{child}")
    try Test.eq((try H.get(h, Protocol.session_path(child))).status, 200)
    texts = (try H.session(h, parent)).history.map { |m| m.text }
    try Test.assert(texts.any? { |t| t.include?(ANSWER) }, "the wake carried no answer")
    Test.assert(texts.any? { |t| t.include?("build (local/") }, "the wake has no headed answer")
  end
end

# A stop of the parent's running turn stops the parent only: a background child's turn has its own lifecycle
# and runs on, finishes, and its wake parks for the next user message (the stop window does not restart the
# stopped parent), which then reads it. Both the parent's request after its call and the child's are held, so
# both turns still run when the stop lands.
def test_a_stop_of_the_running_parent_turn_does_not_stop_the_children() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse@hold", "text.sse"]
  H.using(H.Setup(replies: replies, approvals: false)) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a)).strip()
    for _i in 1..3
      _ = try H.next_request(h)
    end

    try Test.assert((try H.session(h, child)).turn_id.some?, "the child's turn is not running")
    c = try H.subscribe(h, child)
    try Test.eq((try H.post(h, Protocol.stop_path(parent), "{}")).status, 200)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    try Test.eq(H.stop_reason(a), "cancelled")
    try Test.assert((try H.session(h, child)).turn_id.some?, "the child's turn stopped with the parent")
    H.release(h)
    H.release(h)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "end_turn")
    a = try H.until(a, Protocol.EventKind.MessageQueued)
    try Test.eq((try H.session(h, parent)).turn_id, none)
    _ = try H.send(h, parent, "Continue.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(H.stop_reason(a), "end_turn")
    texts = (try H.session(h, parent)).history.map { |m| m.text }
    Test.assert(texts.any? { |t| t.include?(ANSWER) }, "the parked wake never reached the parent: #{texts}")
  end
end

# A child's timeout fires while the parent's turn still runs (the watcher armed its timer at the child's turn
# start), and its wake queues into the running parent turn. After a stop of the parent, the child runs on and
# its own timeout stops it instead: the timer runs in the watcher, so it outlives that turn.
def test_a_child_timeout_fires_while_the_parent_turn_runs() -> Result[Void]
  try timeout_while_parent_runs()
  stopped_parent_times_out_the_child()
end

def timeout_while_parent_runs() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@1500", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, subagent_timeout_ms: 200)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a)).strip()
    for _i in 1..3
      _ = try H.next_request(h)
    end

    c = try H.subscribe(h, child)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "cancelled")
    a = try H.until(a, Protocol.EventKind.MessageQueued)
    queued = case a.seen.last.event
      Protocol.Event.MessageQueued(message) -> message
      _ -> Protocol.MessageQueued(turn_id: "none", text: "")
    end

    try Test.assert(queued.text.include?("timed out after 200 ms"), "the wake names no timeout: #{queued.text}")
    try Test.eq(queued.turn_id, (try H.session(h, parent)).turn_id.unwrap_or(""))
    H.release(h)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    body = (try H.next_request(h)).body
    Test.assert(body.include?("timed out after 200 ms"), "the parent turn never read the timed-out wake")
  end
end

# A stop of the running parent turn does not cancel a timed child any more: the child runs on past it and its
# own timeout stops it, so the parked wake says timed out. This also proves the timer outlives the parent turn:
# it runs in the watcher, not in the turn task the stop cancelled.
def stopped_parent_times_out_the_child() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse@hold"]
  setup = H.Setup(replies: replies, approvals: false, subagent_timeout_ms: 200)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a)).strip()
    for _i in 1..3
      _ = try H.next_request(h)
    end

    c = try H.subscribe(h, child)
    try Test.eq((try H.post(h, Protocol.stop_path(parent), "{}")).status, 200)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    try Test.eq(H.stop_reason(a), "cancelled")
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "cancelled")
    a = try H.until(a, Protocol.EventKind.MessageQueued)
    H.close(a)
    queued = case a.seen.last.event
      Protocol.Event.MessageQueued(message) -> message
      _ -> Protocol.MessageQueued(turn_id: "none", text: "")
    end

    try Test.assert(
      queued.text.include?("timed out after 200 ms"),
      "the parked wake does not say timed out: #{queued.text}",
    )

    H.release(h)
    H.release(h)
    ok()
  end
end

# A stop of the parent's running turn leaves the child running, and `agent_stop` still reaches it from the
# idle parent: its turn ends cancelled and the parked wake says cancelled.
def test_a_stop_of_the_parent_turn_then_agent_stop_cancels_the_child() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse@hold"]
  H.using(H.Setup(replies: replies, approvals: false)) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a)).strip()
    for _i in 1..3
      _ = try H.next_request(h)
    end

    c = try H.subscribe(h, child)
    try Test.eq((try H.post(h, Protocol.stop_path(parent), "{}")).status, 200)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    try Test.eq(H.stop_reason(a), "cancelled")
    try Test.assert((try H.session(h, child)).turn_id.some?, "the child's turn stopped with the parent")
    stop_ans = try H.post(h, Protocol.stop_agent_path(parent, child), "")
    try Test.eq(stop_ans.status, 200)
    try Test.eq(Protocol.decode_stopped(stop_ans.text), ok(Protocol.Stopped(stopped: true)))
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "cancelled")
    a = try H.until(a, Protocol.EventKind.MessageQueued)
    H.close(a)
    queued = case a.seen.last.event
      Protocol.Event.MessageQueued(message) -> message
      _ -> Protocol.MessageQueued(turn_id: "none", text: "")
    end

    try Test.assert(queued.text.include?("cancelled"), "the parked wake does not say cancelled: #{queued.text}")
    H.release(h)
    H.release(h)
    ok()
  end
end

# A retained child is a background child like any other for a parent stop: it runs on, finishes, and its wake
# parks with its retained tag, until the next user message.
def test_a_stop_of_the_running_parent_turn_does_not_stop_a_retained_child() -> Result[Void]
  replies = ["agent_retain.sse", "text.sse@hold", "text.sse@hold", "text.sse"]
  H.using(H.Setup(replies: replies, approvals: false)) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(a)).strip().split(" ")[0]
    for _i in 1..3
      _ = try H.next_request(h)
    end

    try Test.assert((try H.session(h, child)).turn_id.some?, "the retained child's turn is not running")
    c = try H.subscribe(h, child)
    try Test.eq((try H.post(h, Protocol.stop_path(parent), "{}")).status, 200)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    try Test.eq(H.stop_reason(a), "cancelled")
    try Test.assert((try H.session(h, child)).turn_id.some?, "the retained child's turn stopped with the parent")
    H.release(h)
    H.release(h)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "end_turn")
    a = try H.until(a, Protocol.EventKind.MessageQueued)
    try Test.eq((try H.session(h, parent)).turn_id, none)
    H.close(a)
    queued = case a.seen.last.event
      Protocol.Event.MessageQueued(message) -> message
      _ -> Protocol.MessageQueued(turn_id: "none", text: "")
    end

    try Test.assert(queued.text.include?(ANSWER), "the parked wake carries no answer: #{queued.text}")
    Test.assert(queued.text.include?("[retained as #{child}]"), "the wake is not the retained child's: #{queued.text}")
  end
end

# A child that asks an approval after its parent's turn was stopped (the parent still running when the
# child's reply was held, stopped, then let go to ask): the ask reaches the parent's stream stamped with
# the child, is answered on the parent's route by its full id, and the child proceeds and completes; the
# child's usage lands in the parent's session sums. The held replies are let go in arrival order (the
# stopped parent's first, then the child's), so the ask lands after the stop, not before it.
def test_a_child_ask_after_the_parent_stop_is_answered_on_the_parent_route() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "bash_rm.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    host = try host_of(calls)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    _ = try H.send(h, parent, "Again.")
    _ = try H.next_request(h)
    child = try host.create.call(Core.NewChild())
    try File.write_text("#{h.work}/open.txt", "gone\n")
    _ = try host.send.call(child, "Remove it.")
    _ = try H.next_request(h)
    try Test.eq((try H.post(h, Protocol.stop_path(parent), "{}")).status, 200)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    try Test.eq(H.stop_reason(a), "cancelled")
    try Test.assert((try H.session(h, child)).turn_id.some?, "the child's turn stopped with the parent")
    H.release(h)
    H.release(h)
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    ask = try H.approval(a)
    try Test.eq(ask.session, some(child))
    try Test.assert(ask.approval_id.start_with?(child), "the ask is not owner-bound: #{ask.approval_id}")
    before = (try H.session(h, parent)).usage.map { |u| u.output }.unwrap_or(0)
    try Test.eq((try H.approve(h, parent, ask.approval_id, Protocol.Decision.Allow)).status, 200)
    _ = try H.idle(h, child)
    try Test.assert(not File.stat("#{h.work}/open.txt").ok?, "the allowed rm did not run")
    after = (try H.session(h, parent)).usage.map { |u| u.output }.unwrap_or(0)
    H.close(a)
    Test.assert(after > before, "the child's usage never landed in the parent sums: #{before} -> #{after}")
  end
end

# A watch for `turn_started` registered while the turn already runs is given that turn's start at once, to
# that watcher alone: the tool below starts a held child turn with no watch in place, then watches it, and
# the synthetic start names the running turn exactly once.
def test_a_watch_registered_while_a_turn_runs_gets_its_start_at_once() -> Result[Void]
  started: Channel[String] = Channel.new(4)
  replies = ["spawn.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_watching_spawn(started)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Spawn.")
    a = try H.until(a, Protocol.EventKind.ToolFinished)
    H.close(a)
    child = (try H.tool_output(a)).strip()
    got = try started.recv(5000)
    running = (try H.session(h, child)).turn_id.unwrap_or("")
    try Test.assert(not running.empty?, "the child's turn is not running")
    try Test.eq(got, "turn_started:#{running}:#{(try H.session(h, parent)).model}:local")
    try Test.assert(not started.recv(0).ok?, "the start was delivered twice")
    H.release(h)
    _ = try H.idle(h, child)
    ok()
  end
end

# A timed-out child stops its turn, and its wake holds the part of the answer there is. The child's reply is
# delayed past the timeout, so no test waits for anything.
def test_a_timeout_stops_the_child_turn_and_keeps_a_partial_answer() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@1500", "text.sse"]
  setup = H.Setup(replies: replies, approvals: false, subagent_timeout_ms: 500, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    body = (try H.next_request(h)).body
    Test.assert(body.include?("timed out after 500 ms"), "the wake names no timeout")
  end
end

# The wake of a child whose turn failed says why, and that the child works no more.
def test_a_failed_child_turn_wakes_the_parent_with_its_error() -> Result[Void]
  setup = H.Setup(
    replies: ["agent_one.sse", "400:bad_request.json", "text.sse"],
    approvals: false,
    max_rounds: some(1),
  )

  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    texts = (try H.session(h, parent)).history.map { |m| m.text }
    wake = texts.select { |t| t.include?("[subagent ") }.join("\n")
    try Test.assert(wake.include?("(llm.invalid_request: "), "the wake names no error: #{wake}")
    Test.assert(wake.include?("The subagent is idle"), "the wake does not say that the child ended: #{wake}")
  end
end

# Refused inputs fail the call, not the turn: no task, an unknown profile, and a stranger's id.
def test_refused_inputs_fail_the_call() -> Result[Void]
  try refused_input("agent_bad_tasks.sse", "agent needs at least one task")
  try refused_input("agent_bad_profile.sse", "unknown profile")
  try refused_input("send_unknown.sse", "no child session")
  refused_input("stop_unknown.sse", "no child session")
end

def refused_input(fixture: String, complaint: String) -> Result[Void]
  H.using(H.Setup(replies: [fixture, "text.sse"], approvals: false)) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    Test.assert((try H.next_request(h)).body.include?(complaint), "no refusal of #{fixture}")
  end
end

# An async batch that does not fit the cap starts nothing, so no started id is ever lost and no unknown child is
# left running.
def test_async_batch_over_cap_starts_nothing() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    host = try host_of(calls)
    turns: ATS[String, String] = ATS.new()
    wakes: ATS[String, String] = ATS.new()
    locks: ATS[String, Bool] = ATS.new()
    names: ATS[String, String] = ATS.new()
    roster: Fn[List[Agents.Profile]] = -> { [] }
    limits = Agents.Limits(max: 1, timeout_ms: 0)
    tools = Agents.tools(
      roster,
      limits,
      turns,
      wakes,
      names,
      locks,
      Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
    )

    ctx = Spec.Context(
      root: h.work,
      env: ->(_name: String) { error("no env") },
      host: some(host),
      session: some(parent),
    )

    input = try JSON.parse("{\"tasks\": [{\"prompt\": \"One.\"}, {\"prompt\": \"Two.\"}]}")
    result = tools[0].run.call(ctx, input)
    case result
      ok(_) -> return error("an over-cap async batch started")
      error(e) -> try Test.assert(e.message.include?("at most 1"), "no cap: #{e.message}")
    end

    Test.assert(turns.keys().empty?, "an over-cap batch left a turn behind")
  end
end

# An empty profile means the session's own: `agent: ""` starts a child instead of refusing it.
def test_empty_profile_means_the_sessions_own() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    host = try host_of(calls)
    turns: ATS[String, String] = ATS.new()
    wakes: ATS[String, String] = ATS.new()
    locks: ATS[String, Bool] = ATS.new()
    names: ATS[String, String] = ATS.new()
    roster: Fn[List[Agents.Profile]] = -> { [] }
    limits = Agents.Limits(max: 0, timeout_ms: 0)
    tools = Agents.tools(
      roster,
      limits,
      turns,
      wakes,
      names,
      locks,
      Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
    )

    ctx = Spec.Context(
      root: h.work,
      env: ->(_name: String) { error("no env") },
      host: some(host),
      session: some(parent),
    )

    input = try JSON.parse("{\"tasks\": [{\"agent\": \"\", \"prompt\": \"Say hi.\"}]}")
    child = (try tools[0].run.call(ctx, input)).strip()
    Test.eq(names.get(child).unwrap_or(""), "build")
  end
end

# A child cannot start a grandchild: its handle refuses, so no waiter is ever needed past one level.
def test_a_child_cannot_start_a_grandchild() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(8)
  replies = ["spawn.sse", "text.sse", "spawn.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    host = try host_of(calls)
    child = try host.create.call(Core.NewChild())
    c = try H.subscribe(h, child)
    _ = try host.send.call(child, "Go.")
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    child_call = try calls.recv(5000)
    child_host = try host_of_call(child_call)
    refused = child_host.create.call(Core.NewChild())
    case refused
      ok(_) -> Test.assert(false, "a grandchild started")
      error(e) -> Test.assert(e.kind == Protocol.KIND_INVALID, "wrong kind: #{e.kind}")
    end
  end
end

# The child's provider request hides the subagent tools while the parent's offers them: the handle's grandchild
# refusal alone cannot prove the schema is not offered. The child runs on `other`, so its request is the one to
# `/other/`, found by path rather than by arrival order.
def test_child_request_hides_subagent_tools() -> Result[Void]
  replies = ["agent_other.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, providers: ["other"], approvals: false, profiles: true, max_rounds: some(1))
  H.using(setup) do |h|
    try write("#{h.base}/config/finn/profiles/fast.md", "---\ndescription: quick\nmodel: other/small\n---\n")
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    first = try H.next_request(h)
    second = try H.next_request(h)
    third = try H.next_request(h)
    seen = [first, second, third]
    parents = seen.select { |r| not r.path.start_with?("/other/") }
    children = seen.select { |r| r.path.start_with?("/other/") }
    try Test.eq(children.size, 1)
    try Test.eq(parents.size, 2)
    for request in parents
      offered = tool_names(request.body)
      try Test.assert(offered.include?("agent"), "the parent request hides agent: #{offered.join(", ")}")
      try Test.assert(offered.include?("agent_send"), "the parent request hides agent_send")
      try Test.assert(offered.include?("agent_stop"), "the parent request hides agent_stop")
      try Test.assert(offered.include?("agent_list"), "the parent request hides agent_list")
      try Test.assert(offered.include?("agent_delete"), "the parent request hides agent_delete")
    end

    # The system prompt teaches the native tools, which run in the background, over an external agent program.
    messages = try JSON.get(try JSON.parse(parents[0].body), "messages")
    system = try JSON.string(try JSON.get(try JSON.at(messages, 0), "content"))
    for taught in ["never an external agent program", "ask before you use a different model", "in the background"]
      try Test.assert(system.include?(taught), "the system prompt does not say #{taught.inspect}")
    end

    child_tools = tool_names(children[0].body)
    try Test.assert(not child_tools.include?("agent"), "the child request offers agent: #{child_tools.join(", ")}")
    try Test.assert(not child_tools.include?("agent_send"), "the child request offers agent_send")
    try Test.assert(not child_tools.include?("agent_stop"), "the child request offers agent_stop")
    try Test.assert(not child_tools.include?("agent_list"), "the child request offers agent_list")
    try Test.assert(not child_tools.include?("agent_delete"), "the child request offers agent_delete")
    Test.assert(not child_tools.empty?, "the child request offers no tools at all")
  end
end

# A child whose turn has ended since frees its cap slot at once: the cap counts running turns, not table entries,
# so a turn whose finish never came still lets the parent launch again. The stub host's child is always idle, so
# its expected turn is stale by definition.
def test_an_idle_child_with_an_expected_turn_frees_its_cap_slot() -> Result[Void]
  turns: ATS[String, String] = ATS.new()
  wakes: ATS[String, String] = ATS.new()
  locks: ATS[String, Bool] = ATS.new()
  names: ATS[String, String] = ATS.new()
  turns.put("child-1", "turn-1")
  roster: Fn[List[Agents.Profile]] = -> { [] }
  tools = Agents.tools(
    roster,
    Agents.Limits(max: 1, timeout_ms: 0),
    turns,
    wakes,
    names,
    locks,
    Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
  )

  ctx = Spec.Context(
    root: "/tmp",
    env: ->(_name: String) { error("no env") },
    host: some(stub_host()),
    session: some("parent"),
  )

  input = try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\"}]}")
  case tools[0].run.call(ctx, input)
    ok(_) -> return error("the stubbed create should fail")
    error(e) ->
      try Test.assert(not e.message.include?("at most 1"), "an idle child still holds its cap slot: #{e.message}")
  end

  Test.assert(turns.keys().empty?, "an idle child keeps its expected turn")
end

# `wait` is gone: a call that still sends it, true or false, is refused before any child starts or any send runs.
def test_wait_is_refused_before_any_child_starts() -> Result[Void]
  setup = immediate()
  for wait in ["true", "false"]
    start = try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\"}], \"wait\": #{wait}}")
    try refused_wait(setup.tools[0].run.call(setup.ctx, start), "agent")
    again = try JSON.parse("{\"id\": \"child-1\", \"text\": \"Again.\", \"wait\": #{wait}}")
    try refused_wait(setup.tools[1].run.call(setup.ctx, again), "agent_send")
  end

  try Test.assert(setup.names.keys().empty?, "a refused call named a child")
  try Test.assert(setup.turns.keys().empty?, "a refused call started a turn")
  Test.assert(not setup.woken.recv(100).ok?, "a refused call woke the session")
end

# An async `agent` start whose child finishes before the wake is registered still wakes the parent exactly once:
# the send fires `turn_finished` at once, the wake carries the headed answer to the real parent, and a duplicate
# or stale turn after it wakes nothing and leaves no turn, waiter or wake behind.
def test_async_start_with_immediate_completion_wakes_once() -> Result[Void]
  setup = immediate()
  input = try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\"}]}")
  try Test.eq(try setup.tools[0].run.call(setup.ctx, input), "child-1")
  check_immediate_wake(setup)
end

# An async `agent_send` whose child finishes before the post-send snapshot still wakes the parent exactly once:
# the send fires `turn_finished` at once, the wake carries the headed answer to the real parent, and a duplicate
# or stale turn after it wakes nothing and leaves no turn, waiter or wake behind.
def test_async_send_with_immediate_completion_wakes_once() -> Result[Void]
  setup = immediate()
  # A follow-up to a child the first call started keeps its recorded display name.
  setup.names.put("child-1", "build")
  input = try JSON.parse("{\"id\": \"child-1\", \"text\": \"Again.\"}")
  try Test.eq(try setup.tools[1].run.call(setup.ctx, input), "child-1")
  check_immediate_wake(setup)
end

private

## A wake the immediate stub host recorded: the session it woke and the text it carried.
struct Woke
  id: String
  text: String
end

## Everything an immediate-completion run needs: the channels the stub host fires and records on, the handle, the
## subagent tables, the tools and the context of the parent.
struct Immediate
  handlers: Channel[Fn[Spec.Seen, Void]]
  woken: Channel[Woke]
  host: Spec.Host
  turns: ATS[String, String]
  wakes: ATS[String, String]
  names: ATS[String, String]
  locks: ATS[String, Bool]
  saving: Agents.Saving
  tools: List[Spec.Tool]
  ctx: Spec.Context
end

struct TimingRig
  rig: Immediate
  stops: Channel[String]
  running: ATS[String, String]
  ## The turn each steer queued into.
  steers: Channel[String]
  snapshot_failed: Channel[Bool]
end

def child_session(seen: H.Seen) -> Optional[String]
  case seen.event
    Protocol.Event.ToolStarted(started) -> started.session
    Protocol.Event.ToolFinished(done) -> done.session
    Protocol.Event.Usage(usage) -> usage.session
    _ -> none
  end
end

# The child id the parent's file names besides its own: the forwarded events carry it.
def child_from_file(h: H.Harness, parent: String) -> Result[String]
  text = try File.read_text(H.session_file(h, parent))
  for piece in text.split("\"")
    return ok(piece) if piece.start_with?("s") and piece.include?("-") and piece.length < 20 and piece != parent
  end

  error("the parent's file names no child")
end

def refused_wait(result: Result[String], tool: String) -> Result[Void]
  case result
    ok(text) -> error("#{tool} ran with `wait`: #{text}")
    error(e) -> Test.assert(e.message.include?("#{tool} takes no `wait`"), "not a `wait` refusal: #{e.message}")
  end
end

def started_source(sub: H.Sub) -> String
  sources: List[String] = []
  for seen in sub.seen
    case seen.event
      Protocol.Event.TurnStarted(started) -> sources = sources.push(started.source.unwrap_or("user"))
      _ -> nil
    end
  end

  return "" if sources.empty?

  sources.last
end

def with_spawn(calls: Channel[Core.Call]) -> Core.Registry = Core.registry() |> Core.add_tool(spawn_tool(calls))

def with_watching_spawn(started: Channel[String]) -> Core.Registry
  Core.registry() |> Core.add_tool(watching_spawn_tool(started))
end

# Starts a child turn with no watch in place, then watches it for `turn_started`, reporting each start and
# its turn id to the test.
def watching_spawn_tool(started: Channel[String]) -> Core.Tool
  Core.Tool(
    name: "spawn",
    description: "Gives the test its call.",
    input_schema: JSON.object({"type": JSON.from("object")}),
    asks: false,
    run: ->(call: Core.Call) {
      host = try host_of_call(call)
      child = try host.create.call(Core.NewChild())
      _ = try host.send.call(child, "Say hi.")
      try host.watch.call(
        child,
        ["turn_started"],
        ->(seen: Spec.Seen) {
          turn = JSON.string(JSON.get(seen.data, "turn_id").unwrap_or(JSON.from(""))).unwrap_or("")
          model = JSON.string(JSON.get(seen.data, "model").unwrap_or(JSON.from(""))).unwrap_or("")
          provider = JSON.string(JSON.get(seen.data, "provider").unwrap_or(JSON.from(""))).unwrap_or("")
          _ = started.send("#{seen.name}:#{turn}:#{model}:#{provider}", 1000)
        },
      )

      ok(child)
    },
    target: ->(_call: Core.Call) { ok("") },
  )
end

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

def host_of(calls: Channel[Core.Call]) -> Result[Core.Host]
  call = try calls.recv(5000)
  host_of_call(call)
end

def host_of_call(call: Core.Call) -> Result[Core.Host] = call.host.to_result("the call has no host")

# The tool names a provider request offers, in either wire shape.
def tool_names(body: String) -> List[String]
  json = JSON.parse(body).unwrap_or(JSON.object({}))
  listed: List[JSON.Value] = JSON.list(JSON.get(json, "tools").unwrap_or(JSON.array([]))).unwrap_or([])
  listed.map { |tool| tool_name(tool) }
end

def tool_name(tool: JSON.Value) -> String
  case JSON.get(tool, "name")
    ok(name) -> return JSON.string(name).unwrap_or("")
    error(_) -> nil
  end

  case JSON.get(tool, "function")
    ok(function) -> JSON.string(JSON.get(function, "name").unwrap_or(JSON.from(""))).unwrap_or("")
    error(_) -> ""
  end
end

def write(path: String, text: String) -> Result[Void]
  try mkdirs(path.slice(0, path.length - path.split("/").last.length - 1))
  File.write_text(path, text)
end

def mkdirs(dir: String) -> Result[Void]
  return ok() if File.stat(dir).ok?

  try mkdirs(dir.slice(0, dir.length - dir.split("/").last.length - 1))
  Dir.mkdir(dir)
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

# A session handle whose child is always idle: its snapshots show no running turn.
def stub_host() -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { error("no child starts here") },
    send: ->(_id: String, _text: String) { error("no child sends here") },
    stop: ->(_id: String) { error("no child stops here") },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) { ok(idle_session(id)) },
    watch: ->(_id: String, _names: List[String], _handler: Fn[Spec.Seen, Void]) { ok() },
    retained: -> { ok([]) },
  )
end

def idle_session(id: String) -> Protocol.Session
  Protocol.Session(
    id: id,
    cwd: "/tmp",
    model: "m",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
  )
end

def immediate() -> Immediate
  handlers: Channel[Fn[Spec.Seen, Void]] = Channel.new(1)
  woken: Channel[Woke] = Channel.new(4)
  host = immediate_host(handlers, woken)
  turns: ATS[String, String] = ATS.new()
  wakes: ATS[String, String] = ATS.new()
  locks: ATS[String, Bool] = ATS.new()
  names: ATS[String, String] = ATS.new()
  saving = Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new(), tracked_at: some(ATS.new()))

  tools = Agents.tools(-> { [] }, Agents.Limits(max: 0, timeout_ms: 0), turns, wakes, names, locks, saving)

  ctx = Spec.Context(
    root: "/tmp",
    env: ->(_name: String) { error("no env") },
    host: some(host),
    session: some("parent"),
  )

  Immediate(
    handlers: handlers,
    woken: woken,
    host: host,
    turns: turns,
    wakes: wakes,
    locks: locks,
    names: names,
    saving: saving,
    tools: tools,
    ctx: ctx,
  )
end

# Everything a scripted run needs: the same tables, tools and context as `immediate`, on the given handle.
def rig_on(
  handlers: Channel[Fn[Spec.Seen, Void]],
  woken: Channel[Woke],
  host: Spec.Host,
  timeout_ms: Int = 0,
) -> Immediate
  turns: ATS[String, String] = ATS.new()
  wakes: ATS[String, String] = ATS.new()
  locks: ATS[String, Bool] = ATS.new()
  names: ATS[String, String] = ATS.new()
  saving = Agents.Saving(
    port: none,
    wanted: ATS.new(),
    timers: ATS.new(),
    steered: some(ATS.new()),
    claimed: some(ATS.new()),
    tracked_at: some(ATS.new()),
  )

  tools = Agents.tools(-> { [] }, Agents.Limits(max: 0, timeout_ms: timeout_ms), turns, wakes, names, locks, saving)

  ctx = Spec.Context(
    root: "/tmp",
    env: ->(_name: String) { error("no env") },
    host: some(host),
    session: some("parent"),
  )

  Immediate(
    handlers: handlers,
    woken: woken,
    host: host,
    turns: turns,
    wakes: wakes,
    locks: locks,
    names: names,
    saving: saving,
    tools: tools,
    ctx: ctx,
  )
end

# A child that runs a second turn while its first turn's finish is still on its way: `send` fires the stale
# `turn_finished` before it answers, and answers with the live turn the snapshot already shows.
def stale_race() -> Immediate
  handlers: Channel[Fn[Spec.Seen, Void]] = Channel.new(1)
  woken: Channel[Woke] = Channel.new(4)
  rig_on(handlers, woken, stale_host(handlers, woken))
end

def stale_host(handlers: Channel[Fn[Spec.Seen, Void]], woken: Channel[Woke]) -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { ok("child-1") },
    send: ->(id: String, text: String) {
      if id == "child-1"
        fire_now(handlers, id, "turn-1")
        return ok(Protocol.MessageAccepted(turn_id: "turn-2"))
      end

      _ = woken.send(Woke(id: id, text: text), 1000)
      ok(Protocol.MessageAccepted(turn_id: "wake-turn"))
    },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return ok(running_child(id, "turn-2")) if id == "child-1"

      ok(immediate_parent(id))
    },
    watch: ->(_id: String, _names: List[String], handler: Fn[Spec.Seen, Void]) {
      _ = handlers.send(handler, 0)
      ok()
    },
    retained: -> { ok([]) },
  )
end

def running_child(id: String, turn: String) -> Protocol.Session
  Protocol.Session(
    id: id,
    cwd: "/tmp",
    model: "m",
    last_event_id: 0,
    turn_id: some(turn),
    turn_from_event_id: none,
    pending_approvals: [],
    history: [Protocol.Message(role: Protocol.Role.Assistant, text: ANSWER)],
    provider: "local",
  )
end

# A child whose send always fails while its snapshot still shows a live turn.
def failing_setup() -> Immediate
  handlers: Channel[Fn[Spec.Seen, Void]] = Channel.new(1)
  woken: Channel[Woke] = Channel.new(4)
  rig_on(handlers, woken, failing_host())
end

def failing_host() -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { ok("child-1") },
    send: ->(_id: String, _text: String) { error("the child is busy") },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return ok(running_child(id, "turn-2")) if id == "child-1"

      ok(immediate_parent(id))
    },
    watch: ->(_id: String, _names: List[String], _handler: Fn[Spec.Seen, Void]) { ok() },
    retained: -> { ok([]) },
  )
end

def hung_host(handlers: Channel[Fn[Spec.Seen, Void]], woken: Channel[Woke]) -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { ok("child-1") },
    send: ->(id: String, text: String) {
      if id == "child-1"
        fire_now(handlers, id, "turn-1")
        return ok(Protocol.MessageAccepted(turn_id: "turn-2"))
      end

      _ = woken.send(Woke(id: id, text: text), 1000)
      ok(Protocol.MessageAccepted(turn_id: "wake-turn"))
    },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return ok(immediate_child(id)) if id == "child-1"

      ok(immediate_parent(id))
    },
    watch: ->(_id: String, _names: List[String], handler: Fn[Spec.Seen, Void]) {
      _ = handlers.send(handler, 0)
      ok()
    },
    retained: -> { ok([]) },
  )
end

# A child whose wake is consumed mid-send, as a late turn once did: the send answers with the live turn anyway.
def steal_host(handlers: Channel[Fn[Spec.Seen, Void]], woken: Channel[Woke], wakes: ATS[String, String]) -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { ok("child-1") },
    send: ->(id: String, text: String) {
      if id == "child-1"
        wakes.delete(id)
        return ok(Protocol.MessageAccepted(turn_id: "turn-2"))
      end

      _ = woken.send(Woke(id: id, text: text), 1000)
      ok(Protocol.MessageAccepted(turn_id: "wake-turn"))
    },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return ok(running_child(id, "turn-2")) if id == "child-1"

      ok(immediate_parent(id))
    },
    watch: ->(_id: String, _names: List[String], handler: Fn[Spec.Seen, Void]) {
      _ = handlers.send(handler, 0)
      ok()
    },
    retained: -> { ok([]) },
  )
end

# A child the test drives by hand: `send` answers with the running turn but fires nothing.
def manual_host(handlers: Channel[Fn[Spec.Seen, Void]], woken: Channel[Woke]) -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { ok("child-1") },
    send: ->(id: String, text: String) {
      return ok(Protocol.MessageAccepted(turn_id: "turn-1")) if id == "child-1"

      _ = woken.send(Woke(id: id, text: text), 1000)
      ok(Protocol.MessageAccepted(turn_id: "wake-turn"))
    },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return ok(running_child(id, "turn-1")) if id == "child-1"

      ok(immediate_parent(id))
    },
    watch: ->(_id: String, _names: List[String], handler: Fn[Spec.Seen, Void]) {
      _ = handlers.send(handler, 0)
      ok()
    },
    retained: -> { ok([]) },
  )
end

# A session handle whose child finishes at once: `send` fires the watcher's `turn_finished` before it answers, so
# the completion lands before the wake is registered and the post-send snapshot already shows an idle child with
# its answer. A `send` to any other id records the parent's wake. The first watcher wins, as `watch` promises.
def immediate_host(handlers: Channel[Fn[Spec.Seen, Void]], woken: Channel[Woke]) -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { ok("child-1") },
    send: ->(id: String, text: String) {
      if id == "child-1"
        fire_now(handlers, id, "turn-1")
        return ok(Protocol.MessageAccepted(turn_id: "turn-1"))
      end

      _ = woken.send(Woke(id: id, text: text), 1000)
      ok(Protocol.MessageAccepted(turn_id: "wake-turn"))
    },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return ok(immediate_child(id)) if id == "child-1"

      ok(immediate_parent(id))
    },
    watch: ->(_id: String, _names: List[String], handler: Fn[Spec.Seen, Void]) {
      _ = handlers.send(handler, 0)
      ok()
    },
    retained: -> { ok([]) },
  )
end

def immediate_child(id: String) -> Protocol.Session
  Protocol.Session(
    id: id,
    cwd: "/tmp",
    model: "m",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [Protocol.Message(role: Protocol.Role.Assistant, text: ANSWER)],
    provider: "local",
  )
end

def immediate_parent(id: String) -> Protocol.Session
  Protocol.Session(
    id: id,
    cwd: "/tmp",
    model: "m",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
    provider: "local",
  )
end

def finish_seen(child: String, turn: String) -> Spec.Seen
  Spec.Seen(
    session: child,
    root: "/tmp",
    name: "turn_finished",
    data: JSON.object({"turn_id": JSON.from(turn), "stop_reason": JSON.from("end_turn")}),
    parent: none,
  )
end

def started_seen(child: String, turn: String) -> Spec.Seen
  Spec.Seen(
    session: child,
    root: "/tmp",
    name: "turn_started",
    data: JSON.object({"turn_id": JSON.from(turn)}),
    parent: none,
  )
end

# Fires the watcher kept for `child` with its `turn_started`, keeping it for the next fire: a real session emits
# it as the turn starts, and the watcher arms the subagent timeout from it.
def fire_started(handlers: Channel[Fn[Spec.Seen, Void]], child: String, turn: String) -> Void
  case handlers.recv(0)
    ok(handler) ->
      _ = handlers.send(handler, 1000)
      handler.call(started_seen(child, turn))
    error(_) -> nil
  end
end

# Waits until no timer entry or tracking moment remains: a timer that ended its turn exits on
# its next slice, which a finish can come before, so draining is waited on, never slept past blindly.
def wait_timers_drained(saving: Agents.Saving) -> Void
  waited = 0
  while waited < 5000
    drained = saving.timers.keys().empty? and saving.tracked_at.unwrap!.keys().empty?

    break if drained

    Task.sleep(5)
    waited = waited + 5
  end
end

# Fires the watcher kept for `child` with its `turn_finished`, keeping it for the next fire.
def fire_now(handlers: Channel[Fn[Spec.Seen, Void]], child: String, turn: String) -> Void
  case handlers.recv(0)
    ok(handler) ->
      _ = handlers.send(handler, 1000)
      handler.call(finish_seen(child, turn))
    error(_) -> nil
  end
end

# A child whose observer finish lands while the reconciling send delivers its wake: `send` answers with the
# accepted turn but fires nothing, the snapshot is idle with an answer, and the first parent wake re-fires the
# observer's finish for the same turn, so both paths claim the same owed wake.
def racing_setup() -> Immediate
  handlers: Channel[Fn[Spec.Seen, Void]] = Channel.new(1)
  woken: Channel[Woke] = Channel.new(4)
  fired: ATS[String, Bool] = ATS.new()
  rig_on(handlers, woken, racing_host(handlers, woken, fired))
end

def racing_host(handlers: Channel[Fn[Spec.Seen, Void]], woken: Channel[Woke], fired: ATS[String, Bool]) -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { ok("child-1") },
    send: ->(id: String, text: String) {
      return ok(Protocol.MessageAccepted(turn_id: "turn-1")) if id == "child-1"

      # The reconciling send delivers the wake here; the same turn's finish lands mid-delivery. Only the first
      # wake re-fires: the loser of the claim finds nothing owed.
      if fired.put_new("once", true)
        fire_now(handlers, "child-1", "turn-1")
      end

      _ = woken.send(Woke(id: id, text: text), 1000)
      ok(Protocol.MessageAccepted(turn_id: "wake-turn"))
    },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return ok(immediate_child(id)) if id == "child-1"

      ok(immediate_parent(id))
    },
    watch: ->(_id: String, _names: List[String], handler: Fn[Spec.Seen, Void]) {
      _ = handlers.send(handler, 0)
      ok()
    },
    retained: -> { ok([]) },
  )
end

# One wake to the real parent with the headed answer, and nothing after: neither a duplicate of its turn nor a
# stale turn wakes again, and no turn, waiter or wake is left behind. The async child stays open, so its display
# name stays by design.
def check_immediate_wake(setup: Immediate) -> Result[Void]
  first = try setup.woken.recv(5000)
  try Test.eq(first.id, "parent")
  try Test.assert(first.text.include?(ANSWER), "the wake carried no answer: #{first.text}")
  # The finish landed before the send answered, so its own reason never arrived: the send reconciles it from the
  # snapshot, with `ended` for the reason a missed answer also carries.
  try Test.assert(first.text.include?("build (local/m): ended"), "the wake has no headed answer: #{first.text}")
  fire_now(setup.handlers, "child-1", "turn-1")
  try Test.assert(not setup.woken.recv(0).ok?, "a duplicate finish woke again")
  fire_now(setup.handlers, "child-1", "other-turn")
  try Test.assert(not setup.woken.recv(0).ok?, "a stale finish woke")
  try Test.assert(setup.turns.keys().empty?, "a turn is left behind")
  Test.assert(setup.wakes.keys().empty?, "a wake is left behind")
end

# `FINN_SUBAGENT_TIMEOUT_MS` stops a background child's turn: the one its send started, never a later one. A turn
# that ends in time wakes once with its answer; the next turn, still running at its own deadline, is stopped (that
# turn only) and wakes once with the part of the answer there is, and its cancelled finish wakes nothing.
def test_a_background_turn_times_out_and_only_that_turn() -> Result[Void]
  setup = timing_rig(300)
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  first = try setup.rig.woken.recv(5000)
  try Test.assert(first.text.include?("build (local/m): end_turn"), "the first turn did not wake: #{first.text}")
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  try Test.eq(try setup.stops.recv(5000), "turn-2")
  timed = try setup.rig.woken.recv(5000)
  try Test.eq(timed.id, "parent")
  try Test.assert(timed.text.include?("build (local/m): timed out after 300 ms"), "no timeout wake: #{timed.text}")
  try Test.assert(timed.text.include?(ANSWER), "the wake has no partial answer: #{timed.text}")
  fire_now(setup.rig.handlers, "child-1", "turn-2")
  try Test.assert(not setup.rig.woken.recv(200).ok?, "the stopped turn woke again")
  try Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
  Test.assert(setup.rig.wakes.keys().empty?, "a wake is left behind")
end

# A background start's own turn times out the same way: it is stopped and wakes once.
def test_a_background_start_times_out() -> Result[Void]
  setup = timing_rig(100)
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  try Test.eq(try setup.stops.recv(5000), "turn-1")
  timed = try setup.rig.woken.recv(5000)
  try Test.assert(timed.text.include?("timed out after 100 ms"), "no timeout wake: #{timed.text}")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  Test.assert(not setup.rig.woken.recv(200).ok?, "the stopped turn woke again")
end

# A turn that ends before its deadline leaves no timer running, also when a follow-up was queued into it: the test
# runner fails a test whose tasks still run when it returns, and the timeout here is far past the test.
def test_a_turn_that_ends_in_time_leaves_no_timer() -> Result[Void]
  setup = timing_rig(60_000)
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("end_turn"), "the turn did not wake: #{woke.text}")
  wait_timers_drained(setup.rig.saving)
  try Test.assert(setup.rig.saving.timers.keys().empty?, "a timer is left behind")
  try Test.assert(setup.rig.saving.tracked_at.unwrap!.keys().empty?, "a tracking moment is left behind")
  Test.assert(setup.rig.wakes.keys().empty?, "a wake is left behind")
end

def test_turns_without_a_timeout_leave_no_timer_state() -> Result[Void]
  setup = timing_rig(0)
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  _ = try setup.rig.woken.recv(5000)
  try Test.assert(setup.rig.saving.tracked_at.unwrap!.keys().empty?, "a tracking moment is left behind")
  try Test.assert(setup.rig.saving.timers.keys().empty?, "a timer is left behind")

  setup.running.put(FINISH_DURING_SEND, "yes")
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  _ = try setup.rig.woken.recv(5000)
  try Test.assert(setup.rig.saving.tracked_at.unwrap!.keys().empty?, "a tracking moment is left behind")
  Test.assert(setup.rig.saving.timers.keys().empty?, "a timer is left behind")
end

# Deleting a child with a running timed turn ends its timer: the timeout is far past the test.
def test_deleting_a_timed_child_ends_its_timer() -> Result[Void]
  setup = timing_rig(60_000)
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  # The timer registers first, so only the delete can end it.
  Task.sleep(50)
  delete = try JSON.parse("{\"id\": \"child-1\"}")
  _ = try setup.rig.tools[4].run.call(setup.rig.ctx, delete)
  # A timer left running fails the test through the runner's pending-task check.
  Task.sleep(100)
  Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
end

# A finish that comes after a newer turn was recorded wakes nothing and ends its own turn's timer.
def test_a_stale_finish_ends_its_timer() -> Result[Void]
  setup = timing_rig(60_000)
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  Task.sleep(50)
  setup.rig.turns.put("child-1", "turn-2")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  # A timer left running fails the test through the runner's pending-task check.
  Task.sleep(100)
  Test.assert(not setup.rig.woken.recv(0).ok?, "a stale finish woke the session")
end

# A timed-out turn whose stop fails says so, and stays tracked so the cap still counts it.
def test_a_failed_stop_keeps_the_turn_tracked() -> Result[Void]
  setup = timing_rig(100)
  setup.running.put(FAIL_STOP, "yes")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("timed out after 100 ms; the stop failed"), "no stop failure: #{woke.text}")
  Test.eq(setup.rig.turns.get("child-1").unwrap_or(""), "turn-1")
end

# A wake whose reason is only `ended` still says that its turn failed, and never takes the failure of an older one.
def test_a_lost_finish_of_a_failed_turn_names_its_error() -> Result[Void]
  for failed in ["turn-1", "turn-0"]
    setup = timing_rig(100)
    setup.running.put(FAILED_TURN, failed)
    try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
    setup.running.put("child-1", "")
    woke = try setup.rig.woken.recv(5000)
    try Test.assert(woke.text.include?("build (local/m): ended"), "not the lost finish: #{woke.text}")
    try Test.eq(woke.text.include?("(llm.rate_limit: the usage limit). The subagent is idle"), failed == "turn-1")
  end

  ok()
end

# A turn whose finish never comes still wakes once at its deadline, as `ended`, with nothing to stop.
def test_a_lost_finish_wakes_at_the_deadline() -> Result[Void]
  setup = timing_rig(100)
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("build (local/m): ended"), "the lost finish did not wake: #{woke.text}")
  try Test.assert(not setup.stops.recv(0).ok?, "an ended turn was stopped")
  Test.assert(not setup.rig.woken.recv(200).ok?, "it woke twice")
end

# A steer that lands as the turn ends starts the child's next turn: the finish of the first one wakes nothing,
# the next turn is tracked instead, and its own finish wakes once.
def test_a_turn_started_by_a_late_steer_is_tracked() -> Result[Void]
  setup = timing_rig(0)
  setup.rig.names.put("child-1", "build")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  setup.running.put("child-1", "turn-2")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  try Test.assert(not setup.rig.woken.recv(0).ok?, "the first turn woke while the steered one runs")
  try Test.eq(setup.rig.turns.get("child-1").unwrap_or(""), "turn-2")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-2")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("build (local/m): end_turn"), "the steered turn did not wake: #{woke.text}")
  try Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
  Test.assert(setup.rig.wakes.keys().empty?, "a wake is left behind")
end

# A stop of the parent can cancel the call that sends to a child after the child's turn started: the turn still has its
# timeout, and its finish still wakes the parent.
def test_a_call_cancelled_after_its_send_leaves_the_turn_tracked() -> Result[Void]
  timed = timing_rig(200)
  try cancel_during_send(timed)
  try Test.eq(try timed.stops.recv(5000), "turn-1")
  woke = try timed.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("timed out after 200 ms"), "no timeout wake: #{woke.text}")

  setup = timing_rig(0)
  try cancel_during_send(setup)
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  answered = try setup.rig.woken.recv(5000)
  try Test.assert(answered.text.include?("(local/m): end_turn"), "the finish did not wake: #{answered.text}")
  try Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
  Test.assert(setup.rig.wakes.keys().empty?, "a wake is left behind")
end

# The child's turn starts outside the cancelled call, as its watcher runs in a task of its own.
def cancel_during_send(setup: TimingRig) -> Result[Void]
  host = setup.rig.host
  sent: Channel[Bool] = Channel.new(1)
  held: Channel[Bool] = Channel.new(1)
  holding = host.with(
    send: ->(id: String, text: String) {
      return host.send.call(id, text) if id != "child-1"

      _ = sent.send(true, 0)
      _ = held.recv(10_000)
      error("the call was not cancelled")
    },
  )

  input = try start_input()
  ctx = setup.rig.ctx.with(host: some(holding))
  call = Task.spawn do setup.rig.tools[0].run.call(ctx, input) end
  _ = try sent.recv(5000)
  _ = try host.send.call("child-1", "Say hi.")
  Task.cancel(call)
  Test.eq(Task.await(call).ok?, false)
end

# While a late steer's turn runs, its sending call records the turn it steered for a moment: the running turn keeps
# its timeout. The sleep spans the timer's look at the tables, which is the behavior under test.
def test_a_turn_started_by_a_late_steer_keeps_its_timeout() -> Result[Void]
  setup = timing_rig(600)
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  setup.running.put("child-1", "turn-2")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  setup.rig.turns.put("child-1", "turn-1")
  Task.sleep(300)
  setup.rig.turns.put("child-1", "turn-2")
  Test.eq(try setup.stops.recv(5000), "turn-2")
end

# A later turn that no steer of this session started (a job's note, say) does not take the wake over: the first
# turn's finish wakes with its answer.
def test_a_later_turn_without_a_steer_takes_no_wake() -> Result[Void]
  setup = timing_rig(0)
  setup.rig.names.put("child-1", "build")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "turn-2")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("build (local/m): end_turn"), "the first turn did not wake: #{woke.text}")
  Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
end

# A steer into a turn whose wake this session already claimed (its timeout fired; here the stop failed, so the turn
# still runs) is refused and sends nothing, so that turn wakes once, with the answer its claim delivered.
def test_a_steer_into_a_claimed_turn_is_refused() -> Result[Void]
  setup = timing_rig(50)
  setup.running.put(FAIL_STOP, "yes")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("the stop failed"), "no timeout wake: #{woke.text}")
  sent = setup.rig.tools[1].run.call(setup.rig.ctx, try send_input())
  try Test.assert(sent.message.include?("is ending"), "a steer into a claimed turn was taken: #{sent}")
  try Test.assert(not setup.steers.recv(0).ok?, "the refused steer sent its text")
  setup.running.delete(FAIL_STOP)
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  try Test.assert(not setup.rig.woken.recv(0).ok?, "the claimed turn woke again")
  Test.assert(setup.rig.wakes.keys().empty?, "a wake is left behind")
end

# A steer into a running turn that this session owes no wake for (a job's note started it after the last answer) is
# taken: the turn is tracked as main tracked it, with its wake owed, and its finish wakes the parent once.
def test_review_steer_into_an_unowed_running_turn() -> Result[Void]
  setup = timing_rig(0)
  setup.rig.names.put("child-1", "build")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  _ = try setup.rig.woken.recv(5000)
  setup.running.put("child-1", "turn-9")
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  try Test.eq(try setup.steers.recv(0), "turn-9")
  try Test.eq(setup.rig.turns.get("child-1").unwrap_or(""), "turn-9")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-9")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("build (local/m): end_turn"), "turn-9 did not wake: #{woke.text}")
  try Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
  Test.assert(setup.rig.wakes.keys().empty?, "a wake is left behind")
end

# A steer that adopts a running turn only after its armed deadline has passed (a job started it, the watcher
# armed its timer at its start, nobody tracked it): the timer does not expire silently while untracked, and
# the deadline counts from the adoption, so the turn is not stopped at adoption but times out one timeout
# after it. The sleep past the deadline is the behavior under test: the untracked timer must survive it.
def test_review_an_unowed_turn_adopted_past_its_deadline_times_out_from_adoption() -> Result[Void]
  setup = timing_rig(200)
  setup.rig.names.put("child-1", "build")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  _ = try setup.rig.woken.recv(5000)
  # A job's note starts turn-9 while the parent owes it nothing: its start arms the timer, untracked.
  setup.running.put("child-1", "turn-9")
  setup.running.put(FAIL_SNAPSHOT_ONCE, "yes")
  fire_started(setup.rig.handlers, "child-1", "turn-9")
  _ = try setup.snapshot_failed.recv(5000)
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  try Test.eq(try setup.steers.recv(0), "turn-9")
  try Test.eq(setup.rig.turns.get("child-1").unwrap_or(""), "turn-9")
  try Test.assert(not setup.stops.recv(0).ok?, "the turn was stopped at adoption, before its reset deadline")
  try Test.eq(try setup.stops.recv(5000), "turn-9")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("timed out after 200 ms"), "no timeout wake from adoption: #{woke.text}")
  fire_now(setup.rig.handlers, "child-1", "turn-9")
  try Test.assert(not setup.rig.woken.recv(0).ok?, "the timed-out turn woke again")
  Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
end

# The first watch of a child whose turn already runs (nothing watched or sent it since a restart, say): the
# watch is given the running turn's start at once, so the timer arms from that first watch, and the first
# `agent_send` adopts the turn with its timeout intact, tracked before the deadline it was armed with.
def test_review_first_watch_of_a_running_turn_arms_its_timeout() -> Result[Void]
  setup = timing_rig(200)
  setup.rig.names.put("child-1", "build")
  setup.running.put("child-1", "turn-9")
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  try Test.eq(try setup.steers.recv(0), "turn-9")
  try Test.eq(setup.rig.turns.get("child-1").unwrap_or(""), "turn-9")
  try Test.eq(try setup.stops.recv(5000), "turn-9")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("timed out after 200 ms"), "no timeout wake: #{woke.text}")
  fire_now(setup.rig.handlers, "child-1", "turn-9")
  try Test.assert(not setup.rig.woken.recv(0).ok?, "the timed-out turn woke again")
  Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
end

# A steer that adopts a running turn halfway through its timeout (a job started it, the watcher armed its
# timer at its start, nobody tracked it until the steer): the deadline counts from the adoption, not from
# the start, so the turn is still running one timeout after its start and stops one timeout after it was
# adopted. The sleeps are the behavior under test: adoption lands between the start deadline and the
# adoption deadline, and both sides of that window are asserted.
def test_review_an_unowed_turn_adopted_before_its_deadline_times_out_from_adoption() -> Result[Void]
  setup = timing_rig(600)
  setup.rig.names.put("child-1", "build")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  _ = try setup.rig.woken.recv(5000)
  # A job's note starts turn-9 while the parent owes it nothing: its start arms the timer, untracked.
  setup.running.put("child-1", "turn-9")
  fire_started(setup.rig.handlers, "child-1", "turn-9")
  Task.sleep(300)
  try Test.eq(try setup.rig.tools[1].run.call(setup.rig.ctx, try send_input()), "child-1")
  try Test.eq(try setup.steers.recv(0), "turn-9")
  try Test.eq(setup.rig.turns.get("child-1").unwrap_or(""), "turn-9")
  # Past one timeout after the start (600 ms), before one timeout after the adoption (~900 ms).
  Task.sleep(400)
  try Test.assert(not setup.stops.recv(0).ok?, "the turn was stopped at its start deadline, not the adoption one")
  try Test.assert(not setup.rig.woken.recv(0).ok?, "the turn woke at its start deadline, not the adoption one")
  try Test.eq(try setup.stops.recv(5000), "turn-9")
  woke = try setup.rig.woken.recv(5000)
  try Test.assert(woke.text.include?("timed out after 600 ms"), "no timeout wake from adoption: #{woke.text}")
  fire_now(setup.rig.handlers, "child-1", "turn-9")
  try Test.assert(not setup.rig.woken.recv(0).ok?, "the timed-out turn woke again")
  Test.assert(setup.rig.turns.keys().empty?, "a turn is left behind")
end

# A start and finish fired back to back for a turn nobody tracked: whichever lands first, the timer ends
# by its end signal -- registration is synchronous, so the finish always finds it -- and nothing is left
# behind in the timers or the tracking moments.
def test_review_a_back_to_back_start_and_finish_of_an_untracked_turn_leaves_no_timer() -> Result[Void]
  setup = timing_rig(200)
  setup.rig.names.put("child-1", "build")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  _ = try setup.rig.woken.recv(5000)
  setup.running.put("child-1", "turn-9")
  fire_started(setup.rig.handlers, "child-1", "turn-9")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-9")
  wait_timers_drained(setup.rig.saving)
  try Test.assert(setup.rig.saving.timers.keys().empty?, "a timer is left behind")
  try Test.assert(setup.rig.saving.tracked_at.unwrap!.keys().empty?, "a tracking moment is left behind")
  Test.assert(not setup.rig.woken.recv(0).ok?, "the untracked turn woke the session")
end

# An untracked turn whose child then disappears (its snapshot fails): past the arm deadline the timer's
# snapshot backstop ends it instead of polling forever, and nothing is left behind. The sleep past the
# deadline is the behavior under test: only then does the backstop run.
def test_review_an_untracked_turn_whose_child_disappears_leaves_no_timer() -> Result[Void]
  setup = timing_rig(200)
  setup.rig.names.put("child-1", "build")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  setup.running.put("child-1", "")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  _ = try setup.rig.woken.recv(5000)
  setup.running.put("child-1", "turn-9")
  fire_started(setup.rig.handlers, "child-1", "turn-9")
  Task.sleep(300)
  setup.running.put(SNAPSHOT_GONE, "yes")
  wait_timers_drained(setup.rig.saving)
  try Test.assert(setup.rig.saving.timers.keys().empty?, "a timer is left behind")
  try Test.assert(setup.rig.saving.tracked_at.unwrap!.keys().empty?, "a tracking moment is left behind")
  try Test.assert(not setup.stops.recv(0).ok?, "the gone child's turn was stopped")
  Test.assert(not setup.rig.woken.recv(0).ok?, "the gone child's turn woke the session")
end

# A follow-up to a child whose turn ends right after it was seen running starts a turn only with a cap slot: here
# another child holds the only one, so the send is refused and no turn starts.
def test_a_followup_racing_the_end_of_a_turn_takes_a_cap_slot() -> Result[Void]
  handlers: Channel[Fn[Spec.Seen, Void]] = Channel.new(1)
  woken: Channel[Woke] = Channel.new(4)
  started: Channel[String] = Channel.new(4)
  host = ending_host(handlers, woken, started)
  turns: ATS[String, String] = ATS.new()
  turns.put("child-0", "turn-0")
  tools = Agents.tools(
    -> { [] },
    Agents.Limits(max: 1, timeout_ms: 0),
    turns,
    ATS.new(),
    ATS.new(),
    ATS.new(),
    Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
  )

  ctx = Spec.Context(
    root: "/tmp",
    env: ->(_name: String) { error("no env") },
    host: some(host),
    session: some("parent"),
  )

  sent = tools[1].run.call(ctx, try send_input())
  try Test.assert(not started.recv(0).ok?, "a turn started past the cap: #{sent}")
  Test.assert(sent.message.include?("at most 1 subagents"), "the send was not capped: #{sent}")
end

def timing_rig(timeout_ms: Int) -> TimingRig
  handlers: Channel[Fn[Spec.Seen, Void]] = Channel.new(1)
  woken: Channel[Woke] = Channel.new(4)
  stops: Channel[String] = Channel.new(4)
  running: ATS[String, String] = ATS.new()
  steers: Channel[String] = Channel.new(8)
  snapshot_failed: Channel[Bool] = Channel.new(1)
  rig = rig_on(handlers, woken, timing_host(handlers, woken, stops, running, steers, snapshot_failed), timeout_ms)
  TimingRig(rig: rig, stops: stops, running: running, steers: steers, snapshot_failed: snapshot_failed)
end

# `child-0` always runs; `child-1` runs `turn-1` until the first look at it, which its turn ends right after. A send
# to an idle `child-1` starts `turn-2` and names it in `started`.
def ending_host(handlers: Channel[Fn[Spec.Seen, Void]], woken: Channel[Woke], started: Channel[String]) -> Spec.Host
  running: ATS[String, String] = ATS.new()
  running.put("child-1", "turn-1")
  Spec.Host(
    create: ->(_child: Spec.NewChild) { error("no child starts here") },
    send: ->(id: String, text: String) {
      if id == "child-1"
        busy = running.get(id).unwrap_or("")
        return ok(Protocol.MessageAccepted(turn_id: busy)) if not busy.empty?

        running.put(id, "turn-2")
        _ = started.send("turn-2", 0)
        return ok(Protocol.MessageAccepted(turn_id: "turn-2"))
      end

      _ = woken.send(Woke(id: id, text: text), 1000)
      ok(Protocol.MessageAccepted(turn_id: "wake-turn"))
    },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return ok(running_child(id, "turn-0")) if id == "child-0"

      if id == "child-1"
        turn = running.get(id).unwrap_or("")
        running.put(id, "")
        return ok(running_child(id, turn)) if not turn.empty?

        return ok(running_child(id, "").with(turn_id: none))
      end

      ok(immediate_parent(id))
    },
    watch: ->(_id: String, _names: List[String], handler: Fn[Spec.Seen, Void]) {
      _ = handlers.send(handler, 0)
      ok()
    },
    retained: -> { ok([]) },
  )
end

def start_input() -> Result[JSON.Value] = JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\"}]}")

def send_input() -> Result[JSON.Value] = JSON.parse("{\"id\": \"child-1\", \"text\": \"Again.\"}")

def failed_stop(turn: String) -> Protocol.Message
  Protocol.Message(
    role: Protocol.Role.Assistant,
    text: "",
    stop: some(Protocol.TurnFinished(turn_id: turn, stop_reason: Protocol.StopReason.Other("error"))),
    failure: some(Protocol.Failure(kind: "llm.rate_limit", message: "the usage limit")),
  )
end

# A child whose turns run until a test finishes them or a stop ends them: a send to an idle child starts the next
# turn (`turn-1`, `turn-2`, ..., firing its `turn_started` to the watcher) and one to a busy child queues into its
# running turn, as a session does; a stop records the turn it stopped, and a stop of a turn ends only that turn
# (a stop of whatever runs records `any`). A `FAIL_STOP` entry in `running` makes every stop fail.
def timing_host(
  handlers: Channel[Fn[Spec.Seen, Void]],
  woken: Channel[Woke],
  stops: Channel[String],
  running: ATS[String, String],
  steers: Channel[String],
  snapshot_failed: Channel[Bool],
) -> Spec.Host
  sent: ATS[String, Int] = ATS.new()
  stop = ->(id: String, turn: String) {
    return error("the stop failed") if running.get(FAIL_STOP).ok?

    while running.get(HOLD_STOP).ok?
      Task.sleep(1)
    end

    now = running.get(id).unwrap_or("")
    return ok(false) if now.empty? or (not turn.empty? and now != turn)

    running.put(id, "")
    stopped = now
    if turn.empty?
      stopped = "any #{now}"
    end

    _ = stops.send(stopped, 1000)
    ok(true)
  }

  Spec.Host(
    create: ->(_child: Spec.NewChild) { ok("child-1") },
    send: ->(id: String, text: String) {
      if id == "child-1"
        busy = running.get(id).unwrap_or("")
        return ok(Protocol.MessageAccepted(turn_id: busy)) if not busy.empty?

        count = sent.get(id).unwrap_or(0) + 1
        sent.put(id, count)
        running.put(id, "turn-#{count}")
        fire_started(handlers, id, "turn-#{count}")
        if running.get(FINISH_DURING_SEND).ok?
          running.put(id, "")
          fire_now(handlers, id, "turn-#{count}")
        end

        return ok(Protocol.MessageAccepted(turn_id: "turn-#{count}"))
      end

      _ = woken.send(Woke(id: id, text: text), 1000)
      ok(Protocol.MessageAccepted(turn_id: "wake-turn"))
    },
    steer: some(
      ->(id: String, _text: String, expected: String) {
        while running.get(HOLD_STEER).ok?
          Task.sleep(1)
        end

        busy = running.get(id).unwrap_or("")
        return ok(Protocol.MessageAccepted(turn_id: "")) if busy.empty? or busy != expected

        _ = steers.send(busy, 0)
        ok(Protocol.MessageAccepted(turn_id: busy, message_id: some("#{busy}.1")))
      },
    ),
    stop: ->(id: String) { stop.call(id, "") },
    stop_turn: some(stop),
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      if id == "child-1"
        return error("the child is gone", kind: Protocol.KIND_SESSION_NOT_FOUND) if running.get(SNAPSHOT_GONE).ok?

        if running.get(FAIL_SNAPSHOT_ONCE).ok?
          running.delete(FAIL_SNAPSHOT_ONCE)
          _ = snapshot_failed.send(true, 0)
          return error("snapshot call timed out")
        end

        turn = running.get(id).unwrap_or("")
        return ok(running_child(id, turn)) if not turn.empty?

        idle = running_child(id, "").with(turn_id: none)
        case running.get(FAILED_TURN)
          ok(failed) -> return ok(idle.with(history: idle.history.push(failed_stop(failed))))
          error(_) -> return ok(idle)
        end
      end

      ok(immediate_parent(id))
    },
    watch: ->(id: String, names: List[String], handler: Fn[Spec.Seen, Void]) {
      # As the session actor does: the first handler stored for a child whose turn already runs is given
      # that turn's start at once, when it asked for `turn_started`; a later watch stores nothing and gets
      # no second start.
      if handlers.send(handler, 0).ok? and names.include?("turn_started")
        running_turn = running.get(id).unwrap_or("")
        if not running_turn.empty?
          handler.call(started_seen(id, running_turn))
        end
      end

      ok()
    },
    retained: -> { ok([]) },
  )
end

# A stale finish that lands between an async `agent_send`'s wake registration and its send answer wakes nothing:
# the send reconciles it from its snapshot, and only the live turn's finish wakes, exactly once.
def test_async_send_with_stale_finish_before_send_returns_wakes_once() -> Result[Void]
  setup = stale_race()
  setup.names.put("child-1", "build")
  input = try JSON.parse("{\"id\": \"child-1\", \"text\": \"Again.\"}")
  try Test.eq(try setup.tools[1].run.call(setup.ctx, input), "child-1")
  # The stale turn woke nothing, and the live turn stayed tracked for the cap with its wake still owed.
  try Test.assert(not setup.woken.recv(0).ok?, "a stale finish woke")
  try Test.eq(setup.turns.get("child-1").unwrap_or(""), "turn-2")
  try Test.eq(setup.wakes.get("child-1").unwrap_or(""), "parent")
  fire_now(setup.handlers, "child-1", "turn-2")
  first = try setup.woken.recv(5000)
  try Test.eq(first.id, "parent")
  try Test.assert(first.text.include?(ANSWER), "the wake carried no answer: #{first.text}")
  try Test.assert(first.text.include?("build (local/m): end_turn"), "the wake has no headed answer: #{first.text}")
  fire_now(setup.handlers, "child-1", "turn-2")
  try Test.assert(not setup.woken.recv(0).ok?, "a duplicate finish woke again")
  fire_now(setup.handlers, "child-1", "other-turn")
  try Test.assert(not setup.woken.recv(0).ok?, "a stale finish woke")
  try Test.assert(setup.turns.keys().empty?, "a turn is left behind")
  Test.assert(setup.wakes.keys().empty?, "a wake is left behind")
end

# The same stale race through `agent`: the start answers with the id, wakes nothing stale, and wakes once for
# the live turn.
def test_async_start_with_stale_finish_before_send_returns_wakes_once() -> Result[Void]
  setup = stale_race()
  input = try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\"}]}")
  try Test.eq(try setup.tools[0].run.call(setup.ctx, input), "child-1")
  try Test.assert(not setup.woken.recv(0).ok?, "a stale finish woke")
  try Test.eq(setup.turns.get("child-1").unwrap_or(""), "turn-2")
  fire_now(setup.handlers, "child-1", "turn-2")
  first = try setup.woken.recv(5000)
  try Test.eq(first.id, "parent")
  try Test.assert(first.text.include?(ANSWER), "the wake carried no answer: #{first.text}")
  try Test.assert(first.text.include?("build (local/m): end_turn"), "the wake has no headed answer: #{first.text}")
  fire_now(setup.handlers, "child-1", "turn-1")
  try Test.assert(not setup.woken.recv(0).ok?, "a stale finish woke")
  try Test.assert(setup.turns.keys().empty?, "a turn is left behind")
  Test.assert(setup.wakes.keys().empty?, "a wake is left behind")
end

# A failed async `agent_send` answers with the failure and leaves no wake behind; a live turn it never owned
# stays tracked.
def test_async_send_failure_cleans_its_wake_and_keeps_a_live_turn() -> Result[Void]
  try failing_send(false)
  failing_send(true)
end

def failing_send(foreign: Bool) -> Result[Void]
  setup = failing_setup()
  if foreign
    setup.turns.put("child-1", "turn-2")
    setup.wakes.put("child-1", "parent")
  end

  input = try JSON.parse("{\"id\": \"child-1\", \"text\": \"Again.\"}")
  result = setup.tools[1].run.call(setup.ctx, input)
  case result
    ok(_) -> return error("a failed send answered")
    error(e) -> try Test.assert(e.message.include?("busy"), "wrong failure: #{e.message}")
  end

  try Test.assert(not setup.woken.recv(0).ok?, "a failed send woke")
  if foreign
    try Test.eq(setup.turns.get("child-1").unwrap_or(""), "turn-2")
    Test.eq(setup.wakes.get("child-1").unwrap_or(""), "parent")
  else
    try Test.assert(setup.turns.keys().empty?, "a turn is left behind")
    Test.assert(setup.wakes.keys().empty?, "a wake is left behind")
  end
end

# An async `agent_send` whose wake is gone by the time its send answers still tracks its live turn, so the cap
# counts it; the finish its stolen wake would have woken finds nobody owed and is dropped, leaving nothing behind.
def test_async_send_records_its_turn_despite_a_missing_wake() -> Result[Void]
  handlers: Channel[Fn[Spec.Seen, Void]] = Channel.new(1)
  woken: Channel[Woke] = Channel.new(4)
  turns: ATS[String, String] = ATS.new()
  wakes: ATS[String, String] = ATS.new()
  locks: ATS[String, Bool] = ATS.new()
  names: ATS[String, String] = ATS.new()
  names.put("child-1", "build")
  host = steal_host(handlers, woken, wakes)
  tools = Agents.tools(
    -> { [] },
    Agents.Limits(max: 0, timeout_ms: 0),
    turns,
    wakes,
    names,
    locks,
    Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
  )

  ctx = Spec.Context(
    root: "/tmp",
    env: ->(_name: String) { error("no env") },
    host: some(host),
    session: some("parent"),
  )

  input = try JSON.parse("{\"id\": \"child-1\", \"text\": \"Again.\"}")
  try Test.eq(try tools[1].run.call(ctx, input), "child-1")
  # The wake was consumed mid-send, yet the live turn is tracked.
  try Test.assert(not woken.recv(0).ok?, "nothing finished yet, but something woke")
  try Test.eq(turns.get("child-1").unwrap_or(""), "turn-2")
  fire_now(handlers, "child-1", "turn-2")
  try Test.assert(not woken.recv(0).ok?, "nobody was owed a wake, but something woke")
  try Test.assert(turns.keys().empty?, "a turn is left behind")
  Test.assert(wakes.keys().empty?, "a wake is left behind")
end

# The observer's finish for the accepted turn lands while the reconciling send is delivering its wake: the send
# checks the wake owed, the finish arrives mid-delivery, and both claim the same owed wake, so the parent wakes
# exactly once with nothing left behind. (A check-then-act claim loses this race and wakes twice.)
def test_async_send_with_observer_finish_mid_reconcile_wakes_once() -> Result[Void]
  setup = racing_setup()
  setup.names.put("child-1", "build")
  input = try JSON.parse("{\"id\": \"child-1\", \"text\": \"Again.\"}")
  try Test.eq(try setup.tools[1].run.call(setup.ctx, input), "child-1")
  first = try setup.woken.recv(5000)
  try Test.assert(not setup.woken.recv(0).ok?, "the racing finish woke twice")
  try Test.eq(first.id, "parent")
  try Test.assert(first.text.include?(ANSWER), "the wake carried no answer: #{first.text}")
  try Test.assert(first.text.include?("build (local/m): ended"), "the wake has no headed answer: #{first.text}")
  try Test.assert(setup.turns.keys().empty?, "a turn is left behind")
  try Test.assert(setup.wakes.keys().empty?, "a wake is left behind")
  Test.assert(setup.locks.keys().empty?, "a claim lock is left behind")
end

# Review repro: a timeout claimed the wake of `turn-1` and its stop has not landed yet (the turn still runs). A steer
# into it must be refused, else the turn is adopted again and wakes twice (the timeout, then its cancelled finish).
def test_review_a_steer_while_the_timeout_stop_is_in_flight_wakes_once() -> Result[Void]
  setup = timing_rig(50)
  setup.running.put(HOLD_STOP, "yes")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  waited = 0
  while not setup.rig.wakes.keys().empty? and waited < 5000
    Task.sleep(5)
    waited = waited + 5
  end

  try Test.assert(setup.rig.wakes.keys().empty?, "the timeout never claimed the wake")
  sent = setup.rig.tools[1].run.call(setup.rig.ctx, try send_input())
  setup.running.delete(HOLD_STOP)
  first = try setup.rig.woken.recv(5000)
  try Test.assert(first.text.include?("timed out"), "no timeout wake: #{first.text}")
  fire_now(setup.rig.handlers, "child-1", "turn-1")
  try Test.assert(not setup.rig.woken.recv(50).ok?, "turn-1 woke twice; the steer answered #{sent}")
  Test.assert(sent.message.include?("is ending"), "the steer was taken: #{sent}")
end

# Review repro: the steer decided (wake owed, turn-1 tracked), then the timeout claimed turn-1's wake before the text
# reached the child, whose stop has not landed yet. The child queues the text into a turn that is being stopped (a
# cancel drops it) and agent_send answers as sent; the docs say a send into a turn ending after its timeout is refused.
def test_review_a_steer_decided_before_the_timeout_claim() -> Result[Void]
  setup = timing_rig(50)
  setup.running.put(HOLD_STOP, "yes")
  setup.running.put(HOLD_STEER, "yes")
  try Test.eq(try setup.rig.tools[0].run.call(setup.rig.ctx, try start_input()), "child-1")
  rig = setup.rig
  sending = Task.spawn(-> { rig.tools[1].run.call(rig.ctx, send_input().unwrap!) })
  waited = 0
  while not setup.rig.wakes.keys().empty? and waited < 5000
    Task.sleep(5)
    waited = waited + 5
  end

  setup.running.delete(HOLD_STEER)
  sent = Task.await(sending)
  setup.running.delete(HOLD_STOP)
  _ = try setup.rig.woken.recv(5000)
  Test.assert(sent.message.include?("is ending"), "a steer into a turn its timeout is stopping was taken: #{sent}")
end
