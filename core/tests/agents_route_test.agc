## Functional tests for `GET /v1/sessions/:id/agents` and `POST /v1/sessions/:id/agents/:child/stop`.

import Protocol from "pkg/protocol/protocol"
import Core from "../src/core"
import H from "support/harness"

def test_agents_route_lists_oldest_first_stops_running_and_rejects_strangers() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "text.sse@hold", "text.sse"]
  registry = Core.registry() |> Core.add_tool(spawn_tool(calls))
  H.using(H.Setup(replies: replies, registry: some(registry), approvals: false)) do |h|
    parent = try H.new_session(h)
    stranger = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Spawn.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    host = try (try calls.recv(5000)).host.to_result("the call has no host")

    c1 = try host.create.call(Core.NewChild(retain: some(true)))
    c2 = try host.create.call(Core.NewChild(retain: some(true), profile: some("plan")))
    c3 = try host.create.call(Core.NewChild(retain: some(false)))

    # Start a held turn on c1 so c1 is running while c2 and c3 stay idle.
    c1_events = try H.subscribe(h, c1)
    _ = try host.send.call(c1, "Hold on.")
    c1_events = try H.until(c1_events, Protocol.EventKind.TurnStarted)
    H.close(c1_events)

    listed_ans = try H.get(h, Protocol.agents_path(parent))
    try Test.eq(listed_ans.status, 200)
    listed = try Protocol.decode_agent_list(listed_ans.text)
    try Test.eq(listed.agents.map { |agent| agent.id }, [c1, c2, c3])
    try Test.eq(listed.agents.map { |agent| agent.state }, ["running", "idle", "idle"])
    try Test.eq(listed.agents.map { |agent| agent.running_ms.some? }, [true, false, false])
    try Test.eq(listed.agents.map { |agent| agent.retained }, [true, true, false])
    try Test.eq(listed.agents.map { |agent| agent.profile }, ["build", "plan", "build"])
    try Test.assert(not listed.agents[0].provider.empty? and not listed.agents[0].model.empty?, "missing model")

    # Stop the running child; release the held reply so the fake model server stays clean.
    stop_c1 = try H.post(h, Protocol.stop_agent_path(parent, c1), "")
    try Test.eq(stop_c1.status, 200)
    try Test.eq(Protocol.decode_stopped(stop_c1.text), ok(Protocol.Stopped(stopped: true)))
    H.release(h)
    _ = try H.idle(h, c1)

    after_stop = try Protocol.decode_agent_list((try H.get(h, Protocol.agents_path(parent))).text)
    try Test.assert(after_stop.agents[0].state != "running", "c1 still running: #{after_stop.agents[0].state}")
    try Test.eq(after_stop.agents[0].running_ms, none)

    # Stopping an already-idle child returns stopped: false.
    stop_c2 = try H.post(h, Protocol.stop_agent_path(parent, c2), "")
    try Test.eq(stop_c2.status, 200)
    try Test.eq(Protocol.decode_stopped(stop_c2.text), ok(Protocol.Stopped(stopped: false)))

    # Child's own session history is reachable, and its own agents list is empty.
    child_snap = try H.session(h, c1)
    try Test.assert(not child_snap.history.empty?, "c1 history should not be empty")
    child_agents = try Protocol.decode_agent_list((try H.get(h, Protocol.agents_path(c1))).text)
    try Test.eq(child_agents.agents, [])

    # Stranger stop and unknown session list return 404.
    stranger_stop = try H.post(h, Protocol.stop_agent_path(stranger, c1), "")
    try Test.eq(stranger_stop.status, 404)
    missing_stop = try H.post(h, Protocol.stop_agent_path(parent, "nope"), "")
    try Test.eq(missing_stop.status, 404)
    missing_list = try H.get(h, Protocol.agents_path("nope"))
    Test.eq(missing_list.status, 404)
  end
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
