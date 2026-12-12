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
    try seed_users(h, [try account("ana", "0", "correct horse battery")])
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
    long_password = [
      "a password that is far too long indeed ",
      "a password that is far too long indeed a password that is far too long indeed ",
      "a password that is far too long indeed a password that is far too long indeed ",
      "a password that is far too long indeed a password that is far too long indeed",
    ].join("")

    over_known = try call(h, "POST", "/webui/login", login_body("ana", long_password), [xfp()])
    try Test.eq(over_known.status, 401)
    over_unknown = try call(h, "POST", "/webui/login", login_body("mallory", long_password), [xfp()])
    try Test.eq(over_unknown.status, 401)
    try Test.eq(try text(over_unknown), try text(wrong))
    good = try call(h, "POST", "/webui/login", login_body("Ana", "correct horse battery"), [xfp()])
    try Test.eq(good.status, 200)
    try Test.eq(try text(good), "{\"username\":\"ana\"}")
    cookies = HTTP.header_values(good.headers, "set-cookie")
    try Test.eq(cookies.size, 1)
    sent = cookies[0]
    try Test.assert(sent.start_with?("__Host-finn_webui="), sent)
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
    # Rotation: logging in again with the cookie ends the session it replaced.
    again = try call(h, "POST", "/webui/login", login_body("ana", "correct horse battery"), [xfp(), cookie(token)])
    try Test.eq(again.status, 200)
    rotated = try cookie_token(again)
    try Test.assert(rotated != token, "the cookie was not rotated")
    try Test.eq((try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(token)])).status, 401)
    try Test.eq((try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(rotated)])).status, 200)
    # The cookie name twice in one header is ambiguous: no session.
    doubled = "__Host-finn_webui=#{rotated}; __Host-finn_webui=#{rotated}"
    try Test.eq((try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie_header(doubled)])).status, 401)
    token = rotated
    # A foreign Host under the trusted gate (loopback bind + XFP https) is allowed any Host: the terminator's
    # public name. Socketless, because the std client will not send a manual Host.
    app = Server.app(h.token, h.server.sessions, h.server.control)
    foreign = Testing.request(app, "GET", "/webui", [xfp(), HTTP.Header(name: "Host", value: "evil.example:9999")])
    try Test.eq(foreign.status, 200)
    out = try call(h, "POST", "/webui/logout", "", [xfp(), cookie(token)])
    try Test.eq(out.status, 200)
    cleared = HTTP.header_values(out.headers, "set-cookie")
    try Test.eq(cleared.size, 1)
    try Test.assert(cleared[0].include?("Max-Age=0"), cleared[0])
    dead = try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(token)])
    Test.eq(dead.status, 401)
  end
end

def test_repeated_login_failures_throttle_only_that_user() -> Result[Void]
  H.using(H.Setup(replies: [], profiles: true)) do |h|
    try seed_users(
      h,
      [
        try account("ana", "0", "correct horse battery"),
        try account("bob", "1", "correct horse battery"),
        try account("carol", "2", "correct horse battery"),
      ],
    )

    wrong_ana = login_body("ana", "wrong horse battery")
    n = 0
    while n < 3
      try Test.eq((try call(h, "POST", "/webui/login", wrong_ana, [xfp()])).status, 401)
      n = n + 1
    end

    try Test.eq((try call(h, "POST", "/webui/login", wrong_ana, [xfp()])).status, 429)
    try Test.eq((try call(h, "POST", "/webui/login", login_body("bob", "correct horse battery"), [xfp()])).status, 200)
    try Test.eq((try call(h, "POST", "/webui/login", login_body("ana", "correct horse battery"), [xfp()])).status, 429)
    wrong_carol = login_body("carol", "wrong horse battery")
    try Test.eq((try call(h, "POST", "/webui/login", wrong_carol, [xfp()])).status, 401)
    try Test.eq((try call(h, "POST", "/webui/login", wrong_carol, [xfp()])).status, 401)
    try Test.eq(
      (try call(h, "POST", "/webui/login", login_body("carol", "correct horse battery"), [xfp()])).status,
      200,
    )

    Test.eq((try call(h, "POST", "/webui/login", wrong_carol, [xfp()])).status, 401)
  end
end

def test_the_guard_host_and_https_matrix() -> Result[Void]
  H.using(H.Setup(replies: [], profiles: true)) do |h|
    try seed_users(h, [try account("ana", "0", "correct horse battery")])
    bearer = bearer_header(h)
    loopback_host = HTTP.Header(name: "Host", value: "127.0.0.1:1")
    app = Server.app(h.token, h.server.sessions, h.server.control)
    public_headers = [
      HTTP.Header(name: "Host", value: "finn.example.com"),
      HTTP.Header(name: "Origin", value: "https://finn.example.com"),
      xfp(),
    ]

    try Test.eq(
      Testing.request(app, "POST", "/webui/login", public_headers, login_body("ana", "wrong horse battery")).status,
      401,
    )

    try Test.eq(
      Testing.request(
        app,
        "POST",
        "/webui/login",
        public_headers.take(2),
        login_body("ana", "wrong horse battery"),
      ).status,
      403,
    )

    wild = Server.app(h.token, h.server.sessions, h.server.control, "0.0.0.0")
    try Test.eq(
      Testing.request(
        wild,
        "GET",
        Protocol.SESSIONS_PATH,
        [HTTP.Header(name: "Host", value: "evil.example:9999")],
      ).status,
      401,
    )

    named = Server.app(h.token, h.server.sessions, h.server.control, "192.0.2.10")
    try Test.eq(
      Testing.request(
        named,
        "GET",
        Protocol.HEALTH_PATH,
        [HTTP.Header(name: "Host", value: "192.0.2.10:8080"), bearer],
      ).status,
      200,
    )

    try Test.eq(
      Testing.request(
        named,
        "GET",
        Protocol.HEALTH_PATH,
        [HTTP.Header(name: "Host", value: "other.example:8080"), bearer],
      ).status,
      403,
    )

    try Test.eq(
      Testing.request(named, "GET", "/webui", [HTTP.Header(name: "Host", value: "192.0.2.10:8080"), xfp()]).status,
      403,
    )

    v6 = Server.app(h.token, h.server.sessions, h.server.control, "::1")
    try Test.eq(
      Testing.request(
        v6,
        "GET",
        Protocol.HEALTH_PATH,
        [HTTP.Header(name: "Host", value: "[::1]:8080"), bearer],
      ).status,
      200,
    )

    try Test.eq(
      Testing.request(
        app,
        "GET",
        Protocol.HEALTH_PATH,
        [loopback_host, bearer, HTTP.Header(name: "Origin", value: "https://127.0.0.1:1")],
      ).status,
      200,
    )

    try Test.eq(Testing.request(app, "GET", "/webui", [loopback_host, xfp(), xfp()]).status, 403)
    try Test.eq(
      Testing.request(
        app,
        "GET",
        "/webui",
        [loopback_host, HTTP.Header(name: "X-Forwarded-Proto", value: "http")],
      ).status,
      403,
    )

    ATS.put(h.server.control.flags, "draining", true)
    try Test.eq(
      Testing.request(
        app,
        "POST",
        "/webui/login",
        [loopback_host, xfp()],
        login_body("ana", "correct horse battery"),
      ).status,
      503,
    )

    ATS.delete(h.server.control.flags, "draining")
    ok()
  end
end

private

def seed_users(h: H.Harness, accounts: List[Users.Account]) -> Result[Void]
  try Users.save("#{h.base}/config/finn/webui-users.json", accounts)
  ok()
end

def account(username: String, number: String, password: String) -> Result[Users.Account]
  ok(
    Users.Account(
      username: username,
      user_id: "123e4567-e89b-42d3-a456-42661417400#{number}",
      password_hash: try cheap_hash(password),
    ),
  )
end

# A well-formed digest at the package's minimum cost: verifies in milliseconds, so login rows that are not
# about scrypt's cost stay cheap (the one full-cost path here is the unknown user's nobody verify).
def cheap_hash(password: String) -> Result[String]
  salt = "0123456789abcdef".bytes
  key = try OpenSSL.KDF.scrypt(password.bytes, salt, 1024, 8, 1, 32)
  ok("scrypt$1024$8$1$#{Base64.strict_encode64(salt)}$#{Base64.strict_encode64(key)}")
end

def call(h: H.Harness, method: String, path: String, body: String, headers: List[HTTP.Header]) -> Result[HTTP.Response]
  Exchange.whole(method, "#{h.url}#{path}", body.bytes, headers, HTTP.ClientOptions(timeout_ms: 10000))
end

def text(response: HTTP.Response) -> Result[String] = String.from_bytes(response.body)

def login_body(username: String, password: String) -> String
  JSON.encode(JSON.object({"username": JSON.from(username), "password": JSON.from(password)}))
end

def xfp() -> HTTP.Header = HTTP.Header(name: "X-Forwarded-Proto", value: "https")

def cookie(token: String) -> HTTP.Header = cookie_header("__Host-finn_webui=#{token}")

def cookie_header(value: String) -> HTTP.Header = HTTP.Header(name: "Cookie", value: value)

def bearer_header(h: H.Harness) -> HTTP.Header = HTTP.Header(name: "Authorization", value: "Bearer #{h.token}")

def cookie_token(response: HTTP.Response) -> Result[String]
  values = HTTP.header_values(response.headers, "set-cookie")
  return error("no single set-cookie header: #{values.inspect}") if values.size != 1

  first = values[0].split(";").first
  prefix = "__Host-finn_webui="
  return error("the cookie is not finn_webui: #{first}") if not first.start_with?(prefix)

  ok(first.slice(prefix.length, first.length - prefix.length))
end
