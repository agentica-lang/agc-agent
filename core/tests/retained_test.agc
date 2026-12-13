## Retained subagents (`retain: true`): a child is kept, its answer names its id, it stays after a server restart
## without appearing in the session list, and resumes with its prior context. Each turn here runs its fixture in
## order; the child of an `agent` call shares the identical replies.

import Protocol from "pkg/protocol/protocol"
import Agents from "../src/ext/agents"
import Core from "../src/core"
import Spec from "../src/tools/spec"
import H from "support/harness"

ANSWER = "Hello! It's a pleasure to meet you."

# A `retain` task keeps its child: the answer's wake names its stable id, its file stays on disk, and the session
# list hides it. After a restart the child still loads with its history, `agent_list` names it `idle` with its
# provider, model and profile, and a resumed `agent_send` (run here directly on a fresh table, as after a restart)
# reaches the model with the prior context. `agent_delete` then removes the session file with its artifacts and
# refuses the next resume as gone.
def test_retained_child_survives_restart_and_resumes_with_prior_context() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = [
    "agent_retain.sse", "text.sse", "text.sse", "agent_list.sse", "text.sse", "spawn.sse", "text.sse", "text.sse",
    "text.sse",
  ]

  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    child = try child_from_file(h, parent)
    _ = try H.until_history(h, parent, ["[retained as #{child}]"])
    _ = try H.idle(h, parent)
    for _i in 1..3
      _ = try H.next_request(h)
    end

    # The child is kept, on disk, and out of the session list.
    try Test.assert(File.stat(H.session_file(h, child)).ok?, "the retained child's file is gone")
    listed = (try H.get(h, Protocol.SESSIONS_PATH)).text
    try Test.assert(listed.include?(parent) and not listed.include?(child), "the list: #{listed}")
    try Test.eq((try H.get(h, Protocol.session_path(child))).status, 200)
    kept = (try H.session(h, child)).history.map { |m| m.text }.join("\n")
    try Test.assert(kept.include?(ANSWER), "the kept child lost its answer")

    H.restarted(h, H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false), "") do |r|
      again = (try H.get(r, Protocol.SESSIONS_PATH)).text
      try Test.assert(again.include?(parent) and not again.include?(child), "the list after restart: #{again}")
      try Test.eq((try H.get(r, Protocol.session_path(child))).status, 200)
      # `agent_list` names the retained child with its state, provider, model and profile.
      b = try H.subscribe(r, parent)
      _ = try H.send(r, parent, "List them.")
      b = try H.until(b, Protocol.EventKind.TurnFinished)
      H.close(b)
      _ = try H.next_request(r)
      listed_body = (try H.next_request(r)).body
      try Test.assert(listed_body.include?(child), "the list names no id: #{clipped(listed_body)}")
      try Test.assert(listed_body.include?("idle"), "the list names no state: #{clipped(listed_body)}")
      try Test.assert(listed_body.include?("local/"), "the list names no provider/model")
      # The host of a fresh turn reaches the reopened child with its history, under the same parent.
      c = try H.subscribe(r, parent)
      _ = try H.send(r, parent, "Ping.")
      c = try H.until(c, Protocol.EventKind.TurnFinished)
      H.close(c)
      _ = try H.next_request(r)
      _ = try H.next_request(r)
      host = try host_of(calls)
      before = try host.snapshot.call(child)
      try Test.assert(before.history.map { |m| m.text }.join("\n").include?(ANSWER), "the restart lost history")
      send_tool = retained_tools().send
      ctx = retained_ctx(host, parent, r.work)
      resumed = try send_tool.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Follow up.\"}"))
      try Test.eq(resumed, child)
      asked = (try H.next_request(r)).body
      try Test.assert(asked.include?("Say hi."), "the model lost the prior prompt")
      try Test.assert(asked.include?("Follow up."), "the model lost the follow-up")
      try settled(r, parent, child, 2)
      # `agent_delete` removes the session file with its artifacts, and the next resume is refused as gone.
      delete_tool = retained_tools().delete
      deleted = try delete_tool.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\"}"))
      try Test.assert(deleted == "deleted #{child}", "the delete answers: #{deleted}")
      try Test.assert(not File.stat(H.session_file(r, child)).ok?, "the deleted child's file stays")
      try Test.eq((try H.get(r, Protocol.session_path(child))).status, 404)
      refused = send_tool.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Again.\"}"))
      try Test.assert(not refused.ok?, "a deleted child resumed")
      Test.assert(message_of(refused).include?("no child session"), "a deleted child resumes: #{refused}")
    end
  end
end

# Two resumes racing the same idle retained child share its one live turn: both are accepted with the same turn id,
# the turn reads both messages, and exactly one answer ends it. The held reply is the deterministic barrier; the
# whole run repeats, since races must stay quiet every time.
def test_competing_resumes_share_one_live_turn() -> Result[Void]
  for _round in 1..5
    try competing_resumes_share_one_live_turn()
  end

  ok()
end

def competing_resumes_share_one_live_turn() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Ping.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    host = try host_of(calls)
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    started = try tools.agent.run.call(
      ctx,
      try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\", \"retain\": true}]}"),
    )

    child = started.split("\n")[0].split(" ")[0]
    # The child's first turn holds its model reply: both resumes below queue into it while it runs.
    first = try host.send.call(child, "First.")
    second = try host.send.call(child, "Second.")
    try Test.assert(not first.turn_id.empty?, "the first resume started no turn")
    try Test.eq(first.turn_id, second.turn_id)
    c = try H.subscribe(h, child)
    p = try H.subscribe(h, parent)
    H.release(h)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    said = (try H.session(h, child)).history.map { |m| m.text }.join("\n")
    try Test.assert(said.include?("First."), "the turn lost the first resume")
    try Test.assert(said.include?("Second."), "the turn lost the second resume")
    try Test.assert(said.include?(ANSWER), "the turn gave no answer")
    # The async finish wakes the parent: await its turn and every model request, so no turn or request is left.
    p = try H.until(p, Protocol.EventKind.TurnFinished)
    H.close(p)
    held = try H.next_request(h)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    Test.assert(held.body.include?("Say hi."), "the child's first request lost its prompt")
  end
end

# `agent_send` to a running retained child queues into its session like a user message mid-turn: the send
# answers at once, the running turn is not cancelled, and the queued text reaches the child's next model
# request exactly once, with one wake for the answer when the turn that carried it ends. The cap is one, taken by
# the running child: a steer joins that turn, so it claims no slot and is admitted over the full cap.
def test_agent_send_to_a_running_retained_child_queues_and_steers_it() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    tools = retained_tools(some(Agents.Limits(max: 1, timeout_ms: 0)))
    ctx = retained_ctx(host, parent, h.work)
    started = try tools.agent.run.call(
      ctx,
      try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\", \"retain\": true}]}"),
    )

    child = started.split("\n")[0].split(" ")[0]
    try Test.assert((try H.next_request(h)).body.include?("Say hi."), "the child's first request lost its prompt")
    steered = tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Steer left.\"}"))
    try Test.eq(steered, ok(child))
    c = try H.subscribe(h, child)
    p = try H.subscribe(h, parent)
    H.release(h)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "end_turn")
    steered_body = (try H.next_request(h)).body
    try Test.assert(steered_body.include?("Steer left."), "the steered request lost the queued text")
    said = (try H.session(h, child)).history.map { |m| m.text }.join("\n")
    try Test.eq(said.split("Steer left.").size - 1, 1)
    try Test.assert(said.include?(ANSWER), "the child's turn gave no answer")
    p = try H.until(p, Protocol.EventKind.TurnFinished)
    H.close(p)
    _ = try H.next_request(h)
    parent_history = (try H.session(h, parent)).history.map { |m| m.text }.join("\n")
    Test.eq(parent_history.split("[retained as #{child}]").size - 1, 1)
  end
end

# `agent_stop` is the interrupt that reaches a running child: it stops its turn (which wakes as cancelled),
# and stopping the idle child after answers `idle`.
def test_agent_stop_stops_a_running_retained_child() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    started = try tools.agent.run.call(
      ctx,
      try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\", \"retain\": true}]}"),
    )

    child = started.split("\n")[0].split(" ")[0]
    _ = try H.next_request(h)
    c = try H.subscribe(h, child)
    stopped = try tools.stop.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\"}"))
    try Test.eq(stopped, "stopped")
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    try Test.eq(H.stop_reason(c), "cancelled")
    idle = try tools.stop.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\"}"))
    try Test.eq(idle, "idle")
    # The held reply is let go before the parent's wake turn asks for one: the child's prompt may not have reached
    # the fake before its turn was stopped, and the hold then lands on the parent's request.
    H.release(h)
    _ = try H.idle(h, parent)
    ok()
  end
end

# Past the disconnect grace, starting a subagent is refused with the disconnect named (and a retained child
# the sweep stopped is stopped, not deleted: its file and session stay); a send to the child, idle by then, is
# refused the same way, so no new subagent turn starts unattended.
def test_starting_a_subagent_past_the_disconnect_grace_is_refused() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, disconnect_grace_ms: 400)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    a = try H.subscribe(h, parent)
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
    try Test.assert(not refused.ok?, "a subagent started past the disconnect grace")
    try Test.assert(
      message_of(refused).include?("disconnect grace"),
      "the refusal does not name the disconnect: #{refused}",
    )

    sent = tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Again.\"}"))
    try Test.assert(not sent.ok?, "an idle retained child was sent past the disconnect grace: #{sent}")
    try Test.assert(message_of(sent).include?("disconnect grace"), "the send refusal names no disconnect: #{sent}")
    try Test.eq((try H.session(h, child)).turn_id, none)

    _ = try H.idle(h, parent)
    H.release(h)
    ok()
  end
end

# The disconnect rule is the session's, not the child's retention: a follow-up that would start a turn on an idle
# child without `retain` is refused too. The bounded sleep is the grace expiring (the rule under test).
def test_an_idle_child_without_retain_is_not_sent_past_the_disconnect_grace() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, disconnect_grace_ms: 200)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    a = try H.subscribe(h, parent)
    child = try host.create.call(Core.NewChild())
    try Test.eq((try H.session(h, child)).turn_id, none)
    H.close(a)
    # Past the grace with no client attached: the child is idle, so only the send's own check can refuse it.
    Task.sleep(300)
    sent = tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Again.\"}"))
    try Test.assert(not sent.ok?, "an idle child that is not retained was sent past the disconnect grace: #{sent}")
    try Test.assert(message_of(sent).include?("disconnect grace"), "the send refusal names no disconnect: #{sent}")
    try Test.eq((try H.session(h, child)).turn_id, none)
    H.release(h)
    ok()
  end
end

# A live child without `retain` is not listed: `agent_list` names no child the parent did not retain, while
# `agent_send` still reaches the live child. Dropping the retained filter lists it, so this test closes that mutant.
def test_a_live_child_without_retain_is_not_listed() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Ping.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    host = try host_of(calls)
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    started = try tools.agent.run.call(ctx, try JSON.parse("{\"tasks\": [{\"prompt\": \"Say hi.\"}]}"))

    child = started.split("\n")[0].split(" ")[0]
    # Not retained, not listed: neither the handle nor `agent_list` names it.
    try Test.eq(try host.retained.call(), [])
    listed = try tools.list.run.call(ctx, try JSON.parse("{}"))
    try Test.eq(listed, "no retained subagents")
    # But it still runs: a send queues into its held turn, which answers after the release.
    first = try host.send.call(child, "First.")
    try Test.assert(not first.turn_id.empty?, "the send to the live child started no turn")
    c = try H.subscribe(h, child)
    p = try H.subscribe(h, parent)
    H.release(h)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    said = (try H.session(h, child)).history.map { |m| m.text }.join("\n")
    try Test.assert(said.include?("First."), "the turn lost the send")
    try Test.assert(said.include?(ANSWER), "the turn gave no answer")
    # Still not listed after its answer, and every model request is drained with the parent's wake turn.
    again = try tools.list.run.call(ctx, try JSON.parse("{}"))
    try Test.eq(again, "no retained subagents")
    p = try H.until(p, Protocol.EventKind.TurnFinished)
    H.close(p)
    held = try H.next_request(h)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    Test.assert(held.body.include?("Say hi."), "the child's first request lost its prompt")
  end
end

# A stranger's handle reaches no retained child: every function that names one is not found, while the parent's own
# handle lists, reads and resumes it.
def test_a_stranger_is_not_found_on_a_retained_child() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["agent_retain.sse", "text.sse", "text.sse", "spawn.sse", "spawn.sse"]

  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    child = try child_from_file(h, parent)
    try settled(h, parent, child, 1)
    b = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Ping.")
    b = try H.until(b, Protocol.EventKind.TurnFinished)
    H.close(b)
    host = try host_of(calls)
    stranger = try H.new_session(h)
    c = try H.subscribe(h, stranger)
    _ = try H.send(h, stranger, "Ping.")
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    other = try host_of(calls)
    try Test.eq(try host.retained.call(), [child])
    try Test.eq(try other.retained.call(), [])
    for id in [child]
      try Test.eq(kind_of(other.send.call(id, "Hi.")), Protocol.KIND_SESSION_NOT_FOUND)
      try Test.eq(kind_of(other.stop.call(id)), Protocol.KIND_SESSION_NOT_FOUND)
      try Test.eq(kind_of(other.delete.call(id)), Protocol.KIND_SESSION_NOT_FOUND)
      try Test.eq(kind_of(other.snapshot.call(id)), Protocol.KIND_SESSION_NOT_FOUND)
      try Test.eq(
        kind_of(other.watch.call(id, ["turn_finished"], ->(_seen: Core.Seen) { nil })),
        Protocol.KIND_SESSION_NOT_FOUND,
      )
    end

    resumed = try host.snapshot.call(child)
    Test.assert(resumed.history.map { |m| m.text }.join("\n").include?(ANSWER), "the parent lost its child")
  end
end

# A restart that cuts a retained child's turn while its tool runs ends it as `cancelled` in its file, without
# replaying its unfinished call and without starting a new turn. `agent_list` marks it `interrupted (cancelled)`,
# and the resumed turn reaches the model with the paired history but no dangling tool call: the file still holds
# exactly one `tool_started` with no `tool_finished` for it, the parked tool ran exactly once, and the resumed
# request carries the prior conversation with no `tool_calls` on the wire.
def test_an_interrupted_retained_child_does_not_replay_its_tool() -> Result[Void]
  pre_calls: Channel[Core.Call] = Channel.new(4)
  parked: Channel[Core.Call] = Channel.new(4)
  gate: Channel[Bool] = Channel.new(1)
  replies = ["agent_retain.sse", "block.sse", "spawn.sse", "text.sse", "text.sse", "text.sse"]
  pre = H.Setup(
    replies: replies,
    registry: some(with_spawn_and_block(pre_calls, parked, gate)),
    approvals: false,
    max_rounds: some(1),
  )

  H.using(pre) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    # `max_rounds: 1` ends the parent's turn right after its `agent` call, so the parent is done while the child
    # parks in `block`: the two model requests below are the parent's and then the child's, in that order.
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    started = try parked.recv(5000)
    child = try started.session.to_result("the parked call names no session")
    parent_request = try H.next_request(h)
    child_request = try H.next_request(h)
    try Test.assert(parent_request.body.include?("Go."), "the first request is not the parent's")
    try Test.assert(child_request.body.include?("Say hi."), "the second request is not the child's")
    # The cut lands while the tool runs; the stored records are checked after the restart below, once the
    # stopped server flushed them.

    # The fake answers from one shared script, so the post-restart requests continue its order; the fresh
    # channel below keeps the after-restart host isolated from anything sent before it.
    calls: Channel[Core.Call] = Channel.new(4)
    post = H.Setup(replies: replies, registry: some(with_spawn_and_block(calls, parked, gate)), approvals: false)
    H.restarted(h, post, "\n{cut") do |r|
      host = try host_of_after(r, parent, calls)
      try Test.assert(not calls.recv(0).ok?, "a second call reached the fresh channel")
      idle = try host.snapshot.call(child)
      try Test.eq(idle.turn_id, none)
      tools = retained_tools()
      ctx = retained_ctx(host, parent, r.work)
      listed = try tools.list.run.call(ctx, try JSON.parse("{}"))
      try Test.assert(listed.include?("#{child} interrupted (cancelled)"), "the list marks nothing: #{listed}")
      # No turn restarted on its own: the only model requests so far are the parent's own two.
      first = try H.next_request(r)
      second = try H.next_request(r)
      try Test.assert(first.body.include?("Ping."), "a child request ran before the parent's")
      try Test.assert(first.body.include?("spawn"), "the parent's turn lost the tool")
      try Test.assert(second.body.include?(child), "the parent's second request lost the child")
      # Neither the restart nor the turns above replayed the unfinished call: it ran exactly once.
      try Test.assert(not parked.recv(0).ok?, "the restart replayed the parked tool")
      # The cut landed while the tool ran: `tool_started` is saved, with no `tool_finished` for it.
      cut = try File.read_text(H.session_file(r, child))
      try Test.eq(cut.split("\"tool_started\"").size - 1, 1)
      try Test.eq(cut.split("\"tool_finished\"").size - 1, 0)
      resumed = try tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Again.\"}"))
      try Test.eq(resumed, child)
      woke = try H.until_history(r, parent, ["[retained as #{child}]"])
      try Test.assert(woke.include?("end_turn"), "the resumed turn did not end: #{clipped(woke)}")
      try Test.assert(woke.include?(ANSWER), "the resumed turn did not answer: #{clipped(woke)}")
      after_resume = try tools.list.run.call(ctx, try JSON.parse("{}"))
      try Test.assert(after_resume.include?("#{child} idle "), "resumed child stayed interrupted: #{after_resume}")
      try Test.assert(not after_resume.include?("interrupted"), "resumed child still interrupted: #{after_resume}")
      asked = (try H.next_request(r)).body
      try Test.assert(asked.include?("Say hi."), "the model lost the prior prompt")
      try Test.assert(asked.include?("Again."), "the model lost the follow-up")
      # The unfinished call is omitted from the wire history, not left dangling: no message carries a tool call.
      try Test.assert(not asked.include?("\"tool_calls\""), "the resumed request replays the cut call")
      text = try File.read_text(H.session_file(r, child))
      try Test.eq(text.split("\"tool_started\"").size - 1, 1)
      try Test.eq(text.split("\"tool_finished\"").size - 1, 0)
      Test.assert(not parked.recv(0).ok?, "the resumed turn replayed the parked tool")
    end
  end
end

# Without `retain` the child is not retained: its answer's wake names no retained id.
def test_a_child_without_retain_is_not_named_retained() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["agent_one.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    said = try H.until_history(h, parent, [ANSWER])
    _ = try H.idle(h, parent)
    Test.assert(not said.include?("[retained as"), "a plain child reads as retained")
  end
end

# A resume is refused before anything is sent when its folder is gone or when it would escape the parent's
# confinement or trust. A running child is not refused: the send queues into its turn, so here it passes
# admission and reaches the rig's send, which refuses it as no child session. A stranger's id and the session's
# own are refused as the handle refuses them.
def test_resume_refusals_are_explicit() -> Result[Void]
  running = retained_rig(
    ["kept"],
    ->(id: String) { ok(running_session(id).with(cwd: "/tmp", confine: false)) },
    ->(_name: String) { error("no env") },
    idle_session("parent"),
  )

  busy = running.send.run.call(running.ctx, try JSON.parse("{\"id\": \"kept\", \"text\": \"Again.\"}"))
  try Test.assert(message_of(busy).include?("no child session"), "a running child was refused at admission: #{busy}")

  gone = retained_rig(
    ["kept"],
    ->(id: String) { ok(idle_session(id).with(cwd: "/gone-xyz-retained-test")) },
    ->(_name: String) { error("no env") },
    idle_session("parent"),
  )

  missing = gone.send.run.call(gone.ctx, try JSON.parse("{\"id\": \"kept\", \"text\": \"Again.\"}"))
  Test.assert(message_of(missing).include?("is gone"), "a missing folder resumes: #{missing}")
end

def test_resume_refuses_a_confined_or_untrusted_escape() -> Result[Void]
  confined = retained_rig(
    ["kept"],
    ->(id: String) { ok(idle_session(id).with(cwd: "/")) },
    ->(_name: String) { error("no env") },
    Protocol.Session(
      id: "parent",
      cwd: "/tmp",
      model: "m",
      last_event_id: 0,
      turn_id: none,
      turn_from_event_id: none,
      pending_approvals: [],
      history: [],
      confine: true,
    ),
  )

  narrowing = confined.send.run.call(confined.ctx, try JSON.parse("{\"id\": \"kept\", \"text\": \"Again.\"}"))
  try Test.assert(
    message_of(narrowing).include?("outside this confined session's folder"),
    "a confined escape resumes: #{narrowing}",
  )

  untrusted = retained_rig(
    ["kept"],
    ->(id: String) { ok(idle_session(id).with(cwd: "/tmp")) },
    ->(_name: String) { error("no env") },
    idle_session("parent").with(cwd: "/"),
    ["/tmp"],
  )

  moving = untrusted.send.run.call(untrusted.ctx, try JSON.parse("{\"id\": \"kept\", \"text\": \"Again.\"}"))
  try Test.assert(
    message_of(moving).include?("outside this session's trust"),
    "an untrusted escape resumes: #{moving}",
  )

  stranger = retained_rig(
    [],
    ->(id: String) { error("no child session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND) },
    ->(_name: String) { error("no env") },
    idle_session("parent"),
  )

  denied = stranger.send.run.call(stranger.ctx, try JSON.parse("{\"id\": \"kept\", \"text\": \"Again.\"}"))
  Test.assert(message_of(denied).include?("no child session"), "a stranger's id resumes: #{denied}")
end

# Confinement on retained-child resume: a valid subdirectory of a confined parent can resume, a regular file or a
# symlink retargeted outside the parent is refused, and a parent that became confined propagates `confine: true`
# onto the child before sending.
def test_resume_confines_subdir_file_symlink_and_propagates_confine() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse", "text.sse", "text.sse", "text.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    try Dir.mkdir("#{h.work}/sub")
    try File.write_text("#{h.work}/file.txt", "not a dir\n")
    try symlink(h.base, "#{h.work}/escape_link")
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    # Create two retained children while parent is unconfined: one in a valid subdir, one in parent's own folder.
    sub_id = try host.create.call(Core.NewChild(cwd: some("#{h.work}/sub"), retain: some(true)))
    same_id = try host.create.call(Core.NewChild(retain: some(true)))
    try Test.eq((try host.snapshot.call(sub_id)).confine, false)
    # Now confine the parent via PATCH.
    change = Protocol.encode_update_session(Protocol.UpdateSession(confine: some(true)))
    try Test.eq((try H.call(h, "PATCH", Protocol.session_path(parent), change, H.auth(h))).status, 200)
    # A valid subdirectory of the confined parent must resume and inherit `confine: true`.
    resumed_sub = try tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{sub_id}\", \"text\": \"In sub.\"}"))
    try Test.eq(resumed_sub, sub_id)
    try Test.eq((try host.snapshot.call(sub_id)).confine, true)
    # Same-folder child also gets `confine: true` propagated on resume.
    resumed_same = try tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{same_id}\", \"text\": \"In root.\"}"))
    try Test.eq(resumed_same, same_id)
    try Test.eq((try host.snapshot.call(same_id)).confine, true)
    # A regular file is not a folder: refused.
    as_file = retained_rig(
      ["kept"],
      ->(id: String) { ok(idle_session(id).with(cwd: "#{h.work}/file.txt")) },
      ->(_name: String) { error("no env") },
      idle_session("parent").with(cwd: h.work, confine: true),
    )

    bad_file = as_file.send.run.call(as_file.ctx, try JSON.parse("{\"id\": \"kept\", \"text\": \"Hi.\"}"))
    try Test.assert(message_of(bad_file).include?("is gone"), "a regular file resumed: #{bad_file}")
    # A symlink retargeted outside the confined parent is refused.
    as_link = retained_rig(
      ["kept"],
      ->(id: String) { ok(idle_session(id).with(cwd: "#{h.work}/escape_link")) },
      ->(_name: String) { error("no env") },
      idle_session("parent").with(cwd: h.work, confine: true),
    )

    bad_link = as_link.send.run.call(as_link.ctx, try JSON.parse("{\"id\": \"kept\", \"text\": \"Hi.\"}"))
    Test.assert(
      message_of(bad_link).include?("outside this confined session's folder"),
      "a retargeted symlink resumed: #{bad_link}",
    )
  end
end

# A child's tool ceiling survives creation with a profile that sets `thinking:`/`model:`, parent profile `PATCH`,
# `/reload`, and server restart.
def test_retained_child_tool_ceiling_survives_patch_reload_and_restart() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = [
    "spawn.sse", "text.sse", "text.sse", "text.sse", "text.sse", "text.sse", "spawn.sse", "text.sse", "text.sse",
    "text.sse",
  ]

  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, profiles: true)
  H.using(setup) do |h|
    dir = "#{h.base}/config/finn/profiles"
    try write_file("#{dir}/reader.md", "---\ntools_deny: [write_file]\n---\n")
    try write_file("#{dir}/writer.md", "---\ntools_allow: [write_file, spawn]\nthinking: low\n---\n")
    parent = try H.new_session_in(h, h.work, profile: some("reader"))
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    child = try host.create.call(Core.NewChild(profile: some("writer"), retain: some(true)))
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    # First turn after creation (profile with `thinking: low` ran `SessionActor.update`).
    _ = try tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Turn 1.\"}"))
    first = tool_names((try H.next_request(h)).body)
    try settled(h, parent, child, 1)
    # The request of the parent's wake turn.
    _ = try H.next_request(h)
    try Test.eq([first.include?("spawn"), first.include?("write_file")], [true, false])
    # Widen parent via PATCH and run `/reload`: child's ceiling must stay enforced.
    widen = Protocol.encode_update_session(Protocol.UpdateSession(profile: some("build")))
    try Test.eq((try H.call(h, "PATCH", Protocol.session_path(parent), widen, H.auth(h))).status, 200)
    try Test.eq((try H.post(h, Protocol.RELOAD_PATH, "")).status, 200)
    _ = try tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Turn 2.\"}"))
    second = tool_names((try H.next_request(h)).body)
    try settled(h, parent, child, 2)
    # The request of the parent's wake turn.
    _ = try H.next_request(h)
    try Test.eq([second.include?("spawn"), second.include?("write_file")], [true, false])
    # Restart server: child's ceiling must still hold.
    after_calls: Channel[Core.Call] = Channel.new(4)
    post = H.Setup(replies: replies, registry: some(with_spawn(after_calls)), approvals: false, profiles: true)
    H.restarted(h, post, "") do |r|
      after_host = try host_of_after(r, parent, after_calls)
      _ = try H.next_request(r)
      _ = try H.next_request(r)
      after_tools = retained_tools()
      after_ctx = retained_ctx(after_host, parent, r.work)
      _ = try after_tools.send.run.call(after_ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Turn 3.\"}"))
      third = tool_names((try H.next_request(r)).body)
      try settled(r, parent, child, 3)
      Test.eq([third.include?("spawn"), third.include?("write_file")], [true, false])
    end
  end
end

# Two concurrent `agent_send` calls on an idle retained child cannot both be admitted for it: one starts the held
# turn and the other is refused as another send in flight, before the held reply is released.
def test_concurrent_agent_send_on_idle_retained_child_refuses_second_immediately() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    tools = retained_tools()
    ctx = retained_ctx(host, parent, h.work)
    child = try host.create.call(Core.NewChild(retain: some(true)))
    results: Channel[Result[String]] = Channel.new(2)
    payload = try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Go.\"}")
    t1 = Task.spawn(-> { _ = results.send(tools.send.run.call(ctx, payload), 5000) })
    t2 = Task.spawn(-> { _ = results.send(tools.send.run.call(ctx, payload), 5000) })
    # Both answer while the winner's turn is still held on its model reply.
    both = [try results.recv(3000), try results.recv(3000)]
    Task.await(t1)
    Task.await(t2)
    refused = both.select { |r| not r.ok? }
    try Test.eq(refused.size, 1)
    try Test.assert(message_of(refused[0]).include?("in flight"), "unexpected refusal: #{refused[0]}")
    try Test.eq(both.select { |r| r.ok? }.map { |r| r.unwrap_or("") }, [child])
    H.release(h)
    _ = try H.until_history(h, parent, ["[retained as #{child}]"])
    _ = try H.idle(h, parent)
    ok()
  end
end

# Resuming an idle retained child, or sending a follow-up to an idle open one, enforces `FINN_SUBAGENTS_MAX`
# (`limits.max`): while another child holds the cap, the follow-up is refused, and once the slot frees it succeeds.
def test_resume_and_followup_respect_subagents_max_cap() -> Result[Void]
  try followup_respects_subagents_max_cap(true)
  followup_respects_subagents_max_cap(false)
end

def followup_respects_subagents_max_cap(retain: Bool) -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse", "text.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    tools = retained_tools(some(Agents.Limits(max: 1, timeout_ms: 0)))
    ctx = retained_ctx(host, parent, h.work)
    idle_child = try host.create.call(Core.NewChild(retain: some(retain)))
    # Start one async child holding the single slot.
    started = try tools.agent.run.call(ctx, try JSON.parse("{\"tasks\": [{\"prompt\": \"Hold.\"}]}"))

    running_child = started.split("\n")[0].split(" ")[0]
    refused = tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{idle_child}\", \"text\": \"Resume.\"}"))
    try Test.assert(not refused.ok?, "capped resume succeeded: #{refused}")
    try Test.assert(message_of(refused).include?("at most 1 subagents"), "unexpected cap message: #{refused}")
    # A follow-up that joins the running turn takes no slot.
    joined = tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{running_child}\", \"text\": \"Also.\"}"))
    try Test.eq(joined, ok(running_child))
    # Release the running child, wait for it to finish, then resume succeeds.
    c = try H.subscribe(h, running_child)
    p = try H.subscribe(h, parent)
    H.release(h)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    p = try H.until(p, Protocol.EventKind.TurnFinished)
    H.close(p)
    resumed = try tools.send.run.call(ctx, try JSON.parse("{\"id\": \"#{idle_child}\", \"text\": \"Resume.\"}"))
    try Test.eq(resumed, idle_child)
    _ = try H.until_history(h, parent, ["#{idle_child} (local/"])
    _ = try H.idle(h, parent)
    ok()
  end
end

# Forking a retained child produces an independent session: it clears `retained` and `ceiling`, appears in the
# session list, and exposes tools the parent's ceiling hid.
def test_fork_of_retained_child_clears_retained_and_ceiling() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, profiles: true)
  H.using(setup) do |h|
    dir = "#{h.base}/config/finn/profiles"
    try write_file("#{dir}/reader.md", "---\ntools_deny: [write_file]\n---\n")
    parent = try H.new_session_in(h, h.work, profile: some("reader"))
    host = try host_of_after(h, parent, calls)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    child = try host.create.call(Core.NewChild(profile: some("build"), retain: some(true)))
    fork_resp = try H.post(h, Protocol.fork_path(child), "{}")
    try Test.eq(fork_resp.status, 201)
    forked = (try Protocol.decode_branched(fork_resp.text)).id
    listed = (try H.get(h, Protocol.SESSIONS_PATH)).text
    try Test.assert(listed.include?(forked), "forked session is hidden from session list: #{listed}")
    try Test.assert(not (try host.retained.call()).include?(forked), "forked session is still listed as retained")
    f = try H.subscribe(h, forked)
    _ = try H.send(h, forked, "In fork.")
    f = try H.until(f, Protocol.EventKind.TurnFinished)
    H.close(f)
    offered = tool_names((try H.next_request(h)).body)
    try Test.assert(offered.include?("write_file"), "fork kept parent ceiling: #{offered.join(", ")}")
    Test.assert(offered.include?("agent"), "fork still hides subagent tools: #{offered.join(", ")}")
  end
end

# A retained child in a managed worktree shows `worktree: PATH (branch NAME)` in `agent_list` and leaves the
# worktree and branch intact on `agent_delete`.
def test_retained_child_in_worktree_listed_and_kept_on_delete() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse"]
  setup = H.Setup(
    replies: replies,
    registry: some(with_spawn(calls)),
    approvals: false,
    skills: true,
    trust: some(["work"]),
  )

  H.using(setup) do |h|
    try init_repo(h.work)
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    child = try host.create.call(Core.NewChild(worktree: some(Spec.Worktree()), retain: some(true)))
    child_cwd = (try host.snapshot.call(child)).cwd
    tools = retained_tools()
    ctx = Spec.Context(
      root: h.work,
      env: ->(name: String) { H.fake_env(name) },
      host: some(host),
      session: some(parent),
    )

    listed = try tools.list.run.call(ctx, try JSON.parse("{}"))
    try Test.assert(listed.include?("worktree: #{child_cwd} (branch finn/"), "list omits worktree: #{listed}")
    deleted = try tools.delete.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\"}"))
    try Test.assert(deleted.include?("is left in place"), "delete omits leftover note: #{deleted}")
    try Test.eq((try H.get(h, Protocol.session_path(child))).status, 404)
    try Test.assert(not File.stat(H.session_file(h, child)).ok?, "deleted child file stayed")
    kept = try git(h.work, ["worktree", "list", "--porcelain"])
    Test.assert(kept.include?(child_cwd), "agent_delete removed the worktree: #{kept}")
  end
end

# An orphaned retained child whose parent file is gone on disk is swept on restart.
def test_orphan_retained_child_swept_on_restart() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    child = try host.create.call(Core.NewChild(retain: some(true)))
    try Test.assert(File.stat(H.session_file(h, child)).ok?, "retained child file missing")
    try Path.remove(H.session_file(h, parent))
    H.restarted(h, setup, "") do |r|
      try Test.eq((try H.get(r, Protocol.session_path(child))).status, 404)
      Test.assert(not File.stat(H.session_file(r, child)).ok?, "orphan child file was not swept on restart")
    end
  end
end

# A retained child whose explicit folder was removed before restart can still be deleted with `agent_delete` and
# disappears from `agent_list`, while a stranger's id, the session's own id, and an already-deleted id stay refused.
def test_missing_folder_retained_child_can_be_deleted_after_restart() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "spawn.sse", "text.sse", "spawn.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)
  H.using(setup) do |h|
    gone = "#{h.work}/gone_dir"
    try Dir.mkdir(gone)
    parent = try H.new_session(h)
    stranger = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    child = try host.create.call(Core.NewChild(cwd: some(gone), retain: some(true)))
    try Test.assert(File.stat(H.session_file(h, child)).ok?, "retained child file missing")
    try Path.remove(gone)
    post_calls: Channel[Core.Call] = Channel.new(4)
    post = H.Setup(replies: replies, registry: some(with_spawn(post_calls)), approvals: false)
    H.restarted(h, post, "") do |r|
      parent_host = try host_of_after(r, parent, post_calls)
      stranger_host = try host_of_after(r, stranger, post_calls)
      tools = retained_tools()
      parent_ctx = retained_ctx(parent_host, parent, r.work)
      stranger_ctx = retained_ctx(stranger_host, stranger, r.work)
      # Before delete, `agent_list` still shows the missing-folder child.
      before = try tools.list.run.call(parent_ctx, try JSON.parse("{}"))
      try Test.assert(before.include?(child), "missing-folder child absent before delete: #{before}")
      # Sending to the unloaded missing-folder child is refused with guidance to `agent_delete`.
      sent = tools.send.run.call(parent_ctx, try JSON.parse("{\"id\": \"#{child}\", \"text\": \"Ping.\"}"))
      try Test.assert(not sent.ok?, "send to missing-folder child succeeded: #{sent}")
      try Test.assert(message_of(sent).include?("agent_delete"), "unexpected send refusal: #{sent}")
      # A stranger cannot delete another parent's missing-folder child, and neither can a session delete itself.
      denied = tools.delete.run.call(stranger_ctx, try JSON.parse("{\"id\": \"#{child}\"}"))
      try Test.assert(not denied.ok?, "stranger deleted missing-folder child: #{denied}")
      try Test.assert(File.stat(H.session_file(r, child)).ok?, "stranger removed child file")
      self_del = tools.delete.run.call(parent_ctx, try JSON.parse("{\"id\": \"#{parent}\"}"))
      try Test.assert(not self_del.ok?, "parent deleted itself: #{self_del}")
      # The parent deletes its own missing-folder child cleanly without needing to load its actor.
      deleted = try tools.delete.run.call(parent_ctx, try JSON.parse("{\"id\": \"#{child}\"}"))
      try Test.eq(deleted, "deleted #{child}")
      try Test.assert(not File.stat(H.session_file(r, child)).ok?, "deleted child file stayed")
      try Test.eq((try H.get(r, Protocol.session_path(child))).status, 404)
      after = try tools.list.run.call(parent_ctx, try JSON.parse("{}"))
      try Test.eq(after, "no retained subagents")
      # Deleting the already-deleted id again is refused.
      again = tools.delete.run.call(parent_ctx, try JSON.parse("{\"id\": \"#{child}\"}"))
      Test.assert(not again.ok?, "already-deleted child deleted twice: #{again}")
    end
  end
end

# An explicit `cwd` subdirectory inside a Git repository is listed as `cwd:` (not `worktree:`) and deleted with the
# folder leftover note (never recommending `git worktree remove` or `git branch -d`).
def test_explicit_cwd_subdir_in_git_repo_is_not_listed_as_worktree() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse"]
  setup = H.Setup(
    replies: replies,
    registry: some(with_spawn(calls)),
    approvals: false,
    skills: true,
    trust: some(["work"]),
  )

  H.using(setup) do |h|
    try init_repo(h.work)
    sub = "#{h.work}/sub"
    try Dir.mkdir(sub)
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    child = try host.create.call(Core.NewChild(cwd: some(sub), retain: some(true)))
    sub_cwd = (try host.snapshot.call(child)).cwd
    tools = retained_tools()
    ctx = Spec.Context(
      root: h.work,
      env: ->(name: String) { H.fake_env(name) },
      host: some(host),
      session: some(parent),
    )

    listed = try tools.list.run.call(ctx, try JSON.parse("{}"))
    try Test.assert(listed.include?("cwd: #{sub_cwd}"), "list omits explicit cwd: #{listed}")
    try Test.assert(not listed.include?("worktree:"), "list misclassified subdir as worktree: #{listed}")
    deleted = try tools.delete.run.call(ctx, try JSON.parse("{\"id\": \"#{child}\"}"))
    try Test.assert(
      deleted.include?("its folder #{sub_cwd} is left in place"),
      "delete omits folder leftover note: #{deleted}",
    )

    try Test.assert(not deleted.include?("git worktree remove"), "delete suggested worktree remove: #{deleted}")
    try Test.assert(not deleted.include?("git branch -d"), "delete suggested branch delete: #{deleted}")
    Test.assert(File.stat(sub_cwd).ok?, "delete removed explicit subdir")
  end
end

# Two concurrent `agent_send` resumes of distinct idle retained children with `FINN_SUBAGENTS_MAX=1` cannot both
# pass the cap check: one starts its turn and the other is refused with the cap message, verified both with a
# deterministic barrier at `resume_allowed` and end-to-end against a real server.
def test_concurrent_resumes_of_distinct_children_respect_subagents_max() -> Result[Void]
  for _round in 1..3
    try deterministic_distinct_resume_cap_race()
  end

  server_distinct_resume_cap_race()
end

private

## The `agent`, `agent_send`, `agent_list` and `agent_delete` tools on fresh tables, as after a server restart.
struct RetainedTools
  agent: Spec.Tool
  send: Spec.Tool
  stop: Spec.Tool
  list: Spec.Tool
  delete: Spec.Tool
end

## A rig whose `retained` lists `kept` and whose snapshots come from `seen`, for the refusal tests.
struct Rig
  send: Spec.Tool
  ctx: Spec.Context
end

def retained_tools(limits: Optional[Agents.Limits] = none) -> RetainedTools
  tools = Agents.tools(
    -> { [] },
    limits.unwrap_or(Agents.Limits(max: 0, timeout_ms: 0)),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
  )

  RetainedTools(agent: tools[0], send: tools[1], stop: tools[2], list: tools[3], delete: tools[4])
end

def retained_ctx(host: Core.Host, session: String, root: String) -> Spec.Context
  Spec.Context(root: root, env: ->(_name: String) { error("no env") }, host: some(host), session: some(session))
end

# The host of a turn the restarted server runs for `parent`: the model calls `spawn`, as at first start.
def host_of_after(h: H.Harness, parent: String, calls: Channel[Core.Call]) -> Result[Core.Host]
  b = try H.subscribe(h, parent)
  _ = try H.send(h, parent, "Ping.")
  b = try H.until(b, Protocol.EventKind.TurnFinished)
  H.close(b)
  host_of(calls)
end

## A rig whose snapshots come from `seen`: `idle_session` is the child or the parent with no turn running.
def retained_rig(
  kept: List[String],
  seen: Fn[String, Result[Protocol.Session]],
  env: Fn[String, Result[String]],
  own: Protocol.Session,
  trusted: List[String] = [],
) -> Rig
  host = Spec.Host(
    create: ->(_child: Spec.NewChild) { error("no child starts here") },
    send: ->(id: String, _text: String) { error("no child session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND) },
    stop: ->(_id: String) { error("no child stops here") },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      return seen.call(id) if id != "parent"

      ok(own)
    },
    watch: ->(_id: String, _names: List[String], _handler: Fn[Spec.Seen, Void]) { ok() },
    retained: -> { ok(kept) },
  )

  tools = Agents.tools(
    -> { [] },
    Agents.Limits(max: 0, timeout_ms: 0),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
    trusted,
  )

  ctx = Spec.Context(root: "/tmp", env: env, host: some(host), session: some("parent"))
  Rig(send: tools[1], ctx: ctx)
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

def running_session(id: String) -> Protocol.Session = idle_session(id).with(turn_id: some("turn-1"))

# The child id the parent's file names besides its own: the forwarded events carry it.
# Waits until the parent has heard `n` answers of the retained child in all, and its wake turn is over.
def settled(h: H.Harness, parent: String, child: String, n: Int) -> Result[Void]
  _ = try H.idle(h, child)
  _ = try H.until_history(h, parent, ["[retained as #{child}]"], n)
  _ = try H.idle(h, parent)
  ok()
end

def child_from_file(h: H.Harness, parent: String) -> Result[String]
  text = try File.read_text(H.session_file(h, parent))
  # The id leads its line of the `agent` answer, before any ` (retained)`.
  for piece in text.split("\"")
    word = piece.split(" ")[0]
    return ok(word) if word.start_with?("s") and word.include?("-") and word.length < 20 and word != parent
  end

  error("the parent's file names no child")
end

def with_spawn(calls: Channel[Core.Call]) -> Core.Registry = Core.registry() |> Core.add_tool(spawn_tool(calls))

# The `spawn` tool that hands the test its host, beside a `block` tool that parks its run.
def with_spawn_and_block(calls: Channel[Core.Call], parked: Channel[Core.Call], gate: Channel[Bool]) -> Core.Registry
  Core.registry()
    |> Core.add_tool(spawn_tool(calls))
    |> Core.add_tool(block_tool(parked, gate))
end

# A test-only tool that parks its run: it hands the test its call, then waits for a gate the test never opens
# before the restart, so the cut lands with `tool_started` saved and no `tool_finished`. The wait is bounded, as
# a held fake reply is: afterwards the old turn ends against the stopped server.
def block_tool(parked: Channel[Core.Call], gate: Channel[Bool]) -> Core.Tool
  Core.Tool(
    name: "block",
    description: "Parks its run until the test restarts the server.",
    input_schema: JSON.object({"type": JSON.from("object")}),
    asks: false,
    run: ->(call: Core.Call) {
      _ = parked.send(call, 5000)
      _ = gate.recv(5000)
      ok("blocked")
    },
    target: ->(_call: Core.Call) { ok("") },
  )
end

# A tool that gives the test the call, with its handle.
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

def host_of(calls: Channel[Core.Call]) -> Result[Core.Host] = host_of_call(try calls.recv(5000))

def host_of_call(call: Core.Call) -> Result[Core.Host] = call.host.to_result("the call has no host")

def kind_of[T](result: Result[T]) -> String
  case result
    ok(_) -> "ok"
    error(e) -> e.kind
  end
end

def message_of[T](result: Result[T]) -> String
  case result
    ok(_) -> ""
    error(e) -> e.message
  end
end

def clipped(body: String) -> String = body.slice(0, [body.length, 400].min.unwrap!)

def write_file(path: String, text: String) -> Result[Void]
  parts = path.split("/")
  dir = parts.take(parts.size - 1).join("/")
  try mkdirs(dir)
  File.write_text(path, text)
end

def mkdirs(dir: String) -> Result[Void]
  return ok() if dir.empty? or File.stat(dir).ok?

  parts = dir.split("/")
  try mkdirs(parts.take(parts.size - 1).join("/"))
  Dir.mkdir(dir)
end

def symlink(target: String, link_path: String) -> Result[Void]
  process = try Process.spawn_captured("/bin/ln", ["-s", target, link_path], Process.Options(timeout_ms: 5000))
  out = Process.output(process, 5000)
  exit = Process.wait(process, 5000)
  Process.close(process)
  _ = try out
  case exit
    ok(0) -> ok()
    ok(code) -> error("ln -s exited #{code}")
    error(e) -> error("ln -s failed: #{e.message}")
  end
end

def tool_names(body: String) -> List[String]
  json = JSON.parse(body).unwrap_or(JSON.object({}))
  listed: List[JSON.Value] = JSON.list(JSON.get(json, "tools").unwrap_or(JSON.array([]))).unwrap_or([])
  listed.map { |item|
    case JSON.get(item, "function")
      ok(fn_obj) -> JSON.string(JSON.get(fn_obj, "name").unwrap_or(JSON.from(""))).unwrap_or("")
      error(_) -> JSON.string(JSON.get(item, "name").unwrap_or(JSON.from(""))).unwrap_or("")
    end
  }
end

def git(dir: String, args: List[String]) -> Result[String]
  options = Process.Options(chdir: dir, pgroup: true, timeout_ms: 10000)
  process = try Process.spawn_captured("/usr/bin/env", ["GIT_TERMINAL_PROMPT=0", "git"] + args, options)
  result = case Process.output(process, 10000)
    ok(out) -> report_git(out, Process.wait(process, 5000), args)
    error(e) ->
      _ = Process.signal_group(process, System.Signal.Kill)
      error("git #{args.join(" ")}: #{e.message}")
  end

  Process.close(process)
  result
end

def report_git(out: Process.Output, exit: Result[Int], args: List[String]) -> Result[String]
  case exit
    ok(0) -> ok(out.stdout.strip)
    ok(status) -> error("git #{args.join(" ")}: exit #{status}\n#{out.stderr}")
    error(e) -> error("git #{args.join(" ")}: #{e.message}")
  end
end

def init_repo(dir: String) -> Result[Void]
  _ = try git(dir, ["init", "-q"])
  _ = try git(dir, ["config", "user.email", "test@example.com"])
  _ = try git(dir, ["config", "user.name", "Test"])
  try File.write_text("#{dir}/base.txt", "base\n")
  _ = try git(dir, ["add", "base.txt"])
  _ = try git(dir, ["-c", "commit.gpgsign=false", "commit", "-qm", "base"])
  ok()
end

def deterministic_distinct_resume_cap_race() -> Result[Void]
  arrived: Channel[Bool] = Channel.new(2)
  barrier: Channel[Bool] = Channel.new(2)
  send_gate: Channel[Bool] = Channel.new(2)
  held: ATS[String, Bool] = ATS.new()
  running: ATS[String, String] = ATS.new()
  host = Spec.Host(
    create: ->(_child: Spec.NewChild) { error("no child starts here") },
    send: ->(id: String, _text: String) {
      running.put(id, "turn-1")
      if held.put_new("first", true)
        _ = send_gate.recv(3000)
      end

      ok(Protocol.MessageAccepted(turn_id: "turn-1"))
    },
    stop: ->(_id: String) { ok(false) },
    delete: ->(_id: String) { ok() },
    snapshot: ->(id: String) {
      if id == "parent"
        _ = arrived.send(true, 3000)
        _ = barrier.recv(3000)
        return ok(idle_session("parent"))
      end

      case running.get(id)
        ok(turn) -> ok(idle_session(id).with(turn_id: some(turn)))
        error(_) -> ok(idle_session(id))
      end
    },
    watch: ->(_id: String, _names: List[String], _handler: Fn[Spec.Seen, Void]) { ok() },
    retained: -> { ok(["c1", "c2"]) },
  )

  tools = Agents.tools(
    -> { [] },
    Agents.Limits(max: 1, timeout_ms: 0),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    ATS.new(),
    Agents.Saving(port: none, wanted: ATS.new(), timers: ATS.new()),
  )

  send_tool = tools[1]
  ctx = Spec.Context(
    root: "/tmp",
    env: ->(_name: String) { error("no env") },
    host: some(host),
    session: some("parent"),
  )

  p1 = try JSON.parse("{\"id\": \"c1\", \"text\": \"Go.\"}")
  p2 = try JSON.parse("{\"id\": \"c2\", \"text\": \"Go.\"}")
  results: Channel[Result[String]] = Channel.new(2)
  t1 = Task.spawn(-> { _ = results.send(send_tool.run.call(ctx, p1), 5000) })
  t2 = Task.spawn(-> { _ = results.send(send_tool.run.call(ctx, p2), 5000) })
  _ = try arrived.recv(3000)
  _ = try arrived.recv(3000)
  _ = barrier.send(true, 1000)
  _ = barrier.send(true, 1000)
  first = try results.recv(3000)
  _ = send_gate.send(true, 1000)
  second = try results.recv(3000)
  Task.await(t1)
  Task.await(t2)
  try Test.assert(not first.ok?, "second concurrent distinct resume was not capped: #{first}")
  try Test.assert(message_of(first).include?("at most 1 subagents"), "unexpected cap message: #{first}")
  Test.assert(second.ok?, "winning concurrent distinct resume failed: #{second}")
end

def server_distinct_resume_cap_race() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false, max_rounds: some(1))
  H.using(setup) do |h|
    parent = try H.new_session(h)
    host = try host_of_after(h, parent, calls)
    tools = retained_tools(some(Agents.Limits(max: 1, timeout_ms: 0)))
    ctx = retained_ctx(host, parent, h.work)
    c1 = try host.create.call(Core.NewChild(retain: some(true)))
    c2 = try host.create.call(Core.NewChild(retain: some(true)))
    results: Channel[Result[String]] = Channel.new(2)
    p1 = try JSON.parse("{\"id\": \"#{c1}\", \"text\": \"First.\"}")
    p2 = try JSON.parse("{\"id\": \"#{c2}\", \"text\": \"Second.\"}")
    t1 = Task.spawn(-> { _ = results.send(tools.send.run.call(ctx, p1), 5000) })
    t2 = Task.spawn(-> { _ = results.send(tools.send.run.call(ctx, p2), 5000) })
    # Both answer while the winner's turn is still held on its model reply.
    both = [try results.recv(3000), try results.recv(3000)]
    Task.await(t1)
    Task.await(t2)
    refused = both.select { |r| not r.ok? }
    try Test.eq(refused.size, 1)
    try Test.assert(message_of(refused[0]).include?("at most 1 subagents"), "unexpected cap message: #{refused[0]}")
    winner = both.select { |r| r.ok? }.map { |r| r.unwrap_or("") }
    try Test.assert(winner == [c1] or winner == [c2], "no winning distinct resume: #{winner}")
    H.release(h)
    _ = try H.until_history(h, parent, ["[retained as #{winner[0]}]"])
    _ = try H.idle(h, parent)
    ok()
  end
end
