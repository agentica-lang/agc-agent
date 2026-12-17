import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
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
  H.using(H.Setup(replies: ["text.sse", "text.sse"], compat_password: "secret", approvals: false, skills: true)) do |h|
    try write_skill(h)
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
    try Test.eq(int_of(usage, "throughSeq"), history.size)
    try Test.eq(bool_of(usage, "compacted"), false)
    try Test.eq(int_of(usage, "compactionCount"), 0)
    try Test.eq(int_of(usage, "estimatedTotal"), int_of(field(usage, "window"), "measured"))
    try Test.assert(int_of(usage, "estimatedTotal") > 0, "the estimated total: #{usage_reply.text}")
    window = field(usage, "window")
    try Test.eq(keys_of(window), ["lastOutput", "lastReasoning", "limit", "measured", "model"])
    try Test.assert(int_of(window, "limit") > 0, "the window limit: #{usage_reply.text}")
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
    try Test.eq(int_of(cache, "misses"), 0)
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
    try Test.eq(int_of(raw, "throughSeq"), history.size)
    try Test.eq(text_of(raw, "source"), "estimated")
    try Test.eq(text_of(field(raw, "model"), "id"), "qwen2.5-0.5b-instruct")
    parts = items_of(field(raw, "parts"))
    try Test.eq(parts.size, 4)
    offset = 0
    total = 0
    for part in parts
      wire = text_of(part, "wire")
      tokens = int_of(part, "tokens")
      try Test.eq(text_of(part, "slot"), "messages")
      try Test.eq(text_of(part, "category"), "chat")
      try Test.assert(
        ["user", "assistant", "tool"].include?(text_of(part, "role")),
        "the raw role: #{JSON.encode(part)}",
      )

      try Test.assert(not text_of(part, "title").empty?, "the raw title: #{JSON.encode(part)}")
      try Test.eq(int_of(part, "chars"), wire.length)
      try Test.eq(tokens, (wire.length + 2) / 4)
      try Test.eq(int_of(part, "offsetTokens"), offset)
      offset = offset + tokens
      total = total + tokens
    end

    try Test.eq(int_of(raw, "measuredPrompt"), total)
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

    commands = try get(h, located(h, "/api/command"))
    try Test.eq(commands.text, "{\"location\":{\"directory\":\"#{h.work}\"},\"data\":[]}")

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

    ok()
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
    try Test.assert(int_of(usage, "compactionCount") >= 1, "the compaction count: #{JSON.encode(usage)}")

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
    try Test.eq(text_of(job, "shellID"), text_of(job, "id"))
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

    shells = items_of(try data_of(try get(h, located(h, "/api/shell"))))
    try Test.eq(shells.size, 1)
    shell = shells[0]
    try Test.eq(text_of(shell, "id"), "sh_#{text_of(job, "id")}")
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
