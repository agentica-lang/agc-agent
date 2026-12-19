import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Writes from "../src/http/opencode_writes"
import H from "support/harness"

AUTH = HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")
JSON_TYPE = HTTP.Header(name: "Content-Type", value: "application/json")

struct Call
  url: String
  method: String
  body: String
  headers: List[HTTP.Header]
end

struct Reply
  status: Int
  text: String
end

struct Refused
  headers: List[HTTP.Header]
  body: String
  status: Int
end

def call(h: H.Harness, method: String, path: String, body: String, headers: List[HTTP.Header]) -> Result[Reply]
  options = HTTP.ClientOptions(timeout_ms: 10000)
  got = try Exchange.whole(method, "#{h.compat_url}#{path}", body.bytes, headers, options)
  ok(Reply(status: got.status, text: try String.from_bytes(got.body)))
end

def write(h: H.Harness, method: String, path: String, body: String) -> Result[Reply]
  call(h, method, path, body, [AUTH, JSON_TYPE])
end

def run(job: Call) -> Result[Reply]
  options = HTTP.ClientOptions(timeout_ms: 10000)
  got = try Exchange.whole(job.method, job.url, job.body.bytes, job.headers, options)
  ok(Reply(status: got.status, text: try String.from_bytes(got.body)))
end

def read(h: H.Harness, path: String) -> Result[JSON.Value] = JSON.parse((try call(h, "GET", path, "", [AUTH])).text)

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def text_of(json: JSON.Value, key: String) -> String = JSON.string(field(json, key)).unwrap_or("")

def bool_of(json: JSON.Value, key: String) -> Bool = JSON.bool(field(json, key)).unwrap_or(false)

def int_of(json: JSON.Value, key: String) -> Int = JSON.int(field(json, key)).unwrap_or(0)

def object_keys(json: JSON.Value) -> List[String]
  case JSON.node(json)
    JSON.Node.Object(map) -> map.keys.sort
    _ -> []
  end
end

def array_items(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(items) -> items
    _ -> []
  end
end

# The body of the recorded response with `label`, from the OpenCode 2.5.1 recording `file`.
def recorded(file: String, label: String) -> Result[JSON.Value]
  timeline = field(try JSON.parse(try File.read_text("tests/fixtures/opencode/#{file}")), "timeline")
  answers = array_items(timeline).select { |item|
    text_of(item, "kind") == "response" and text_of(item, "label") == label
  }

  try Test.assert(answers.size == 1, "no recorded response #{label} in #{file}")
  ok(field(answers[0], "body"))
end

def made(h: H.Harness, id: String) -> Result[Reply]
  write(h, "POST", "/api/session", "{\"id\":\"#{id}\",\"location\":{\"directory\":\"#{h.work}\"}}")
end

def prompt(h: H.Harness, id: String, message_id: String, text: String) -> Result[Reply]
  write(h, "POST", "/api/session/#{id}/prompt", "{\"id\":\"#{message_id}\",\"text\":\"#{text}\"}")
end

def finished(h: H.Harness, id: String) -> Result[Protocol.Session] = H.idle(h, id)

def compact(h: H.Harness, id: String, body: String) -> Result[Reply]
  write(h, "POST", "/api/session/#{id}/compact", body)
end

def usage_of(h: H.Harness, id: String) -> Result[JSON.Value]
  ok(field(try read(h, "/api/experimental/session/#{id}/context/usage"), "data"))
end

def context_of(h: H.Harness, id: String) -> Result[JSON.Value]
  ok(field(try read(h, "/api/session/#{id}/context"), "data"))
end

def texts(history: List[Protocol.Message]) -> List[String]
  history.select { |m| m.stop.none? and not m.thinking and m.tool.none? }.map { |m| m.text }
end

# A chat through the app's writes: the session is made with the app's own id (and again, unchanged), the prompt with
# its message id starts one turn and a repeat starts none, the same id for another session is the recorded 409, a
# rename and a delete answer 204, and a deleted session lets go of its message ids.
def test_a_chat_through_the_app_writes() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse", "text.sse"], compat_password: "secret")) do |h|
    first = try write(
      h,
      "POST",
      "/api/session",
      "{\"id\":\"ses_chat1\",\"title\":\"Chat one\",\"location\":{\"directory\":\"#{h.work}\"}}",
    )

    shown = field(try JSON.parse(first.text), "data")
    real = field(try recorded("prompt.idempotency.json", "create_with_id"), "data")
    try Test.eq(["#{first.status}", text_of(shown, "id"), text_of(shown, "title")], ["200", "ses_chat1", "Chat one"])
    try Test.eq(text_of(field(shown, "location"), "directory"), h.work)
    try Test.assert(object_keys(shown).include?("title"), "no title: #{first.text}")
    try Test.eq(object_keys(shown).select { |key| key != "title" and key != "model" }, object_keys(real))
    again = try write(h, "POST", "/api/session", "{\"id\":\"ses_chat1\",\"title\":\"Other\",\"location\":{}}")
    try Test.eq(["#{again.status}", text_of(field(try JSON.parse(again.text), "data"), "title")], ["200", "Chat one"])
    try Test.eq(array_items(field(try read(h, "/api/session"), "data")).size, 1)

    sub = try H.subscribe(h, "ses_chat1")
    body = "{\"id\":\"msg_chat0001\",\"text\":\"Hello there\",\"delivery\":\"queue\",\"files\":[],"

    sent = try write(
      h,
      "POST",
      "/api/session/ses_chat1/prompt",
      "#{body}\"metadata\":{\"displayText\":\"Hello there\"}}",
    )

    item = field(try JSON.parse(sent.text), "data")
    recorded_item = field(try recorded("prompt.idempotency.json", "prompt_1"), "data")
    try Test.eq(
      ["#{sent.status}", text_of(item, "id"), text_of(item, "sessionID")],
      ["200", "msg_chat0001", "ses_chat1"],
    )

    try Test.eq(object_keys(item), object_keys(recorded_item))
    try Test.eq([text_of(item, "delivery"), text_of(field(item, "payload"), "text")], ["steer", "Hello there"])
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    done = try finished(h, "ses_chat1")
    repeat = try prompt(h, "ses_chat1", "msg_chat0001", "Other words")
    try Test.eq(
      ["#{repeat.status}", text_of(field(field(try JSON.parse(repeat.text), "data"), "payload"), "text")],
      ["200", "Hello there"],
    )

    try Test.eq((try finished(h, "ses_chat1")).history, done.history)
    try Test.eq(texts(done.history).take(1), ["Hello there"])

    _ = try made(h, "ses_chat2")
    conflict = try prompt(h, "ses_chat2", "msg_chat0001", "Hello there")
    wanted = try recorded("prompt.idempotency.json", "prompt_same_id_other_session")
    try Test.eq(["#{conflict.status}"] + object_keys(try JSON.parse(conflict.text)), ["409"] + object_keys(wanted))
    try Test.eq(text_of(try JSON.parse(conflict.text), "resource"), "msg_chat0001")
    try Test.eq((try H.session(h, "ses_chat2")).history.size, 0)

    listed = field(try read(h, "/api/session/ses_chat1/message?order=asc"), "data")
    try Test.eq(array_items(listed).map { |m| text_of(m, "type") }, ["user", "assistant", "idle"])
    try Test.eq(text_of(array_items(listed)[0], "id"), "msg_chat0001")

    renamed = try write(h, "PATCH", "/api/session/ses_chat1", "{\"title\":\"Renamed\"}")
    try Test.eq(["#{renamed.status}", renamed.text], ["204", ""])
    try Test.eq(text_of(field(try read(h, "/api/session/ses_chat1"), "data"), "title"), "Renamed")
    for refused in ["{\"title\":\"\"}", "{\"archived\":\"yes\"}", "{\"title\":5}"]
      try Test.eq((try write(h, "PATCH", "/api/session/ses_chat1", refused)).status, 400)
    end

    deleted = try write(h, "DELETE", "/api/session/ses_chat1", "")
    gone = try call(h, "GET", "/api/session/ses_chat1", "", [AUTH])
    missing = try recorded("prompt.idempotency.json", "get_no_session")
    try Test.eq(["#{deleted.status}", deleted.text, "#{gone.status}"], ["204", "", "404"])
    try Test.eq(object_keys(try JSON.parse(gone.text)), object_keys(missing))
    try Test.eq((try write(h, "DELETE", "/api/session/ses_chat1", "")).status, 404)
    freed = try prompt(h, "ses_chat2", "msg_chat0001", "Second")
    try Test.eq(freed.status, 200)
    _ = try H.until_history(h, "ses_chat2", ["Second"])
    Test.eq((try finished(h, "ses_chat2")).history.size, 2)
  end
end

# An interrupt stops the turn, keeps the text it had streamed (the app reads it as a message that ended in an
# error), and says nothing ran when nothing did. A session that is not there, or a bad flag, is a typed error.
def test_an_interrupt_keeps_the_streamed_text() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse@part"], compat_password: "secret")) do |h|
    _ = try made(h, "ses_stop1")
    idle = try write(h, "POST", "/api/session/ses_stop1/interrupt?resume=true", "")
    try Test.eq(["#{idle.status}", idle.text], ["200", "{\"interrupted\":false}"])
    try Test.eq(
      object_keys(try JSON.parse(idle.text)),
      object_keys(try recorded("turn.interrupt.json", "interrupt_idle_fresh")),
    )

    sub = try H.subscribe(h, "ses_stop1")
    _ = try prompt(h, "ses_stop1", "msg_stop0001", "Tell me")
    sub = try H.until(try H.until(sub, Protocol.EventKind.TextDelta), Protocol.EventKind.TextDelta)
    stopped = try write(h, "POST", "/api/session/ses_stop1/interrupt", "")
    try Test.eq(["#{stopped.status}", stopped.text], ["200", "{\"interrupted\":true}"])
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    H.release(h)
    try Test.eq((try write(h, "POST", "/api/session/ses_stop1/interrupt", "")).text, "{\"interrupted\":false}")
    messages = array_items(field(try read(h, "/api/session/ses_stop1/message?order=asc"), "data"))
    try Test.eq(messages.map { |m| text_of(m, "type") }, ["user", "assistant", "idle"])
    reply = messages[1]
    parts = array_items(field(reply, "content"))
    try Test.eq([text_of(reply, "finish"), text_of(field(reply, "error"), "type")], ["error", "aborted"])
    try Test.assert(text_of(parts[0], "text").start_with?("Hello!"), "kept: #{JSON.encode(reply)}")
    try Test.eq(text_of(messages[2], "outcome"), "interrupted")
    missing = try write(h, "POST", "/api/session/ses_nope/interrupt", "")
    try Test.eq(["#{missing.status}", text_of(try JSON.parse(missing.text), "_tag")], ["404", "SessionNotFoundError"])
    flag = try write(h, "POST", "/api/session/ses_stop1/interrupt?resume=maybe", "")
    Test.eq(["#{flag.status}", text_of(try JSON.parse(flag.text), "kind")], ["400", "Payload"])
  end
end

# What the app asks of a server that cannot do it, or should not hear it, gets a typed refusal, and no session, turn or
# model call comes of it: no password, a form or text post (what a page can send without a preflight), a foreign
# origin, a body over the limit, files and the other things Finn has no place for, and bodies that are not what the
# schema says.
def test_the_writes_refuse_what_they_must_and_start_nothing() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"], compat_password: "secret")) do |h|
    _ = try made(h, "ses_safe1")
    here = "{\"permissions\":[],\"location\":{\"directory\":\"#{h.work}\"}}"
    evil = HTTP.Header(name: "Origin", value: "https://evil.example")
    cases = [
      Refused(headers: [JSON_TYPE], body: here, status: 401),
      Refused(headers: [AUTH, HTTP.Header(name: "Content-Type", value: "text/plain")], body: here, status: 415),
      Refused(
        headers: [AUTH, HTTP.Header(name: "Content-Type", value: "multipart/form-data")],
        body: here,
        status: 415,
      ),
      Refused(headers: [AUTH, JSON_TYPE, evil], body: here, status: 403),
      Refused(headers: [AUTH, JSON_TYPE, HTTP.Header(name: "Origin", value: "null")], body: here, status: 403),
      Refused(
        headers: [AUTH, JSON_TYPE, evil, HTTP.Header(name: "Origin", value: "http://localhost:1")],
        body: here,
        status: 403,
      ),
    ]

    for refused in cases
      got = try call(h, "POST", "/api/session", refused.body, refused.headers)
      try Test.eq(got.status, refused.status)
    end

    big = call(h, "POST", "/api/session", "x" * 1_100_000, [AUTH, JSON_TYPE])
    try Test.assert(
      not big.ok? or big.unwrap!.status == 413,
      "a body over the limit answered #{big.unwrap_or(Reply(status: 0, text: "")).status}",
    )

    app_origin = [AUTH, JSON_TYPE, HTTP.Header(name: "Origin", value: "https://app.opencode.ai")]
    try Test.eq((try call(h, "POST", "/api/session", here, app_origin)).status, 200)
    try Test.eq(array_items(field(try read(h, "/api/session"), "data")).size, 2)

    bad = [
      ["/api/session", "{\"parentID\":\"ses_x\"}", "parentID is not supported"],
      ["/api/session", "{\"permissions\":[{\"action\":\"read\"}]}", "permissions is not supported"],
      ["/api/session", "{\"id\":\"chat\"}", "Expected a string starting with \"ses_\""],
      ["/api/session", "{\"location\":{\"directory\":\"#{h.work}/nope\"}}", "not a folder the server can use"],
      ["/api/session", "{\"agent\":\"plan\"}", "agent plan is not offered"],
      ["/api/session", "{\"model\":{\"id\":\"nope\",\"providerID\":\"local\"}}", "model local/nope is not offered"],
      ["/api/session", "{\"model\":5}", "Missing key"],
      ["/api/session", "[]", "Expected an object"],
      ["/api/session", "{\"id\":\"ses_orphan\",\"title\":\"  \"}", "title is empty"],
      ["/api/session", "{\"title\":5}", "Expected a string"],
      ["/api/session", "{\"location\":{\"directory\":\"relative/dir\"}}", "must be an absolute path"],
      ["/api/session/ses_safe1/prompt", "{\"text\":\"  \\n \"}", "text is empty"],
      ["/api/session/ses_safe1/prompt", "{\"text\":\"x\",\"agents\":[{\"name\":\"a\"}]}", "agents is not supported"],
      ["/api/session/ses_safe1/prompt", "{\"text\":\"x\",\"skills\":[{\"name\":\"a\"}]}", "skills is not supported"],
      ["/api/session/ses_safe1/prompt", "{\"text\":\"x\",\"resume\":false}", "resume: false is not supported"],
      ["/api/session/ses_safe1/prompt", "{\"text\":\"x\",\"delivery\":\"later\"}", "Expected \"steer\" | \"queue\""],
      [
        "/api/session/ses_safe1/prompt", "{\"text\":\"x\",\"id\":\"nope\"}",
        "Expected a string starting with \"msg_\"",
      ],
      ["/api/session/ses_safe1/prompt", "{\"text\":5}", "Expected a string"],
      ["/api/session/ses_safe1/prompt", "{}", "Missing key"],
      ["/api/session/ses_safe1/prompt", "{not json", "Expected a valid JSON body"],
      ["/api/session/ses_safe1/agent", "{\"agent\":\"plan\"}", "agent plan is not offered"],
      ["/api/session/ses_safe1/model", "{\"model\":{\"id\":\"nope\",\"providerID\":\"local\"}}", "is not offered"],
    ]

    for case_ in bad
      got = try write(h, "POST", case_[0], case_[1])
      parsed = try JSON.parse(got.text)
      try Test.eq(
        [case_[1], "#{got.status}", text_of(parsed, "_tag"), text_of(parsed, "kind")],
        [case_[1], "400", "InvalidRequestError", "Payload"],
      )

      try Test.assert(text_of(parsed, "message").include?(case_[2]), "#{case_[1]}: #{got.text}")
    end

    clash = try write(h, "POST", "/api/session", "{\"id\":\"ses_SAFE1\"}")
    try Test.eq(["#{clash.status}", text_of(try JSON.parse(clash.text), "_tag")], ["409", "ConflictError"])
    try Test.eq(text_of(try JSON.parse(clash.text), "resource"), "ses_SAFE1")
    try Test.eq((try call(h, "GET", "/api/session/ses_orphan", "", [AUTH])).status, 404)
    try Test.eq(array_items(field(try read(h, "/api/session"), "data")).size, 2)
    offered = array_items(field(try read(h, "/api/model"), "data"))
    model = (
      "{\"model\":{\"id\":\"#{text_of(offered[0], "id")}\",\"providerID\":\"#{text_of(offered[0], "providerID")}\"}}"
    )

    try Test.eq((try write(h, "POST", "/api/session/ses_safe1/model", model)).status, 204)
    try Test.eq((try write(h, "POST", "/api/session/ses_safe1/agent", "{\"agent\":\"build\"}")).status, 204)
    variant = "{\"model\":{\"id\":\"x\",\"providerID\":\"y\",\"variant\":\"high\"}}"
    try Test.eq((try write(h, "POST", "/api/session/ses_safe1/model", variant)).status, 400)
    for quiet in ["view", "background"]
      try Test.eq((try write(h, "POST", "/api/session/ses_safe1/#{quiet}", "{}")).status, 204)
    end

    try Test.eq((try write(h, "DELETE", "/api/session/ses_safe1/inbox/msg_none", "")).status, 204)
    try Test.eq((try write(h, "POST", "/api/session/ses_nope/view", "{}")).status, 404)
    quiet = try H.session(h, "ses_safe1")
    try Test.eq(quiet.history.size, 0)
    Test.eq(quiet.turn_id.some?, false)
  end
end

# Two prompts at once both land; a prompt against a delete leaves either a stopped, deleted session or none, never
# a turn that runs on in a session that is gone; interrupts that race the end of a turn leave the text once.
def test_the_writes_hold_up_against_each_other() -> Result[Void]
  setup = H.Setup(replies: ["text.sse", "text.sse", "text.sse@hold", "text.sse"], compat_password: "secret")
  H.using(setup) do |h|
    _ = try made(h, "ses_race1")
    headers = [AUTH, JSON_TYPE]
    url = "#{h.compat_url}/api/session/ses_race1/prompt"
    a = Task.spawn(
      &run,
      Call(url: url, method: "POST", body: "{\"id\":\"msg_race0001\",\"text\":\"one\"}", headers: headers),
    )

    b = Task.spawn(
      &run,
      Call(url: url, method: "POST", body: "{\"id\":\"msg_race0002\",\"text\":\"two\"}", headers: headers),
    )

    both = [try Task.await(a), try Task.await(b)]
    try Test.eq(both.map { |r| r.status }, [200, 200])
    _ = try H.until_history(h, "ses_race1", ["one", "two"])
    settled = try finished(h, "ses_race1")
    try Test.eq(texts(settled.history).select { |t| t == "one" or t == "two" }.sort, ["one", "two"])

    _ = try made(h, "ses_race2")
    first = Task.spawn(
      &run,
      Call(
        url: "#{h.compat_url}/api/session/ses_race2/prompt",
        method: "POST",
        body: "{\"text\":\"go\"}",
        headers: headers,
      ),
    )

    second = Task.spawn(
      &run,
      Call(url: "#{h.compat_url}/api/session/ses_race2", method: "DELETE", body: "", headers: [AUTH]),
    )

    prompted = try Task.await(first)
    deleted = try Task.await(second)
    H.release(h)
    try Test.eq(deleted.status, 204)
    try Test.assert([200, 404].include?(prompted.status), "prompt answered #{prompted.status} #{prompted.text}")
    try Test.eq((try call(h, "GET", "/api/session/active", "", [AUTH])).text, "{\"data\":{}}")
    try Test.eq((try call(h, "GET", "/api/session/ses_race2", "", [AUTH])).status, 404)

    _ = try made(h, "ses_race3")
    sub = try H.subscribe(h, "ses_race3")
    _ = try prompt(h, "ses_race3", "msg_race0003", "quick")
    stops = (0...4).to_a.map { |_n|
      Task.spawn(
        &run,
        Call(url: "#{h.compat_url}/api/session/ses_race3/interrupt", method: "POST", body: "", headers: [AUTH]),
      )
    }

    for stop in stops
      reply = try Task.await(stop)
      try Test.assert(["{\"interrupted\":true}", "{\"interrupted\":false}"].include?(reply.text), reply.text)
    end

    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    after = texts((try finished(h, "ses_race3")).history)
    try Test.eq(after.select { |t| t == "quick" }.size, 1)
    Test.assert(after.size <= 2, "the answer is kept once: #{after}")
  end
end

# A prompt is detached work: the phone that sent it may close its event stream, and past the disconnect grace the
# subagent of its turn still runs (one from a send without `detach` is stopped, see `disconnect_test`). The sleep is
# the grace: the rule under test.
def test_a_prompt_is_detached_work_that_a_closed_phone_does_not_stop() -> Result[Void]
  replies = ["agent_one.sse", "text.sse@hold", "text.sse@hold", "text.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, compat_password: "secret", approvals: false, disconnect_grace_ms: 100)
  H.using(setup) do |h|
    _ = try made(h, "ses_phone")
    _ = try prompt(h, "ses_phone", "msg_phone001", "Go.")
    for _i in 1..3
      _ = try H.next_request(h)
    end

    phone = try H.until(try H.subscribe(h, "ses_phone", some(0)), Protocol.EventKind.ToolFinished)
    child = (try H.tool_output(phone)).strip()
    children = array_items(field(try read(h, "/api/session?parentID=ses_phone"), "data"))
    try Test.eq(children.map { |item| text_of(item, "parentID") }, ["ses_phone"])
    child_id = text_of(children[0], "id")
    try Test.eq(text_of(field(try read(h, "/api/session/#{child_id}"), "data"), "parentID"), "ses_phone")
    roots = array_items(field(try read(h, "/api/session?parentID=null"), "data"))
    try Test.eq(roots.map { |item| text_of(item, "id") }, ["ses_phone"])
    try Test.eq(array_items(field(try read(h, "/api/session"), "data")).size, 2)
    running = (try H.session(h, child)).turn_id
    try Test.assert(running.some?, "the child's turn is not running")
    H.close(phone)
    Task.sleep(200)
    try Test.eq((try H.session(h, child)).turn_id, running)
    H.release(h)
    H.release(h)
    _ = try H.idle(h, child)
    _ = try H.until_history(h, "ses_phone", ["[subagent #{child}]"])
    _ = try H.idle(h, "ses_phone")
    ok()
  end
end

# A stopping server starts no work through the compat listener either, with the typed 503 for a service that is not
# there: no session is made, no prompt reaches a turn and no fold starts. Interrupt, delete and the reads stay open.
def test_a_draining_server_starts_no_work_on_the_compat_listener() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"], compat_password: "secret")) do |h|
    _ = try made(h, "ses_drain1")
    ATS.put(h.server.control.flags, "draining", true)
    created = try made(h, "ses_drain2")
    sent = try prompt(h, "ses_drain1", "msg_drain001", "Go")
    folded = try compact(h, "ses_drain1", "{}")
    for refused in [created, sent, folded]
      body = try JSON.parse(refused.text)
      try Test.eq(["#{refused.status}", text_of(body, "_tag")], ["503", "ServiceUnavailableError"])
      try Test.eq(text_of(body, "message"), "the server is stopping")
    end

    # Spellings that still route are the same work; the ones that do not route start none.
    routed = ["/api/session/", "//api/session", "/api/%73ession", "/api/session?x=1", "/api//session"]
    routed = routed + ["/api/session/ses_drain1/prompt/", "/api/session/ses_drain1//prompt"]
    routed = routed + ["/api/session/ses_drain1/compact/"]
    routed = routed + ["/api/session/ses_drain1/%70rompt", "/api/session/%73es_drain1/prompt"]
    for path in routed
      got = try write(h, "POST", path, "{\"id\":\"ses_drain3\",\"text\":\"Go\"}")
      try Test.eq([path, "#{got.status}"], [path, "503"])
    end

    for path in ["/api/session;x", "/API/session", "/api/session/ses_drain1/prompt;x"]
      try Test.eq((try write(h, "POST", path, "{\"text\":\"Go\"}")).status, 404)
    end

    try Test.eq((try call(h, "GET", "/api/session/ses_drain2", "", [AUTH])).status, 404)
    try Test.eq((try call(h, "GET", "/api/session/ses_drain3", "", [AUTH])).status, 404)
    try Test.eq((try H.session(h, "ses_drain1")).history.size, 0)
    try Test.eq((try write(h, "POST", "/api/session/ses_drain1/interrupt", "")).status, 200)
    try Test.eq((try write(h, "PATCH", "/api/session/ses_drain1", "{\"title\":\"Last\"}")).status, 204)
    try Test.eq((try call(h, "GET", "/api/session/ses_drain1", "", [AUTH])).status, 200)
    try Test.eq((try write(h, "DELETE", "/api/session/ses_drain1", "")).status, 204)
    ATS.delete(h.server.control.flags, "draining")
    Test.eq((try made(h, "ses_drain2")).status, 200)
  end
end

# A message id belongs to the live session that sent it: the session that is gone through `/v1` frees its ids, and
# the table that remembers them is emptied when it passes its bound, a repeat in its own session being known from
# the session itself.
def test_message_ids_follow_their_sessions_and_the_table_is_bounded() -> Result[Void]
  try H.using(H.Setup(replies: ["text.sse", "text.sse"], compat_password: "secret")) do |h|
    _ = try made(h, "ses_own1")
    _ = try made(h, "ses_own2")
    _ = try prompt(h, "ses_own1", "msg_own00001", "One")
    _ = try finished(h, "ses_own1")
    try Test.eq((try prompt(h, "ses_own2", "msg_own00001", "Two")).status, 409)
    try Test.eq((try H.call(h, "DELETE", Protocol.session_path("ses_own1"), "", H.auth(h))).status, 200)
    taken = try prompt(h, "ses_own2", "msg_own00001", "Two")
    try Test.eq(taken.status, 200)
    _ = try finished(h, "ses_own2")
    try Test.eq((try prompt(h, "ses_own2", "msg_own00001", "Three")).status, 200)
    Test.eq((try H.session(h, "ses_own2")).history.size, 2)
  end

  claims: ATS[String, String] = ATS.new()
  for number in 1..Writes.MAX_CLAIMS
    ATS.put(claims, "msg_fill#{number}", "ses_filled")
  end

  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    try Test.eq(try Writes.claim(h.server.sessions, claims, some("msg_next0001"), "ses_next"), true)
    Test.eq(ATS.size(claims), 1)
  end
end

# What a create needs is known before the session exists: no folder, no readable server folder to fall back on, and
# a folder that is not one, are errors that name the request and not the server's own paths.
def test_a_create_without_a_usable_folder_is_an_error_that_names_none() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    no_folder = Writes.create(h.server.sessions, "{}", none)
    try Test.eq(no_folder.ok?, false)
    try Test.assert(not no_folder.message.include?("/"), no_folder.message)
    gone = try write(h, "POST", "/api/session", "{\"location\":{\"directory\":\"#{h.work}/nope\"}}")
    try Test.eq(gone.status, 400)
    wanted = "location.directory is not a folder the server can use: #{h.work}/nope"
    Test.eq(text_of(try JSON.parse(gone.text), "message"), wanted)
  end
end

# A turn that runs is stopped by the delete: without that the session is busy and stays.
def test_a_delete_stops_the_turn_that_runs() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse@hold"], compat_password: "secret")) do |h|
    _ = try made(h, "ses_del1")
    sub = try H.subscribe(h, "ses_del1")
    _ = try prompt(h, "ses_del1", "msg_del00001", "Go")
    _ = try H.next_request(h)
    deleted = try write(h, "DELETE", "/api/session/ses_del1", "")
    try Test.eq(deleted.status, 204)
    try Test.eq((try call(h, "GET", "/api/session/ses_del1", "", [AUTH])).status, 404)
    try Test.eq((try call(h, "GET", "/api/session/active", "", [AUTH])).text, "{\"data\":{}}")
    H.close(sub)
    H.release(h)
    ok()
  end
end

# Compacting from the app folds the history now, as `/v1` does, and answers the compaction item the app waits for:
# the default delivery is `steer` with a made id, a given id and `delivery: "queue"` are echoed, and the fold really
# happened (the usage counts it). Two turns fold, as in the manual fold of the context reads.
def test_compacting_from_the_app_folds_and_answers_the_item() -> Result[Void]
  replies = ["text.sse", "text.sse", "summary.sse", "text.sse", "text.sse", "summary.sse"]
  H.using(H.Setup(replies: replies, compat_password: "secret", approvals: false)) do |h|
    _ = try made(h, "ses_compact1")
    _ = try prompt(h, "ses_compact1", "msg_compact01", "One.")
    _ = try finished(h, "ses_compact1")
    _ = try prompt(h, "ses_compact1", "msg_compact02", "Two.")
    _ = try finished(h, "ses_compact1")

    before = Time.now_ms
    folded = try compact(h, "ses_compact1", "{}")
    after = Time.now_ms
    try Test.eq(folded.status, 200)
    top = try JSON.parse(folded.text)
    try Test.eq(object_keys(top), ["data"])
    item = field(top, "data")
    try Test.eq(object_keys(item), ["delivery", "id", "payload", "sessionID", "time", "type"])
    try Test.eq(object_keys(field(item, "time")), ["created"])
    try Test.eq(text_of(item, "type"), "compaction")
    try Test.eq(text_of(item, "delivery"), "steer")
    try Test.eq(text_of(item, "sessionID"), "ses_compact1")
    try Test.assert(text_of(item, "id").start_with?("msg_"), "no made id: #{folded.text}")
    created = int_of(field(item, "time"), "created")
    try Test.assert(created >= before and created <= after, "creation time #{created} outside [#{before}, #{after}]")
    try Test.eq(object_keys(field(item, "payload")), [])

    usage = try usage_of(h, "ses_compact1")
    try Test.eq(bool_of(usage, "compacted"), true)
    try Test.eq(int_of(usage, "compactionCount"), 1)

    _ = try made(h, "ses_compact2")
    _ = try prompt(h, "ses_compact2", "msg_compact03", "One.")
    _ = try finished(h, "ses_compact2")
    _ = try prompt(h, "ses_compact2", "msg_compact04", "Two.")
    _ = try finished(h, "ses_compact2")

    queued = try compact(h, "ses_compact2", "{\"id\":\"msg_client001\",\"delivery\":\"queue\"}")
    try Test.eq(queued.status, 200)
    item = field(try JSON.parse(queued.text), "data")
    try Test.eq([text_of(item, "id"), text_of(item, "delivery")], ["msg_client001", "queue"])
    Test.eq(int_of(try usage_of(h, "ses_compact2"), "compactionCount"), 1)
  end
end

# A compact while a turn runs is the app's 409 ConflictError (Finn cannot fold mid-turn; it does not queue the
# fold); once the turn ends, the same call answers the item — with one turn of history there is nothing to fold,
# and the item is answered all the same, as it is for a fresh session.
def test_a_compact_while_a_turn_runs_conflicts_and_answers_after_it() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse@hold"], compat_password: "secret")) do |h|
    _ = try made(h, "ses_busy1")
    _ = try prompt(h, "ses_busy1", "msg_busy00001", "Go.")
    _ = try H.next_request(h)

    refused = try compact(h, "ses_busy1", "{}")
    try Test.eq(refused.status, 409)
    body = try JSON.parse(refused.text)
    try Test.eq(text_of(body, "_tag"), "ConflictError")
    try Test.eq(text_of(body, "resource"), "ses_busy1")
    try Test.assert(not text_of(body, "message").empty?, "no message: #{refused.text}")

    H.release(h)
    _ = try finished(h, "ses_busy1")
    folded = try compact(h, "ses_busy1", "{}")
    try Test.eq(folded.status, 200)
    item = field(try JSON.parse(folded.text), "data")
    try Test.eq([text_of(item, "type"), text_of(item, "delivery")], ["compaction", "steer"])
    Test.eq(int_of(try usage_of(h, "ses_busy1"), "compactionCount"), 0)
  end
end

# A compact with nothing to fold (a fresh session) still answers the item; an unknown session is the reads'
# SessionNotFoundError, and a bad delivery, a bad id and a body that is no JSON are the prompt's payload error.
def test_compacting_a_fresh_session_and_the_bad_calls() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    _ = try made(h, "ses_fresh1")
    folded = try compact(h, "ses_fresh1", "{}")
    try Test.eq(folded.status, 200)
    item = field(try JSON.parse(folded.text), "data")
    try Test.eq([text_of(item, "type"), text_of(item, "delivery")], ["compaction", "steer"])
    try Test.assert(text_of(item, "id").start_with?("msg_"), "no made id: #{folded.text}")
    try Test.eq(int_of(try usage_of(h, "ses_fresh1"), "compactionCount"), 0)

    bad = [
      ["{\"delivery\":\"bogus\"}", "Expected \"steer\" | \"queue\""],
      ["{\"id\":\"nope\"}", "Expected a string starting with \"msg_\""],
      ["{not json", "Expected a valid JSON body"],
    ]

    for case_ in bad
      got = try compact(h, "ses_fresh1", case_[0])
      parsed = try JSON.parse(got.text)
      try Test.eq(
        ["#{got.status}", text_of(parsed, "_tag"), text_of(parsed, "kind")],
        ["400", "InvalidRequestError", "Payload"],
      )

      try Test.assert(text_of(parsed, "message").include?(case_[1]), "#{case_[0]}: #{got.text}")
    end

    gone = try compact(h, "ses_nope", "{}")
    try Test.eq(gone.status, 404)
    body = try JSON.parse(gone.text)
    try Test.eq(text_of(body, "_tag"), "SessionNotFoundError")
    Test.eq(text_of(body, "sessionID"), "ses_nope")
  end
end

# The compaction id is claimed as a prompt's: an id another session has used (here, as a prompt's) conflicts, with
# the compaction's own message and the id as resource, and nothing folds in the session that asked.
def test_a_compact_with_an_id_of_another_session_conflicts() -> Result[Void]
  replies = ["text.sse", "text.sse", "text.sse", "summary.sse"]
  H.using(H.Setup(replies: replies, compat_password: "secret", approvals: false)) do |h|
    _ = try made(h, "ses_claim_a")
    _ = try prompt(h, "ses_claim_a", "msg_shared1", "One.")
    _ = try finished(h, "ses_claim_a")

    _ = try made(h, "ses_claim_b")
    _ = try prompt(h, "ses_claim_b", "msg_claim_b1", "One.")
    _ = try finished(h, "ses_claim_b")
    _ = try prompt(h, "ses_claim_b", "msg_claim_b2", "Two.")
    _ = try finished(h, "ses_claim_b")

    refused = try compact(h, "ses_claim_b", "{\"id\":\"msg_shared1\"}")
    try Test.eq(refused.status, 409)
    body = try JSON.parse(refused.text)
    try Test.eq(text_of(body, "_tag"), "ConflictError")
    try Test.eq(text_of(body, "resource"), "msg_shared1")
    try Test.eq(text_of(body, "message"), "Compaction input ID conflicts with an existing durable record: msg_shared1")
    Test.eq(int_of(try usage_of(h, "ses_claim_b"), "compactionCount"), 0)
  end
end

# A compaction id repeated in its own session answers the item again without folding again, as a prompt repeat
# starts no second turn.
def test_a_compact_replay_in_its_session_answers_without_refolding() -> Result[Void]
  replies = ["text.sse", "text.sse", "summary.sse", "text.sse", "summary.sse"]
  H.using(H.Setup(replies: replies, compat_password: "secret", approvals: false)) do |h|
    _ = try made(h, "ses_replay1")
    _ = try prompt(h, "ses_replay1", "msg_replay01", "One.")
    _ = try finished(h, "ses_replay1")
    _ = try prompt(h, "ses_replay1", "msg_replay02", "Two.")
    _ = try finished(h, "ses_replay1")

    folded = try compact(h, "ses_replay1", "{\"id\":\"msg_compact001\"}")
    try Test.eq(folded.status, 200)
    try Test.eq(int_of(try usage_of(h, "ses_replay1"), "compactionCount"), 1)

    _ = try prompt(h, "ses_replay1", "msg_replay03", "Three.")
    _ = try finished(h, "ses_replay1")
    repeated = try compact(h, "ses_replay1", "{\"id\":\"msg_compact001\"}")
    try Test.eq(repeated.status, 200)
    item = field(try JSON.parse(repeated.text), "data")
    try Test.eq(
      [text_of(item, "id"), text_of(item, "type"), text_of(item, "delivery")],
      ["msg_compact001", "compaction", "steer"],
    )

    try Test.eq(int_of(try usage_of(h, "ses_replay1"), "compactionCount"), 1)

    # Deleted through `/v1`, its claim is stale: the repeat is the not-found, not the item.
    try Test.eq((try H.call(h, "DELETE", Protocol.session_path("ses_replay1"), "", H.auth(h))).status, 200)
    gone = try compact(h, "ses_replay1", "{\"id\":\"msg_compact001\"}")
    try Test.eq(gone.status, 404)
    Test.eq(text_of(try JSON.parse(gone.text), "_tag"), "SessionNotFoundError")
  end
end

# A summary the model refuses (the `400` reply the compaction tests use) fails the fold: the app gets the 500 with
# the fold's own message, nothing was folded and the history is whole; the id was let go, so the same call retried
# with a summary that works folds.
def test_a_failed_summary_answers_500_leaves_the_history_and_retries() -> Result[Void]
  replies = ["text.sse", "text.sse", "400:bad_request.json", "summary.sse"]
  H.using(H.Setup(replies: replies, compat_password: "secret", approvals: false)) do |h|
    _ = try made(h, "ses_fail1")
    _ = try prompt(h, "ses_fail1", "msg_fail0001", "One.")
    _ = try finished(h, "ses_fail1")
    _ = try prompt(h, "ses_fail1", "msg_fail0002", "Two.")
    _ = try finished(h, "ses_fail1")

    refused = try compact(h, "ses_fail1", "{\"id\":\"msg_compact002\"}")
    try Test.eq(refused.status, 500)
    body = try JSON.parse(refused.text)
    try Test.eq(text_of(body, "_tag"), "UnknownError")
    try Test.assert(
      text_of(body, "message").start_with?("the history was not compacted:"),
      "the fold's message is lost: #{refused.text}",
    )

    try Test.eq(int_of(try usage_of(h, "ses_fail1"), "compactionCount"), 0)
    shown = JSON.encode(try context_of(h, "ses_fail1"))
    try Test.assert(shown.include?("One.") and shown.include?("Two."), "the history changed: #{shown}")

    folded = try compact(h, "ses_fail1", "{\"id\":\"msg_compact002\"}")
    try Test.eq(folded.status, 200)
    item = field(try JSON.parse(folded.text), "data")
    try Test.eq(text_of(item, "id"), "msg_compact002")
    Test.eq(int_of(try usage_of(h, "ses_fail1"), "compactionCount"), 1)
  end
end

# A compaction id claimed by a session that was deleted through `/v1` (which does not clear this listener's claims)
# and made again under the same id is no replay of the new session: the repeat folds the new one.
def test_a_compact_replay_after_recreating_the_session_folds_the_new_one() -> Result[Void]
  replies = ["text.sse", "text.sse", "summary.sse", "text.sse", "text.sse", "summary.sse"]
  H.using(H.Setup(replies: replies, compat_password: "secret", approvals: false)) do |h|
    _ = try made(h, "ses_reinc1")
    _ = try prompt(h, "ses_reinc1", "msg_reinc01", "One.")
    _ = try finished(h, "ses_reinc1")
    _ = try prompt(h, "ses_reinc1", "msg_reinc02", "Two.")
    _ = try finished(h, "ses_reinc1")
    folded = try compact(h, "ses_reinc1", "{\"id\":\"msg_compact003\"}")
    try Test.eq(folded.status, 200)
    try Test.eq(int_of(try usage_of(h, "ses_reinc1"), "compactionCount"), 1)

    try Test.eq((try H.call(h, "DELETE", Protocol.session_path("ses_reinc1"), "", H.auth(h))).status, 200)
    _ = try made(h, "ses_reinc1")
    _ = try prompt(h, "ses_reinc1", "msg_reinc03", "One.")
    _ = try finished(h, "ses_reinc1")
    _ = try prompt(h, "ses_reinc1", "msg_reinc04", "Two.")
    _ = try finished(h, "ses_reinc1")

    repeated = try compact(h, "ses_reinc1", "{\"id\":\"msg_compact003\"}")
    try Test.eq(repeated.status, 200)
    item = field(try JSON.parse(repeated.text), "data")
    try Test.eq(text_of(item, "id"), "msg_compact003")
    Test.eq(int_of(try usage_of(h, "ses_reinc1"), "compactionCount"), 1)
  end
end
