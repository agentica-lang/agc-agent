# The web UI plumbing: the HTTPS-only gate in front of `/webui` and of cookie auth, password login against the
# users file (reloaded per attempt), the session cookie, and the Bearer token beside it. Direct loopback HTTP is
# plain HTTP; `X-Forwarded-Proto: https` on the loopback bind is the stand-in for a TLS terminator in front.

import HTTP from "std/http"
import Testing from "pkg/bond/testing"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Server from "../src/http/server"
import Users from "../src/config/users"
import H from "support/harness"

def test_the_webui_gate_login_and_cookie() -> Result[Void]
  H.using(H.Setup(replies: [], profiles: true)) do |h|
    try seed_user(h)
    page = try call(h, "GET", "/webui", "", [])
    try Test.eq(page.status, 403)
    try Test.assert((try text(page)).include?("only served over HTTPS"), try text(page))
    denied = try call(h, "POST", "/webui/login", login_body("ana", "correct horse battery"), [])
    try Test.eq(denied.status, 403)
    try Test.eq(HTTP.header_values(denied.headers, "set-cookie"), [])
    wrong = try call(h, "POST", "/webui/login", login_body("ana", "wrong horse battery"), [xfp()])
    try Test.eq(wrong.status, 401)
    unknown = try call(h, "POST", "/webui/login", login_body("mallory", "wrong horse battery"), [xfp()])
    try Test.eq(unknown.status, 401)
    try Test.eq(try text(unknown), try text(wrong))
    good = try call(h, "POST", "/webui/login", login_body("Ana", "correct horse battery"), [xfp()])
    try Test.eq(good.status, 200)
    try Test.eq(try text(good), "{\"username\":\"ana\"}")
    cookies = HTTP.header_values(good.headers, "set-cookie")
    try Test.eq(cookies.size, 1)
    sent = cookies[0]
    for flag in ["HttpOnly", "Secure", "SameSite=Lax", "Path=/", "Max-Age=604800"]
      try Test.assert(sent.include?(flag), sent)
    end

    token = try cookie_token(good)
    form = try call(h, "GET", "/webui", "", [xfp()])
    try Test.eq(form.status, 200)
    try Test.assert((try text(form)).include?("password"), try text(form))
    try Test.assert(not (try text(form)).include?("logged in as"), try text(form))
    home = try call(h, "GET", "/webui", "", [xfp(), cookie(token)])
    try Test.eq(home.status, 200)
    try Test.assert((try text(home)).include?("logged in as ana"), try text(home))
    sessions = try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(token)])
    try Test.eq(sessions.status, 200)
    anonymous = try call(h, "GET", Protocol.SESSIONS_PATH, "", [])
    try Test.eq(anonymous.status, 401)
    bearer = try call(h, "GET", Protocol.SESSIONS_PATH, "", [bearer_header(h)])
    try Test.eq(bearer.status, 200)
    # A foreign Host, socketless: the std client will not send one, and the guard refuses before any socket.
    app = Server.app(h.token, h.server.sessions, h.server.control)
    foreign = Testing.request(app, "GET", "/webui", [xfp(), HTTP.Header(name: "Host", value: "evil.example:9999")])
    try Test.eq(foreign.status, 403)
    out = try call(h, "POST", "/webui/logout", "", [xfp(), cookie(token)])
    try Test.eq(out.status, 200)
    cleared = HTTP.header_values(out.headers, "set-cookie")
    try Test.eq(cleared.size, 1)
    try Test.assert(cleared[0].include?("Max-Age=0"), cleared[0])
    dead = try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(token)])
    Test.eq(dead.status, 401)
  end
end

private

def seed_user(h: H.Harness) -> Result[Void]
  try Users.add("#{h.base}/config/finn/webui-users.json", "ana", "correct horse battery")
  ok()
end

def call(h: H.Harness, method: String, path: String, body: String, headers: List[HTTP.Header]) -> Result[HTTP.Response]
  Exchange.whole(method, "#{h.url}#{path}", body.bytes, headers, HTTP.ClientOptions(timeout_ms: 10000))
end

def text(response: HTTP.Response) -> Result[String] = String.from_bytes(response.body)

def login_body(username: String, password: String) -> String
  JSON.encode(JSON.object({"username": JSON.from(username), "password": JSON.from(password)}))
end

def xfp() -> HTTP.Header = HTTP.Header(name: "X-Forwarded-Proto", value: "https")

def cookie(token: String) -> HTTP.Header = HTTP.Header(name: "Cookie", value: "finn_webui=#{token}")

def bearer_header(h: H.Harness) -> HTTP.Header = HTTP.Header(name: "Authorization", value: "Bearer #{h.token}")

def cookie_token(response: HTTP.Response) -> Result[String]
  values = HTTP.header_values(response.headers, "set-cookie")
  return error("no single set-cookie header: #{values.inspect}") if values.size != 1

  first = values[0].split(";").first
  prefix = "finn_webui="
  return error("the cookie is not finn_webui: #{first}") if not first.start_with?(prefix)

  ok(first.slice(prefix.length, first.length - prefix.length))
end
