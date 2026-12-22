# The web page's route-level contract, driven exactly as the page drives it — with the web cookie: list
# sessions, create one, snapshot it, send a turn, stream its events; stop a held turn; answer an approval.
# The JavaScript itself runs in no harness here (there is no browser), so these tests pin the routes, bodies
# and event kinds the page renders, and the page's own markers that it wires them up.

import HTTP from "std/http"
import SSE from "pkg/sse/sse"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Users from "../src/config/users"
import H from "support/harness"

def test_the_page_and_a_turn_over_the_cookie() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"], profiles: true)) do |h|
    try seed(h)
    token = try login(h)
    page = try call(h, "GET", "/webui", "", [xfp(), cookie(token)])
    try Test.eq(page.status, 200)
    page_text = try String.from_bytes(page.body)
    for marker in [
      "id=\"sessions\"", "id=\"messages\"", "id=\"composer\"", "id=\"send\"", "/v1/sessions", "approval_requested",
      "turn_finished",
    ]
      try Test.assert(page_text.include?(marker), "the page is missing #{marker}")
    end

    # The served JavaScript must carry literal `\n` escapes (two characters), not real newlines inside its
    # string literals: the heredoc that serves it processes escapes, so a single backslash in the source
    # would ship an unterminated literal and a dead page.
    try Test.assert(page_text.include?("function stripApproval"), "the served strict strip is missing")
    try Test.assert(page_text.include?("function stripText"), "the served general strip is missing")
    try Test.assert(
      page_text.include?("[\\u0000-\\u0008\\u000b-\\u001f"),
      "the served approval strip class is not pinned",
    )

    try Test.assert(page_text.include?("\\\\u2061-\\\\u2065"), "the served stripApproval pattern form is not pinned")

    try Test.assert(page_text.include?("split(\"\\n\")"), "the served split is not a JS newline escape")
    try Test.assert(page_text.include?("indexOf(\"\\n\\n\")"), "the served frame separator is not a JS newline escape")
    try Test.eq(page_text.split("indexOf(\"\\n\\n\")").size - 1, 2)
    try Test.assert(
      page_text.include?("d.command + \"\\n\" + d.output"),
      "the served shell join is not a JS newline escape",
    )

    try Test.assert(page_text.include?("\"\\n\" : \"\""), "the served data join is not a JS newline escape")
    try Test.assert(
      page_text.include?("replaceAll(\"%3A\", \":\")"),
      "the served approval path does not restore colons for child approvals",
    )

    for field in [
      "pending_approvals", "pending_questions", "question_asked", "/questions/", "turn_from_event_id", "stop_reason",
      "\"allow\"", "\"deny\"",
    ]
      try Test.assert(page_text.include?(field), "the page is missing #{field}")
    end

    listed = try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(token)])
    try Test.eq(listed.status, 200)
    try Test.eq((try Protocol.decode_session_list(try text(listed))).sessions, [])
    created = try call(
      h,
      "POST",
      Protocol.SESSIONS_PATH,
      Protocol.encode_new_session(Protocol.NewSession(cwd: h.work, model: none)),
      [xfp(), cookie(token)],
    )

    try Test.eq(created.status, 201)
    id = (try Protocol.decode_session_created(try text(created))).id
    listed = try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(token)])
    try Test.eq((try Protocol.decode_session_list(try text(listed))).sessions.map { |s| s.id }, [id])
    snapshot = try session(h, id, token)
    try Test.eq(snapshot.history, [])
    try Test.eq(snapshot.turn_id, none)
    accepted = try call(
      h,
      "POST",
      Protocol.messages_path(id),
      Protocol.encode_send_message(Protocol.SendMessage(text: "Say hello.")),
      [xfp(), cookie(token)],
    )

    try Test.eq(accepted.status, 202)
    try Test.assert(not (try Protocol.decode_message_accepted(try text(accepted))).turn_id.empty?, "no turn")
    sub = try subscribe_cookie(h, id, token, some(0))
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    kinds = kinds_of(sub)
    try Test.assert(kinds.include?(Protocol.EventKind.TurnStarted), kinds.inspect)
    try Test.assert(kinds.include?(Protocol.EventKind.TextDelta), kinds.inspect)
    try Test.assert(kinds.include?(Protocol.EventKind.TurnFinished), kinds.inspect)
    H.close(sub)
    finished = try session(h, id, token)
    try Test.eq(finished.turn_id, none)
    Test.assert(finished.history.map { |m| m.text }.join("\n").include?("Hello"), finished.history.inspect)
  end
end

def test_stopping_a_held_turn_over_the_cookie() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse@hold"], profiles: true)) do |h|
    try seed(h)
    token = try login(h)
    id = try create(h, token)
    accepted = try call(
      h,
      "POST",
      Protocol.messages_path(id),
      Protocol.encode_send_message(Protocol.SendMessage(text: "Say hello.")),
      [xfp(), cookie(token)],
    )

    turn_id = (try Protocol.decode_message_accepted(try text(accepted))).turn_id
    sub = try subscribe_cookie(h, id, token, some(0))
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    stopped = try call(
      h,
      "POST",
      Protocol.stop_path(id),
      Protocol.encode_stop_turn(Protocol.StopTurn(turn_id: some(turn_id))),
      [xfp(), cookie(token)],
    )

    try Test.eq(stopped.status, 200)
    try Test.eq((try Protocol.decode_stopped(try text(stopped))).stopped, true)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    H.release(h)
    Test.eq((try session(h, id, token)).turn_id, none)
  end
end

def test_an_approval_answered_deny_over_the_cookie() -> Result[Void]
  H.using(H.Setup(replies: ["bash_rm.sse", "text.sse"], profiles: true)) do |h|
    try seed(h)
    token = try login(h)
    id = try create(h, token)
    try File.write_text("#{h.work}/open.txt", "gone\n")
    try call(
      h,
      "POST",
      Protocol.messages_path(id),
      Protocol.encode_send_message(Protocol.SendMessage(text: "Remove it.")),
      [xfp(), cookie(token)],
    )

    sub = try subscribe_cookie(h, id, token, some(0))
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    requests = approvals_of(sub)
    try Test.eq(requests.size, 1)
    answered = try call(
      h,
      "POST",
      Protocol.approval_path(id, requests[0].approval_id),
      Protocol.encode_approve(Protocol.Approve(decision: Protocol.Decision.Deny)),
      [xfp(), cookie(token)],
    )

    try Test.eq(answered.status, 200)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    Test.assert(File.stat("#{h.work}/open.txt").ok?, "the denied rm ran anyway")
  end
end

private

def seed(h: H.Harness) -> Result[Void]
  try Users.save("#{h.base}/config/finn/webui-users.json", [try account("correct horse battery")])
  ok()
end

def account(password: String) -> Result[Users.Account]
  ok(
    Users.Account(
      username: "ana",
      user_id: "123e4567-e89b-42d3-a456-426614174000",
      password_hash: try cheap_hash(password),
    ),
  )
end

def cheap_hash(password: String) -> Result[String]
  salt = "0123456789abcdef".bytes
  key = try OpenSSL.KDF.scrypt(password.bytes, salt, 1024, 8, 1, 32)
  ok("scrypt$1024$8$1$#{Base64.strict_encode64(salt)}$#{Base64.strict_encode64(key)}")
end

def login(h: H.Harness) -> Result[String]
  body = JSON.encode(JSON.object({"username": JSON.from("ana"), "password": JSON.from("correct horse battery")}))
  got = try call(h, "POST", "/webui/login", body, [xfp()])
  try Test.eq(got.status, 200)
  cookie_token(got)
end

def create(h: H.Harness, token: String) -> Result[String]
  got = try call(
    h,
    "POST",
    Protocol.SESSIONS_PATH,
    Protocol.encode_new_session(Protocol.NewSession(cwd: h.work, model: none)),
    [xfp(), cookie(token)],
  )

  try Test.eq(got.status, 201)
  ok((try Protocol.decode_session_created(try text(got))).id)
end

def session(h: H.Harness, id: String, token: String) -> Result[Protocol.Session]
  got = try call(h, "GET", Protocol.session_path(id), "", [xfp(), cookie(token)])
  try Test.eq(got.status, 200)
  Protocol.decode_session(try text(got))
end

def subscribe_cookie(h: H.Harness, id: String, token: String, last: Optional[Int]) -> Result[H.Sub]
  headers = [xfp(), cookie(token)]
  for at in option_list(last)
    headers = headers.push(HTTP.Header(name: Protocol.LAST_EVENT_ID_HEADER, value: Protocol.format_event_id(at)))
  end

  stream = try HTTP.open(
    "GET",
    "#{h.url}#{Protocol.events_path(id)}",
    "".bytes,
    headers,
    HTTP.ClientOptions(timeout_ms: 10000),
  )

  return error("events: #{stream.status}") if stream.status != 200

  ok(H.Sub(stream: stream, parser: SSE.parser(), seen: []))
end

def kinds_of(sub: H.Sub) -> List[Protocol.EventKind] = sub.seen.map { |seen| Protocol.event_kind(seen.event) }

def approvals_of(sub: H.Sub) -> List[Protocol.ApprovalRequested]
  found: List[Protocol.ApprovalRequested] = []
  for seen in sub.seen
    case seen.event
      Protocol.Event.ApprovalRequested(request) -> found = found.push(request)
      _ -> nil
    end
  end

  found
end

def call(h: H.Harness, method: String, path: String, body: String, headers: List[HTTP.Header]) -> Result[HTTP.Response]
  Exchange.whole(method, "#{h.url}#{path}", body.bytes, headers, HTTP.ClientOptions(timeout_ms: 10000))
end

def text(response: HTTP.Response) -> Result[String] = String.from_bytes(response.body)

def xfp() -> HTTP.Header = HTTP.Header(name: "X-Forwarded-Proto", value: "https")

def cookie(token: String) -> HTTP.Header = HTTP.Header(name: "Cookie", value: "__Host-finn_webui=#{token}")

def cookie_token(response: HTTP.Response) -> Result[String]
  values = HTTP.header_values(response.headers, "set-cookie")
  return error("no single set-cookie header: #{values.inspect}") if values.size != 1

  first = values[0].split(";").first
  prefix = "__Host-finn_webui="
  return error("the cookie is not __Host-finn_webui: #{first}") if not first.start_with?(prefix)

  ok(first.slice(prefix.length, first.length - prefix.length))
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(found) -> [found]
    none -> []
  end
end
