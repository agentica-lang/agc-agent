import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Catalog from "../src/providers/catalog"
import Config from "../src/config/config"
import Core from "../src/core"
import Builtins from "../src/session/builtins"
import Jobs from "../src/tools/jobs"
import Extensions from "../src/config/registry"
import Translate from "../src/http/opencode_sessions"
import Fake from "support/fake_llm"
import S from "support/mcp_fakes"
import H from "support/harness"

AUTH = HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")
JSON_TYPE = HTTP.Header(name: "Content-Type", value: "application/json")

struct Reply
  status: Int
  text: String
end

def call(h: H.Harness, method: String, path: String, body: String) -> Result[Reply]
  options = HTTP.ClientOptions(timeout_ms: 10000)
  got = try Exchange.whole(method, "#{h.compat_url}#{path}", body.bytes, [AUTH, JSON_TYPE], options)
  ok(Reply(status: got.status, text: try String.from_bytes(got.body)))
end

def get(h: H.Harness, path: String) -> Result[Reply] = call(h, "GET", path, "")

def post(h: H.Harness, path: String, body: String) -> Result[Reply] = call(h, "POST", path, body)

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def text_of(json: JSON.Value, key: String) -> String = JSON.string(field(json, key)).unwrap_or("")

def int_of(json: JSON.Value, key: String) -> Int = JSON.int(field(json, key)).unwrap_or(0)

def bool_of(json: JSON.Value, key: String) -> Bool = JSON.bool(field(json, key)).unwrap_or(false)

def keys_of(json: JSON.Value) -> List[String]
  case JSON.node(json)
    JSON.Node.Object(map) -> map.keys.sort
    _ -> []
  end
end

def items_of(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(list) -> list
    _ -> []
  end
end

def data_of(reply: Reply) -> Result[JSON.Value] = ok(field(try JSON.parse(reply.text), "data"))

def oc_session(id: String) -> String = "ses_#{id}"

def located(h: H.Harness, path: String) -> String = "#{path}?location%5Bdirectory%5D=#{h.work}"

def session_not_found(reply: Reply) -> Result[Void]
  try Test.eq(reply.status, 404)
  body = try JSON.parse(reply.text)
  try Test.eq(text_of(body, "_tag"), "SessionNotFoundError")
  Test.eq(text_of(body, "sessionID"), "ses_nope")
end

## The models.dev catalog of the fixtures, served on localhost: body runs with it started and loaded.
def with_catalog(body: Fn[Catalog.Catalog, Result[Void]]) -> Result[Void]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  dir = "#{tmp}/core-compat-window-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  json = try Fake.fixture("models_dev/api.json")
  handler = ->(_request: HTTP.Request) {
    ok(HTTP.Response(status: 200, headers: [HTTP.Header(name: "Content-Type", value: "application/json")], body: json))
  }

  http = try HTTP.serve("127.0.0.1", 0, HTTP.app(handler))
  catalog = Catalog.start(
    Catalog.Options(url: "http://127.0.0.1:#{HTTP.local_port(http)}/api.json", cache: "#{dir}/models.json"),
  )

  result = body.call(catalog)
  Catalog.stop(catalog)
  HTTP.close_server(http)
  _ = HTTP.wait(http)
  _ = Path.remove(dir)
  result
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

def host_of(calls: Channel[Core.Call]) -> Result[Core.Host]
  call = try calls.recv(5000)
  call.host.to_result("the call has no host")
end

def reader(dir: String) -> Fn[String, Result[String]]
  ->(name: String) {
    return ok("#{dir}/xdg") if name == "XDG_CONFIG_HOME"
    return ok("#{dir}/mcp.json") if name == "FINN_MCP_CONFIG"

    System.env(name)
  }
end

def wired(mounted: Builtins.Mounted) -> H.Setup
  H.Setup(
    replies: [],
    registry: some(mounted.served.registry),
    late_tools: Extensions.late_tools(mounted.served),
    reloads: [mounted.reload],
    mcp: some(mounted.control),
    compat_password: "secret",
  )
end

def write_skill(h: H.Harness) -> Result[Void]
  try Dir.mkdir_private("#{h.work}/.finn")
  try Dir.mkdir_private("#{h.work}/.finn/skills")
  try Dir.mkdir_private("#{h.work}/.finn/skills/demo")
  try File.write_text(
    "#{h.work}/.finn/skills/demo/SKILL.md",
    "---\nname: demo\ndescription: A demo skill for tests.\n---\nBody text here.\n",
  )

  ok()
end

# The context reads of a session with two turns: `context/usage` measures the last model call when Finn has one
# and estimates the rest (the prompt parts are not mounted, so its source is `estimated`), `context` is the
# message list without paging, and `context/raw` indexes the same messages with growing character estimates.
# The lists answer their shapes with what Finn has (a real discovered skill, no MCP control, no commands, no
# forms, no usage limits), the goal RPC says there is no goal, push has no device, and an unknown rpcID or
# method is an RpcError. An unknown session is the SessionNotFoundError of `get_session` on every route.
def test_the_context_reads_and_the_lists_answer_their_shapes() -> Result[Void]
  setup = H.Setup(
    replies: ["text.sse", "text.sse"],
    compat_password: "secret",
    approvals: false,
    skills: true,
    profiles: true,
    docs: true,
    context_window: 32768,
  )

  H.using(setup) do |h|
    try write_skill(h)
    try Dir.mkdir_private("#{h.work}/.finn/commands")
    try File.write_text("#{h.work}/.finn/commands/demo.md", "---\ndescription: Demo command.\n---\nDo the demo.\n")
    try Dir.mkdir_private("#{h.base}/docs")
    try File.write_text("#{h.base}/docs/guide.md", "---\ndescription: The guide page.\n---\nGuide.\n")
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Alpha turn.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Beta turn.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    history = (try H.session(h, id)).history

    usage_reply = try get(h, "/api/experimental/session/#{oc_id}/context/usage")
    try Test.eq(usage_reply.status, 200)
    usage_body = try JSON.parse(usage_reply.text)
    try Test.eq(keys_of(usage_body), ["data"])
    usage = field(usage_body, "data")
    try Test.eq(
      keys_of(usage),
      [
        "buckets", "cache", "compacted", "compactionCount", "estimatedTotal", "media", "prompt", "sessionID", "steps",
        "throughSeq", "window",
      ],
    )

    try Test.eq(text_of(usage, "sessionID"), oc_id)
    try Test.eq(int_of(usage, "throughSeq"), history.size - 1)
    try Test.eq(bool_of(usage, "compacted"), false)
    try Test.eq(int_of(usage, "compactionCount"), 0)
    try Test.assert(int_of(usage, "estimatedTotal") > 0, "the estimated total: #{usage_reply.text}")
    window = field(usage, "window")
    try Test.eq(keys_of(window), ["lastOutput", "lastReasoning", "limit", "measured", "model"])
    try Test.eq(int_of(window, "limit"), 32768)
    try Test.assert(
      int_of(window, "measured") <= int_of(window, "limit"),
      "the measured context passes the limit: #{usage_reply.text}",
    )

    try Test.eq(int_of(window, "lastReasoning"), 0)
    try Test.eq(text_of(field(window, "model"), "id"), "qwen2.5-0.5b-instruct")
    try Test.assert(not text_of(field(window, "model"), "providerID").empty?, "the model ref: #{usage_reply.text}")
    cache = field(usage, "cache")
    try Test.eq(keys_of(cache), ["last", "misses", "session"])
    try Test.eq(keys_of(field(cache, "last")), ["cacheRead", "cacheWrite", "input"])
    try Test.eq(keys_of(field(usage, "media")), ["bytes", "count"])
    try Test.eq(int_of(field(usage, "media"), "count"), 0)
    try Test.eq(int_of(field(usage, "media"), "bytes"), 0)
    prompt = field(usage, "prompt")
    try Test.eq(text_of(prompt, "source"), "estimated")
    try Test.eq(items_of(field(prompt, "system")).size, 0)
    try Test.eq(items_of(field(prompt, "tools")).size, 0)
    try Test.eq(items_of(field(usage, "buckets")).size, 0)
    steps = items_of(field(usage, "steps"))
    try Test.eq(steps.size, 1)
    try Test.assert(text_of(steps[0], "messageID").start_with?("msg_"), "the step: #{usage_reply.text}")
    try Test.eq(int_of(steps[0], "prompt"), int_of(window, "measured"))
    try Test.assert(int_of(window, "measured") > 0, "the measured prompt: #{usage_reply.text}")
    try Test.eq(int_of(window, "lastOutput"), int_of(steps[0], "output"))
    try Test.assert(int_of(window, "lastOutput") > 0, "the last output: #{usage_reply.text}")
    try Test.eq(int_of(steps[0], "reasoning"), int_of(window, "lastReasoning"))
    # The session cache sums are over every counted call of the epoch (two text calls of 22 input tokens, no
    # cache read): the second call, with no cache read, is a miss by the reference rule.
    try Test.eq(int_of(cache, "misses"), 1)
    try Test.eq(int_of(field(cache, "session"), "input"), 44)
    try Test.eq(int_of(field(cache, "session"), "cacheRead"), 0)
    try Test.eq(int_of(field(cache, "session"), "cacheWrite"), 0)
    try Test.eq(int_of(field(cache, "last"), "input"), 22)
    # The step's seq is the history row of its assistant answer.
    answer_at = 0
    position = 0
    for item in history
      if item.role == Protocol.Role.Assistant and not item.thinking and item.tool.none? and item.stop.none?
        answer_at = position
      end

      position = position + 1
    end

    try Test.eq(int_of(steps[0], "seq"), answer_at)

    context_reply = try get(h, "/api/session/#{oc_id}/context")
    try Test.eq(context_reply.status, 200)
    messages_reply = try get(h, "/api/session/#{oc_id}/message?order=asc")
    try Test.eq(
      JSON.encode(field(try JSON.parse(context_reply.text), "data")),
      JSON.encode(field(try JSON.parse(messages_reply.text), "data")),
    )

    context_items = items_of(try data_of(context_reply))
    try Test.eq(
      context_items.map { |item| text_of(item, "type") },
      ["user", "assistant", "idle", "user", "assistant", "idle"],
    )

    raw_reply = try get(h, "/api/experimental/session/#{oc_id}/context/raw")
    try Test.eq(raw_reply.status, 200)
    raw = field(try JSON.parse(raw_reply.text), "data")
    try Test.eq(text_of(raw, "sessionID"), oc_id)
    try Test.eq(int_of(raw, "throughSeq"), history.size - 1)
    try Test.eq(text_of(raw, "source"), "estimated")
    try Test.eq(text_of(field(raw, "model"), "id"), "qwen2.5-0.5b-instruct")
    parts = items_of(field(raw, "parts"))
    try Test.eq(parts.size, 4)
    # Each wire locates its message in the context array (idle rows included in the numbering, left out as parts).
    try Test.eq(
      parts.map { |part| text_of(part, "wire") },
      ["messages[0]", "messages[1]", "messages[3]", "messages[4]"],
    )

    offset = 0
    for part in parts
      chars = int_of(part, "chars")
      tokens = int_of(part, "tokens")
      try Test.eq(text_of(part, "slot"), "messages")
      try Test.eq(text_of(part, "category"), "chat")
      try Test.assert(
        ["user", "assistant", "tool"].include?(text_of(part, "role")),
        "the raw role: #{JSON.encode(part)}",
      )

      try Test.assert(not text_of(part, "title").empty?, "the raw title: #{JSON.encode(part)}")
      try Test.eq(tokens, (chars + 2) / 4)
      try Test.eq(int_of(part, "offsetTokens"), offset)
      offset = offset + tokens
    end

    # Chars come from the real text of the items, and the measured prompt is the measured one, never the estimate.
    try Test.eq(int_of(parts[0], "chars"), "Alpha turn.".length)
    try Test.eq(int_of(raw, "measuredPrompt"), int_of(window, "measured"))
    try Test.eq(parts.map { |part| text_of(part, "role") }, ["user", "assistant", "user", "assistant"])

    for path in [
      "/api/experimental/session/ses_nope/context/usage",
      "/api/session/ses_nope/context",
      "/api/experimental/session/ses_nope/context/raw",
      "/api/session/ses_nope/form",
    ]
      try session_not_found(try get(h, path))
    end

    forms = try get(h, "/api/session/#{oc_id}/form")
    try Test.eq(forms.status, 200)
    try Test.eq(forms.text, "{\"data\":[]}")

    command_items = items_of(try data_of(try get(h, located(h, "/api/command"))))
    demo_command = command_items.select { |command| text_of(command, "name") == "demo" }
    try Test.eq(demo_command.size, 1)
    try Test.eq(text_of(demo_command[0], "description"), "Demo command.")

    limits = try get(h, located(h, "/api/experimental/usage/limits"))
    try Test.eq(limits.text, "{\"location\":{\"directory\":\"#{h.work}\"},\"data\":null}")

    skills = items_of(try data_of(try get(h, located(h, "/api/skill"))))
    demo = skills.select { |skill| text_of(skill, "name") == "demo" }
    try Test.eq(demo.size, 1)
    try Test.eq(text_of(demo[0], "id"), "demo")
    try Test.eq(text_of(demo[0], "description"), "A demo skill for tests.")
    try Test.eq(bool_of(demo[0], "autoinvoke"), true)
    try Test.assert(text_of(demo[0], "path").end_with?("/demo/SKILL.md"), "the skill path: #{JSON.encode(demo[0])}")
    try Test.assert(text_of(demo[0], "content").include?("Body text here."), "the skill body: #{JSON.encode(demo[0])}")
    finn_skill = skills.select { |skill| text_of(skill, "name") == "finn" }
    try Test.eq(finn_skill.size, 1)
    try Test.assert(
      text_of(finn_skill[0], "content").include?("- guide.md: The guide page."),
      "the built-in skill body: #{JSON.encode(finn_skill[0])}",
    )

    mcp = try get(h, located(h, "/api/mcp"))
    try Test.eq(mcp.text, "{\"location\":{\"directory\":\"#{h.work}\"},\"data\":[]}")

    push = try get(h, "/api/experimental/push")
    try Test.eq(push.text, "{\"data\":{\"settings\":{\"paused\":false},\"devices\":[],\"sessions\":{}}}")

    goal = try post(h, "/api/rpc/opencode.goal/get", "{\"input\":{\"sessionID\":\"#{oc_id}\"}}")
    try Test.eq(goal.status, 200)
    try Test.eq(goal.text, "{\"output\":null}")
    lost_rpc = try post(h, "/api/rpc/opencode.nope/get", "{\"input\":{}}")
    try Test.eq(lost_rpc.status, 404)
    try Test.eq(
      lost_rpc.text,
      "{\"_tag\":\"RpcError\",\"type\":\"rpc.unavailable\",\"message\":\"RPC is unavailable: opencode.nope\"}",
    )

    lost_method = try post(h, "/api/rpc/opencode.goal/nope", "{\"input\":{}}")
    try Test.eq(lost_method.status, 404)
    try Test.eq(
      lost_method.text,
      "{\"_tag\":\"RpcError\",\"type\":\"rpc.method_not_found\",\"message\":" +
      "\"Unknown RPC method: opencode.goal.nope\"}",
    )

    for body in ["{}", "not json", "{\"input\":{}}", "{\"input\":{\"sessionID\":3}}"]
      invalid = try post(h, "/api/rpc/opencode.goal/get", body)
      try Test.eq(invalid.status, 400)
      invalid_body = try JSON.parse(invalid.text)
      try Test.eq(text_of(invalid_body, "_tag"), "RpcError")
      try Test.eq(text_of(invalid_body, "type"), "rpc.invalid_input")
    end

    ok()
  end
end

# The window that the config sets for a model shows before a call of that model, over the one of the last call.
def test_a_model_with_a_window_of_its_own_shows_it_after_a_move() -> Result[Void]
  setup = H.Setup(
    replies: ["text.sse"],
    providers: ["other"],
    compat_password: "secret",
    model_limits: {"other/m1": Config.ModelLimits(context_window: 1234)},
  )

  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    H.close(try H.until(sub, Protocol.EventKind.TurnFinished))
    limit = -> {
      reply = get(h, "/api/experimental/session/#{oc_session(id)}/context/usage").unwrap!
      int_of(field(field(JSON.parse(reply.text).unwrap!, "data"), "window"), "limit")
    }

    try Test.eq(limit.call(), 1_000_000)
    move = Protocol.UpdateSession(provider: some("other"), model: some("m1"))
    try Test.eq((try H.update(h, id, move)).status, 200)
    Test.eq(limit.call(), 1234)
  end
end

# After a compaction the usage counts it (from the session records) and `context` starts at the turn that
# was running when it folded, leaving out the folded first turn. The window is the small one of the fake
# `/props`, past which the second turn folds the first.
def test_the_context_after_a_compaction_starts_at_the_summary() -> Result[Void]
  replies = ["props_small.json", "text.sse", "write_file.sse", "summary.sse", "text.sse"]
  setup = H.Setup(
    replies: replies,
    context_window: 0,
    compact_model: "cheap",
    props: true,
    compact_percent: 80,
    compat_password: "secret",
    approvals: false,
  )

  H.using(setup) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Write hello.txt.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)

    usage = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    try Test.eq(bool_of(usage, "compacted"), true)
    try Test.eq(int_of(usage, "compactionCount"), 1)

    context = items_of(try data_of(try get(h, "/api/session/#{oc_id}/context")))
    try Test.eq(context.map { |item| text_of(item, "type") }, ["user", "assistant", "idle"])
    try Test.eq(text_of(context[0], "text"), "Write hello.txt.")
    try Test.assert(not JSON.encode(context).include?("Say hello."), "the folded task is still there")
    ok()
  end
end

# A background bash job, still waiting for its `go` file, answers the job list as a running shell job and the
# shell list as a running shell of its session folder; once the file lets it finish, the job is completed and
# the shell list is empty again. Both lists are read after the events that settle them, with no waiting of
# our own. An unknown sessionID is the session error, an unknown kind or status an invalid request.
def test_the_background_jobs_answer_the_job_and_shell_lists() -> Result[Void]
  H.using(
    H.Setup(replies: ["bg_bash.sse", "text.sse", "text.sse"], compat_password: "secret", approvals: false),
  ) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)

    jobs = items_of(try data_of(try get(h, "/api/experimental/job?sessionID=#{oc_id}")))
    try Test.eq(jobs.size, 1)
    job = jobs[0]
    try Test.eq(text_of(job, "kind"), "shell")
    try Test.eq(text_of(job, "status"), "running")
    try Test.eq(text_of(job, "sessionID"), oc_id)
    try Test.eq(text_of(job, "shellID"), "sh_#{id}_job-1_#{int_of(field(job, "time"), "started")}")
    try Test.eq(text_of(job, "id"), text_of(job, "shellID"))
    try Test.assert(text_of(job, "command").include?("while"), "the job command: #{JSON.encode(job)}")
    try Test.assert(int_of(field(job, "time"), "started") > 0, "the job start: #{JSON.encode(job)}")
    try Test.eq(JSON.get(field(job, "time"), "completed").ok?, false)

    try Test.eq(items_of(try data_of(try get(h, "/api/experimental/job?sessionID=#{oc_id}&kind=shell"))).size, 1)
    try Test.eq(items_of(try data_of(try get(h, "/api/experimental/job?sessionID=#{oc_id}&kind=subagent"))).size, 0)
    try Test.eq(items_of(try data_of(try get(h, "/api/experimental/job?status=running"))).size, 1)
    try Test.eq(items_of(try data_of(try get(h, "/api/experimental/job?status=completed"))).size, 0)
    try Test.eq((try get(h, "/api/experimental/job?kind=nope")).status, 400)
    try Test.eq((try get(h, "/api/experimental/job?status=nope")).status, 400)
    try session_not_found(try get(h, "/api/experimental/job?sessionID=ses_nope"))
    # A location that is not the session's folder scopes the list out, with the session-not-found answer.
    wrong_place = try get(h, "/api/experimental/job?sessionID=#{oc_id}&location%5Bdirectory%5D=#{h.base}")
    try Test.eq(wrong_place.status, 404)
    try Test.eq(text_of(try JSON.parse(wrong_place.text), "_tag"), "SessionNotFoundError")
    try Test.eq(text_of(try JSON.parse(wrong_place.text), "sessionID"), oc_id)
    try Test.eq(items_of(try data_of(try get(h, "/api/experimental/job?location%5Bdirectory%5D=#{h.base}"))).size, 0)

    shells = items_of(try data_of(try get(h, located(h, "/api/shell"))))
    try Test.eq(shells.size, 1)
    shell = shells[0]
    try Test.eq(text_of(shell, "id"), text_of(job, "shellID"))
    try Test.eq(text_of(shell, "status"), "running")
    try Test.eq(text_of(shell, "command"), text_of(job, "command"))
    try Test.eq(text_of(shell, "cwd"), h.work)
    try Test.eq(text_of(shell, "shell"), "bash")
    try Test.eq(text_of(shell, "file"), "")
    try Test.eq(text_of(field(shell, "metadata"), "sessionID"), oc_id)
    try Test.eq(int_of(field(shell, "time"), "started"), int_of(field(job, "time"), "started"))

    try File.write_text("#{h.work}/go", "")
    # The finished job wakes the idle session into a turn; when that turn ends the job is long recorded.
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)

    ended = items_of(try data_of(try get(h, "/api/experimental/job?sessionID=#{oc_id}")))
    try Test.eq(ended.size, 1)
    try Test.eq(text_of(ended[0], "status"), "completed")
    try Test.assert(
      int_of(field(ended[0], "time"), "completed") >= int_of(field(job, "time"), "started"),
      "the job end: #{JSON.encode(ended[0])}",
    )

    try Test.eq(items_of(try data_of(try get(h, located(h, "/api/shell")))).size, 0)

    H.close(sub)
    ok()
  end
end

def written(path: String, data: Bytes) -> Result[Void]
  file = try File.open(path, "write")
  try File.write_bytes(file, data)
  File.close(file)
end

# A page of the output of a shell, as `TEXT>CURSOR`.
def page_of(h: H.Harness, shell: String, cursor: Int, limit: Int) -> Result[String]
  page = try data_of(try get(h, "#{shell}/output?cursor=#{cursor}&limit=#{limit}"))
  ok("#{text_of(page, "output")}>#{int_of(page, "cursor")}")
end

# Two sessions each run their first job: the app reads the output of one, page by page, and stops it, and the other
# goes on until it is cancelled as a job. What ended keeps its output; an id that names nothing is the shell error.
def test_the_app_reads_and_stops_the_shell_of_one_session() -> Result[Void]
  replies = ["bg_bash.sse", "text.sse", "bg_bash.sse", "text.sse", "text.sse", "text.sse"]
  H.using(H.Setup(replies: replies, compat_password: "secret", approvals: false)) do |h|
    ids: List[String] = []
    shells: List[String] = []
    subs: List[H.Sub] = []
    for _turn in 1..2
      id = try H.new_session(h)
      sub = try H.subscribe(h, id)
      _ = try H.send(h, id, "Run it in the background.")
      subs = subs.push(try H.until(sub, Protocol.EventKind.TurnFinished))
      ids = ids.push(id)
      jobs = items_of(try data_of(try get(h, "/api/experimental/job?sessionID=#{oc_session(id)}")))
      shells = shells.push(text_of(jobs[0], "shellID"))
    end

    first = "/api/shell/#{shells[0]}"
    second = "/api/shell/#{shells[1]}"
    running = try data_of(try get(h, located(h, first)))
    try Test.eq(text_of(running, "id"), shells[0])
    try Test.eq(text_of(running, "status"), "running")

    out = "#{H.sessions(h)}/jobs/#{ids[0]}/job-1.out"
    try File.write_text(out, "begun\nañ€")
    page = try data_of(try get(h, "#{first}/output?limit=7"))
    try Test.eq(text_of(page, "output"), "begun\na")
    try Test.eq([int_of(page, "cursor"), int_of(page, "size")], [7, 12])
    rest = try data_of(try get(h, "#{first}/output?cursor=7"))
    try Test.eq(text_of(rest, "output"), "ñ€")
    try Test.eq(int_of(rest, "cursor"), 12)
    try Test.eq(int_of(try data_of(try get(h, "#{first}/output?cursor=99")), "cursor"), 12)
    try Test.eq((try get(h, "#{first}/output?cursor=-1")).status, 400)
    # `begun`, a newline and `a` are 7 bytes, `ñ` is 2 and `€` 3: no page cuts one, and none is longer than asked but
    # for its first character.
    try Test.eq(try page_of(h, first, 0, 1), "b>1")
    try Test.eq(try page_of(h, first, 6, 2), "a>7")
    try Test.eq(try page_of(h, first, 7, 1), "ñ>9")
    try Test.eq(try page_of(h, first, 8, 9), "€>12")
    try Test.eq(try page_of(h, first, 10, 1), ">12")
    try written(out, "a€".bytes.take(3))
    try Test.eq(try page_of(h, first, 0, 9), "a>1")
    try Test.eq(try page_of(h, first, 1, 9), ">1")
    try File.write_text(out, "begun\nañ€")

    elsewhere = "#{first}?location%5Bdirectory%5D=#{h.base}"
    for path in ["/api/shell", "/api/experimental/job"]
      try Test.eq((try get(h, "#{located(h, path)}&extra=%ZZ")).status, 400)
    end

    for method in ["GET", "DELETE"]
      bad = try call(h, method, "/api/shell/bad", "")
      try Test.eq(bad.status, 400)
      try Test.eq(text_of(try JSON.parse(bad.text), "kind"), "Params")
    end

    try Test.eq((try get(h, elsewhere)).status, 404)
    try Test.eq((try call(h, "DELETE", elsewhere, "")).status, 204)
    # A query that does not decode would lose its location too.
    for method in ["GET", "DELETE"]
      try Test.eq((try call(h, method, "#{elsewhere}&extra=%ZZ", "")).status, 400)
    end

    try Test.eq(text_of(try data_of(try get(h, first)), "status"), "running")

    try Test.eq((try call(h, "DELETE", located(h, first), "")).status, 204)
    killed = try data_of(try get(h, first))
    try Test.eq(text_of(killed, "status"), "killed")
    try Test.assert(int_of(field(killed, "time"), "completed") > 0, "the end: #{JSON.encode(killed)}")
    try Test.eq(text_of(try data_of(try get(h, "#{first}/output?cursor=7")), "output"), "ñ€")
    left = items_of(try data_of(try get(h, located(h, "/api/shell"))))
    try Test.eq(left.map { |shell| text_of(shell, "id") }, [shells[1]])

    try Test.eq((try post(h, "/api/experimental/job/#{shells[1]}/cancel", "")).status, 204)
    try Test.eq(text_of(try data_of(try get(h, second)), "status"), "killed")
    try Test.eq((try call(h, "DELETE", second, "")).status, 204)

    for unknown in [
      "sh_nope",
      "sh_s9-nope_job-1_5",
      shells[0].replace("job-1", "job-7"),
      "#{shells[0]}0",
      shells[0].replace("job-1_", "job-1_0"),
    ]
      missing = try get(h, "/api/shell/#{unknown}/output")
      try Test.eq(missing.status, 404)
      try Test.eq(text_of(try JSON.parse(missing.text), "_tag"), "ShellNotFoundError")
      try Test.eq((try call(h, "DELETE", "/api/shell/#{unknown}", "")).status, 204)
    end

    # A job that only its record on disk still tells of.
    meta = try File.read_text("#{H.sessions(h)}/jobs/#{ids[0]}/job-1.json")
    try File.write_text("#{H.sessions(h)}/jobs/#{ids[0]}/job-9.json", meta.replace("job-1", "job-9"))
    try written("#{H.sessions(h)}/jobs/#{ids[0]}/job-9.out", "old€".bytes.take(5))
    try Test.eq(try page_of(h, first.replace("job-1", "job-9"), 0, 99), "old�>5")
    try Test.eq(try page_of(h, first.replace("job-1", "job-9"), 4, 99), "�>5")

    for sub in subs
      H.close(try H.until(sub, Protocol.EventKind.TurnFinished))
    end

    ok()
  end
end

# The status a Finn job line maps to, case by case: running stays, a clean exit completed, a nonzero exit is an
# error, killed and timed out were cancelled, and a job a restart lost is an error.
def test_the_job_status_mapping() -> Result[Void]
  try Test.eq(Translate.job_status("running", ""), "running")
  try Test.eq(Translate.job_status("exited", "exit 0"), "completed")
  try Test.eq(Translate.job_status("exited", "exit 3"), "error")
  try Test.eq(Translate.job_status("exited", "killed"), "cancelled")
  try Test.eq(Translate.job_status("exited", "timed out after 1s and was killed"), "cancelled")
  try Test.eq(Translate.job_status("lost", "lost when the server restarted"), "error")
  try Test.eq(Translate.shell_status("exited", "exit 3"), "exited")
  try Test.eq(Translate.exit_code("exit 3"), some(3))
  try Test.eq(Translate.shell_status("exited", "killed"), "killed")
  try Test.eq(Translate.shell_status("exited", "timed out after 1s and was killed"), "timeout")
  Test.eq(Translate.shell_status("lost", "lost when the server restarted"), "killed")
end

# A manual fold between turns folds everything before it: until the next message the context is empty (and the
# usage still counts the fold); the next turn is the whole context again.
def test_a_manual_fold_between_turns_leaves_the_context_empty_until_the_next_turn() -> Result[Void]
  H.using(
    H.Setup(replies: ["text.sse", "text.sse", "summary.sse", "text.sse"], compat_password: "secret", approvals: false),
  ) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "One.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Two.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)

    folded = try H.post(h, Protocol.compact_path(id), "")
    try Test.eq(Protocol.decode_compacted(folded.text), ok(Protocol.Compacted(compacted: true)))

    usage = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    try Test.eq(bool_of(usage, "compacted"), true)
    try Test.eq(int_of(usage, "compactionCount"), 1)
    try Test.eq(items_of(try data_of(try get(h, "/api/session/#{oc_id}/context"))).size, 0)

    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Three.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    context = items_of(try data_of(try get(h, "/api/session/#{oc_id}/context")))
    try Test.eq(context.map { |item| text_of(item, "type") }, ["user", "assistant", "idle"])
    try Test.eq(text_of(context[0], "text"), "Three.")
    # The cache sums reset at the fold: only the third turn's call (22 input tokens, no cache read) counts.
    after = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    try Test.eq(int_of(field(after, "cache"), "misses"), 0)
    Test.eq(int_of(field(field(after, "cache"), "session"), "input"), 22)
  end
end

# A queued message sent into the turn that a fold happens in does not count as a user turn of its own: the
# running turn (kept whole after the fold) stays in the context, the folded ones before it do not.
def test_a_fold_mid_turn_keeps_the_running_turn_with_its_queued_message() -> Result[Void]
  replies = ["write_file.sse", "text.sse", "text_cached.sse", "summary.sse", "text.sse@hold", "text.sse"]
  setup = H.Setup(replies: replies, context_window: 120, compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Hi again.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Go on.")
    # The third turn folds at its start and its answer is held: the queued message lands after the fold record.
    _ = try H.send(h, id, "Queued note.")
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)

    usage = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    try Test.eq(bool_of(usage, "compacted"), true)
    try Test.eq(int_of(usage, "compactionCount"), 1)
    context = JSON.encode(try data_of(try get(h, "/api/session/#{oc_id}/context")))
    try Test.assert(context.include?("Go on."), "the running turn is not kept: #{context}")
    try Test.assert(not context.include?("Write hello.txt."), "the folded task is still there: #{context}")
    try Test.assert(not context.include?("Hi again."), "the folded turn is still there: #{context}")
    ok()
  end
end

# Without any model call there is no measured prompt and no measured window: the limit is the real catalog
# window of the session's model (the fixture's, computed here from the same catalog), and the estimated total
# is the (empty) estimate, present as a field. A model with a window of its own in the config shows that one.
def test_the_usage_of_a_session_without_calls_takes_its_limit_from_the_catalog() -> Result[Void]
  with_catalog do |catalog|
    try Test.assert(Catalog.wait(catalog, 10_000), "the catalog did not load")
    listed = Catalog.models(catalog, "openai")
    try Test.assert(listed.size >= 2, "the catalog models: #{listed}")
    picked = listed[1]
    expected = 0
    for model in option_list(catalog_window(catalog, picked))
      expected = model
    end

    try Test.assert(expected > 0, "the catalog window of #{picked}")
    setup = H.Setup(
      replies: ["models_small.json"],
      logins: ["openai"],
      catalog: some(catalog),
      compat_password: "secret",
      model_limits: {"openai/#{listed[0]}": Config.ModelLimits(context_window: 1234)},
    )

    H.using(setup) do |h|
      try Test.eq(
        (try H.post(h, Protocol.auth_path("openai"), Protocol.encode_login(Protocol.Login(key: "sk-1")))).status,
        200,
      )

      id = try H.new_session_in(h, h.work, none, some("openai"), model: some(picked))
      usage = field(
        try JSON.parse((try get(h, "/api/experimental/session/#{oc_session(id)}/context/usage")).text),
        "data",
      )

      try Test.eq(int_of(usage, "throughSeq"), 0)
      try Test.eq(int_of(field(usage, "window"), "measured"), 0)
      try Test.eq(int_of(field(usage, "window"), "limit"), expected)
      try Test.eq(items_of(field(usage, "steps")).size, 0)
      try Test.eq(int_of(usage, "estimatedTotal"), 0)
      own = try H.new_session_in(h, h.work, none, some("openai"), model: some(listed[0]))
      shown = (try get(h, "/api/experimental/session/#{oc_session(own)}/context/usage")).text
      Test.eq(int_of(field(field(try JSON.parse(shown), "data"), "window"), "limit"), 1234)
    end
  end
end

def catalog_window(catalog: Catalog.Catalog, model_id: String) -> Optional[Int]
  for model in option_list(Catalog.find(catalog, "openai", model_id))
    return model.window
  end

  none
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

# A retained child's background job is a descendant job of its parent: without `descendants` the parent's list
# is empty, with it the child's job appears (still a shell job, owned by the child session). The child works in another
# folder: the location of the parent lists its job and its shell too.
def test_the_jobs_of_a_child_appear_only_as_descendants() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "bg_bash.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, registry: some(with_spawn(calls)), compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    parent = try H.new_session(h)
    sub = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    host = try host_of(calls)
    try Dir.mkdir("#{h.work}/sub")
    child = try host.create.call(Core.NewChild(retain: some(true), cwd: some("#{h.work}/sub")))
    _ = try host.send.call(child, "Run it in the background.")
    csub = try H.subscribe(h, child)
    csub = try H.until(csub, Protocol.EventKind.TurnFinished)

    own = items_of(try data_of(try get(h, "/api/experimental/job?sessionID=#{oc_session(parent)}")))
    try Test.eq(own.size, 0)
    descendants = items_of(
      try data_of(try get(h, "/api/experimental/job?sessionID=#{oc_session(parent)}&descendants=true")),
    )

    try Test.eq(descendants.size, 1)
    try Test.eq(text_of(descendants[0], "status"), "running")
    try Test.eq(text_of(descendants[0], "sessionID"), oc_session(child))
    for path in ["/api/experimental/job", "/api/shell"]
      listed = items_of(try data_of(try get(h, located(h, path))))
      try Test.eq(listed.map { |item| text_of(item, "id") }, [text_of(descendants[0], "shellID")])
    end

    try File.write_text("#{h.work}/sub/go", "")
    csub = try H.until(csub, Protocol.EventKind.TurnFinished)
    H.close(csub)
    ok()
  end
end

# An MCP server whose program is not there answers as failed, with the error Finn knows, in the compat list.
def test_a_failed_mcp_server_answers_failed_with_its_error() -> Result[Void]
  S.within_dir do |dir|
    bad = JSON.object({"command": JSON.from("/nonexistent/finn-mcp")})
    try S.write_config(dir, {"bad": bad})
    mounted = try Builtins.mcp(Extensions.Served(registry: Extensions.Registry()), reader(dir), dir, [])
    result = H.using(wired(mounted)) do |h|
      # Bounded polling is the behavior under test here: the MCP control exposes no event or channel for a
      # server's state change (status, reconnect and log only), and a server whose program is missing settles
      # to `failed` asynchronously as its start is attempted — the same settle `mcp_status_test` polls for.
      failed: List[JSON.Value] = []
      for _try in 0...300
        servers = items_of(try data_of(try get(h, located(h, "/api/mcp"))))
        failed = servers.select { |server| text_of(field(server, "status"), "status") == "failed" }
        break if not failed.empty?

        Task.sleep(100)
      end

      try Test.eq(failed.size, 1)
      try Test.eq(text_of(failed[0], "name"), "bad")
      Test.assert(
        not text_of(field(failed[0], "status"), "error").empty?,
        "the failed server: #{JSON.encode(failed[0])}",
      )
    end

    mounted.stop.call()
    result
  end
end

# Two calls whose cache read covers most of the prompt are no miss, and the session sums are both calls'.
def test_cache_without_a_miss_sums_both_calls() -> Result[Void]
  H.using(H.Setup(replies: ["text_cached.sse", "text_cached.sse"], compat_password: "secret", approvals: false)) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "One.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Two.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)

    usage = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    cache = field(usage, "cache")
    try Test.eq(int_of(cache, "misses"), 0)
    try Test.eq(int_of(field(cache, "session"), "input"), 60)
    try Test.eq(int_of(field(cache, "session"), "cacheRead"), 240)
    try Test.eq(int_of(field(cache, "session"), "cacheWrite"), 0)
    try Test.eq(int_of(field(cache, "last"), "input"), 30)
    Test.eq(int_of(field(cache, "last"), "cacheRead"), 120)
  end
end

# The output of a call excludes its reasoning: on the Responses format the write call reports 20 output tokens
# of which 5 are reasoning, so while its answer call is held the window and the step name 15 and 5. (In the
# compaction flow the last counted call is the final text call, which reports no reasoning split.)
def test_the_last_call_output_excludes_its_reasoning() -> Result[Void]
  setup = H.Setup(
    api: "openai_responses",
    replies: ["write_file.sse", "text.sse@hold"],
    compat_password: "secret",
    approvals: false,
  )

  H.using(setup) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    sub = try H.until(sub, Protocol.EventKind.ToolFinished)

    usage = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    window = field(usage, "window")
    try Test.eq(int_of(window, "lastOutput"), 15)
    try Test.eq(int_of(window, "lastReasoning"), 5)
    steps = items_of(field(usage, "steps"))
    try Test.eq(steps.size, 1)
    try Test.eq(int_of(steps[0], "output"), 15)
    try Test.eq(int_of(steps[0], "reasoning"), 5)
    # The measured call belongs to the turn still running (no completed assistant yet): its step takes the
    # next history row, never 0.
    try Test.eq(int_of(steps[0], "seq"), (try H.session(h, id)).history.size)

    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    ok()
  end
end

# While a turn runs (its answer held mid-stream), the step still names the last completed assistant message,
# at its real history row and with its measured prompt.
def test_the_step_names_the_last_completed_turn_while_another_runs() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse", "text.sse@part"], compat_password: "secret", approvals: false)) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "First.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    first = items_of(try data_of(try get(h, "/api/session/#{oc_id}/message?order=asc")))
    try Test.eq(first.map { |item| text_of(item, "type") }, ["user", "assistant", "idle"])

    _ = try H.send(h, id, "Again.")
    sub = try H.until(sub, Protocol.EventKind.TextDelta)

    usage = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    steps = items_of(field(usage, "steps"))
    try Test.eq(steps.size, 1)
    try Test.eq(text_of(steps[0], "messageID"), text_of(first[1], "id"))
    try Test.eq(int_of(steps[0], "seq"), answer_row(try H.session(h, id)))
    try Test.eq(int_of(steps[0], "prompt"), 22)

    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    ok()
  end
end

# In a turn whose history rows include a subagent's lines and stops the step's seq is the real row of the
# final assistant text, not a count of the group's shown items.
def test_the_step_seq_is_the_real_row_of_the_final_text() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  setup = H.Setup(
    replies: ["spawn.sse", "text.sse"],
    registry: some(with_spawn(calls)),
    compat_password: "secret",
    approvals: false,
  )

  H.using(setup) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Go.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)

    usage = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    steps = items_of(field(usage, "steps"))
    try Test.eq(steps.size, 1)
    Test.eq(int_of(steps[0], "seq"), answer_row(try H.session(h, id)))
  end
end

def answer_row(session: Protocol.Session) -> Int
  at = 0
  position = 0
  for item in session.history
    if (
      item.role == Protocol.Role.Assistant and
      not item.thinking and
      item.tool.none? and
      item.stop.none? and
      not item.text.empty?
    )
      at = position
    end

    position = position + 1
  end

  at
end

# A message steered into the first turn is part of that turn: when a later turn folds the history at its
# start, the context is that turn alone (the steered message goes with the folded turn).
def test_a_steered_message_folds_with_its_turn() -> Result[Void]
  replies = ["write_file.sse", "text.sse@hold", "text_cached.sse", "summary.sse", "text.sse"]
  setup = H.Setup(replies: replies, context_window: 120, compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    sub = try H.until(sub, Protocol.EventKind.TextDelta)
    _ = try H.send(h, id, "Steered note.")
    sub = try H.until(sub, Protocol.EventKind.MessageQueued)
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    # The steer turn's call carries the big cached context; the next turn folds at its start.
    _ = try H.send(h, id, "Go on.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "After.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)

    usage = field(try JSON.parse((try get(h, "/api/experimental/session/#{oc_id}/context/usage")).text), "data")
    try Test.eq(bool_of(usage, "compacted"), true)
    try Test.eq(int_of(usage, "compactionCount"), 1)
    context = JSON.encode(try data_of(try get(h, "/api/session/#{oc_id}/context")))
    try Test.assert(context.include?("After."), "the folding turn is not kept: #{context}")
    try Test.assert(not context.include?("Steered note."), "the steered message survived its fold: #{context}")
    try Test.assert(not context.include?("Write hello.txt."), "the folded task is still there: #{context}")
    try Test.assert(not context.include?("Go on."), "the folded turn is still there: #{context}")
    ok()
  end
end

# A steered message and a manual fold after its turn: everything folds, so the context is empty until the
# next message.
def test_a_steered_message_folds_with_a_manual_fold() -> Result[Void]
  replies = ["text.sse@part", "text.sse", "summary.sse", "text.sse"]
  H.using(H.Setup(replies: replies, compat_password: "secret", approvals: false)) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "One.")
    sub = try H.until(sub, Protocol.EventKind.TextDelta)
    _ = try H.send(h, id, "Steered note.")
    sub = try H.until(sub, Protocol.EventKind.MessageQueued)
    H.release(h)
    _ = try H.idle(h, id)
    H.close(sub)

    folded = try H.post(h, Protocol.compact_path(id), "")
    try Test.eq(Protocol.decode_compacted(folded.text), ok(Protocol.Compacted(compacted: true)))
    try Test.eq(items_of(try data_of(try get(h, "/api/session/#{oc_id}/context"))).size, 0)

    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Next.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    context = JSON.encode(try data_of(try get(h, "/api/session/#{oc_id}/context")))
    Test.assert(context.include?("Next.") and not context.include?("Steered note."), "the context: #{context}")
  end
end

# Sixty finished background jobs (seeded as meta files, found by the board when the server restarts — sixty
# real processes would exhaust the runner's step budget on their watchers): the compat list enumerates them
# all, each once, while the model's list keeps its recent window.
def test_sixty_background_jobs_are_all_listed_once() -> Result[Void]
  setup = H.Setup(replies: [], compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    oc_id = oc_session(id)
    try Dir.mkdir_private("#{H.sessions(h)}/jobs")
    try Dir.mkdir_private("#{H.sessions(h)}/jobs/#{id}")
    for n in (1...61).to_a
      meta = JSON.object({
        "id": JSON.from("job-#{n}"),
        "command": JSON.from("true"),
        "state": JSON.from("exited"),
        "status": JSON.from("exit 0"),
        "started_ms": JSON.from(1000 + n),
        "ended_ms": JSON.from(2000 + n),
        "notified": JSON.from(true),
        "lost_ms": JSON.from(0),
      })

      try File.write_text("#{H.sessions(h)}/jobs/#{id}/job-#{n}.json", JSON.encode(meta))
    end

    H.restarted(h, setup, "") do |r|
      jobs = items_of(try data_of(try get(r, "/api/experimental/job?sessionID=#{oc_id}")))
      try Test.eq(jobs.size, 60)
      ids = jobs.map { |job| text_of(job, "id") }
      try Test.eq(ids.uniq.size, 60)
      try Test.eq(jobs.map { |job| text_of(job, "status") }.uniq, ["completed"])

      listed = try Protocol.decode_job_list((try H.get(r, Protocol.jobs_path(id))).text)
      try Test.eq(listed.total, 60)
      Test.eq(listed.jobs.size, 50)
    end
  end
end

# The board lists every job it scanned (sixty finished ones seeded as meta files, no processes): `all`
# carries them all while `infos` keeps the recent window the model and `/v1` read.
def test_the_board_lists_every_finished_job_beyond_the_recent_window() -> Result[Void]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  dir = "#{tmp}/core-compat-jobs-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(dir)
  try Dir.mkdir_private("#{dir}/s3-0123abcd")
  for n in (1...61).to_a
    meta = JSON.object({
      "id": JSON.from("job-#{n}"),
      "command": JSON.from("true"),
      "state": JSON.from("exited"),
      "status": JSON.from("exit 0"),
      "started_ms": JSON.from(1000 + n),
      "ended_ms": JSON.from(2000 + n),
      "notified": JSON.from(true),
      "lost_ms": JSON.from(0),
    })

    try File.write_text("#{dir}/s3-0123abcd/job-#{n}.json", JSON.encode(meta))
  end

  ref = Jobs.start(dir)
  listed = try Jobs.handle(ref, dir).list.call("s3-0123abcd")
  Jobs.stop(ref)
  try Path.remove(dir)
  try Test.eq(listed.all.size, 60)
  try Test.eq(listed.infos.size, 50)
  try Test.eq(listed.older_running.size, 0)
  Test.eq(listed.total, 60)
end

# No transitive-descendants case: Finn refuses to start a grandchild from a child (its handle answers
# invalid, and a child's provider request hides the subagent tools), so no session tree deeper than a
# parent and its children can exist to enumerate (`agents_test` pins the refusal). The descendants walk
# above is recursive regardless; the parent/child case is the deepest real one.
