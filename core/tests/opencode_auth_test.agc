import HTTP from "std/http"
import Testing from "pkg/bond/testing"
import Exchange from "../src/providers/exchange"
import OpencodeApp from "../src/http/opencode_app"
import H from "support/harness"

# `opencode:secret`, `opencode:wrong` and `bob:secret`, base64 as a client sends them.
GOOD = "b3BlbmNvZGU6c2VjcmV0"
WRONG = "b3BlbmNvZGU6d3Jvbmc="
BOB = "Ym9iOnNlY3JldA=="

def basic(encoded: String) -> List[HTTP.Header] = [HTTP.Header(name: "Authorization", value: "Basic #{encoded}")]

def header_value(response: HTTP.Response, name: String) -> List[String] = HTTP.header_values(response.headers, name)

def text(response: HTTP.Response) -> Result[String] = String.from_bytes(response.body)

# `GET /api/info` needs the password (user `opencode`), by header or by `auth_token`, and answers the
# OpenCode info without a socket.
def test_info_requires_the_password_and_answers_it() -> Result[Void]
  app = OpencodeApp.app("secret", [], "/tmp")
  noauth = Testing.request(app, "GET", "/api/info", [])
  try Test.eq(noauth.status, 401)
  noauth_body = try text(noauth)
  try Test.assert(noauth_body.include?("\"_tag\":\"UnauthorizedError\""), "the 401 body: #{noauth_body}")
  try Test.eq(header_value(noauth, "www-authenticate"), ["Basic realm=\"Secure Area\""])

  good = Testing.request(app, "GET", "/api/info", basic(GOOD))
  try Test.eq(good.status, 200)
  good_body = try text(good)
  try Test.assert(good_body.include?("\"version\":"), "the info body: #{good_body}")
  try Test.assert(good_body.include?("\"pid\":"), "the info body: #{good_body}")
  try Test.assert(good_body.include?("\"tmp\":\"/tmp\""), "the info body: #{good_body}")
  try Test.assert(good_body.include?("\"persistentPty\":false"), "the info body: #{good_body}")

  try Test.eq(Testing.request(app, "GET", "/api/info", basic(WRONG)).status, 401)
  try Test.eq(Testing.request(app, "GET", "/api/info", basic(BOB)).status, 401)
  token = Testing.request(app, "GET", "/api/info?auth_token=#{GOOD}", [])
  Test.eq(token.status, 200)
end

# A browser preflight from the app's origin gets 204 and its CORS headers; a cross-site call from another
# origin is refused, and a fetch from the app gets no `WWW-Authenticate` challenge to stall on.
def test_cors_preflight_and_cross_site_refusal() -> Result[Void]
  app = OpencodeApp.app("secret", [], "/tmp")
  preflight = Testing.request(
    app,
    "OPTIONS",
    "/api/info",
    [
      HTTP.Header(name: "Origin", value: "https://app.opencode.ai"),
      HTTP.Header(name: "Access-Control-Request-Method", value: "GET"),
      HTTP.Header(name: "Access-Control-Request-Headers", value: "authorization"),
    ],
  )

  try Test.eq(preflight.status, 204)
  try Test.eq(header_value(preflight, "access-control-allow-origin"), ["https://app.opencode.ai"])
  try Test.eq(header_value(preflight, "access-control-allow-headers"), ["authorization"])
  try Test.eq(header_value(preflight, "access-control-max-age"), ["86400"])
  methods = header_value(preflight, "access-control-allow-methods")[0]
  try Test.assert(methods.include?("POST"), "allow-methods: #{methods}")

  evil = basic(GOOD)
    .push(HTTP.Header(name: "Origin", value: "https://evil.example"))
    .push(HTTP.Header(name: "Sec-Fetch-Site", value: "cross-site"))
    .push(HTTP.Header(name: "Sec-Fetch-Mode", value: "cors"))

  refused = Testing.request(app, "GET", "/api/session", evil)
  try Test.eq(refused.status, 403)
  try Test.eq(header_value(refused, "access-control-allow-origin"), [])
  refused_body = try text(refused)
  try Test.assert(refused_body.include?("ForbiddenError"), "the 403 body: #{refused_body}")

  denied = Testing.request(
    app,
    "GET",
    "/api/info",
    [
      HTTP.Header(name: "Origin", value: "https://app.opencode.ai"),
      HTTP.Header(name: "Sec-Fetch-Site", value: "cross-site"),
      HTTP.Header(name: "Sec-Fetch-Mode", value: "cors"),
    ],
  )

  try Test.eq(denied.status, 401)
  try Test.eq(header_value(denied, "www-authenticate"), [])
  try Test.eq(header_value(denied, "access-control-allow-origin"), ["https://app.opencode.ai"])
  Test.eq(Testing.request(app, "GET", "/api/session", basic(GOOD)).status, 404)
end

# With a password the harness server also listens on the compat port, and `/v1` answers on its own as before.
def test_the_compat_listener_starts_with_the_server() -> Result[Void]
  H.using(H.Setup(replies: [], compat_password: "secret")) do |h|
    try Test.assert(h.server.compat_port > 0, "the compat port is bound: #{h.server.compat_port}")
    try Test.assert(h.server.compat_http.some?, "the compat listener runs")
    options = HTTP.ClientOptions(timeout_ms: 10000)
    info = try Exchange.whole("GET", "#{h.compat_url}/api/info", "".bytes, basic(GOOD), options)
    try Test.eq(info.status, 200)
    try Test.eq((try H.get(h, "/v1/health")).status, 200)
    denied = try Exchange.whole("GET", "#{h.compat_url}/api/info", "".bytes, [], options)
    Test.eq(denied.status, 401)
  end
end

def test_no_compat_listener_without_a_password() -> Result[Void]
  H.using(H.Setup(replies: [])) do |h| Test.eq(h.server.compat_port, 0) end
end
