import HTTP from "std/http"
import Testing from "pkg/bond/testing"
import Exchange from "../src/providers/exchange"
import OpencodeApp from "../src/http/opencode_app"
import Config from "../src/config/config"
import H from "support/harness"

# `opencode:secret`, `opencode:wrong` and `bob:secret`, base64 as a client sends them.
GOOD = "b3BlbmNvZGU6c2VjcmV0"
WRONG = "b3BlbmNvZGU6d3Jvbmc="
BOB = "Ym9iOnNlY3JldA=="

def basic(encoded: String) -> List[HTTP.Header] = [HTTP.Header(name: "Authorization", value: "Basic #{encoded}")]

def header_value(response: HTTP.Response, name: String) -> List[String] = HTTP.header_values(response.headers, name)

def text(response: HTTP.Response) -> Result[String] = String.from_bytes(response.body)

def reader_of(values: Map[String, String]) -> Fn[String, Result[String]]
  ->(name) {
    case values.get(name)
      some(value) -> ok(value)
      none -> fallback_env(name)
    end
  }
end

def fallback_env(name: String) -> Result[String]
  case name
    "FINN_STATE_DIR" -> ok("/state")
    "FINN_DATA_DIR" -> ok("/data")
    _ -> error("not set")
  end
end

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
  hosted = Testing.request(
    app,
    "GET",
    "/api/info",
    basic(GOOD).push(HTTP.Header(name: "Host", value: "finn.example:4096")),
  )

  hosted_body = try text(hosted)
  try Test.assert(hosted_body.include?("\"urls\":[\"http://finn.example:4096\"]"), "the info body: #{hosted_body}")
  colon = OpencodeApp.app("p@ss:word", [], "/tmp")
  try Test.eq(Testing.request(colon, "GET", "/api/info", basic("b3BlbmNvZGU6cEBzczp3b3Jk")).status, 200)
  duplicate = basic(GOOD).push(HTTP.Header(name: "Authorization", value: "Basic #{GOOD}"))
  try Test.eq(Testing.request(app, "GET", "/api/info", duplicate).status, 401)
  navigate = Testing.request(app, "GET", "/api/info", [HTTP.Header(name: "Sec-Fetch-Mode", value: "navigate")])
  try Test.eq(header_value(navigate, "www-authenticate"), ["Basic realm=\"Secure Area\""])

  tabbed = Testing.request(app, "GET", "/api/info", [HTTP.Header(name: "Authorization", value: "Basic\t#{GOOD}")])
  try Test.eq(tabbed.status, 200)
  extra = Testing.request(app, "GET", "/api/info", [HTTP.Header(name: "Authorization", value: "Basic #{GOOD} extra")])
  try Test.eq(extra.status, 401)
  spaced = Testing.request(app, "GET", "/api/info", [HTTP.Header(name: "Authorization", value: "Basic  #{GOOD}")])
  try Test.eq(spaced.status, 200)
  alphabet = OpencodeApp.app("a?>~", [], "/tmp")
  try Test.eq(Testing.request(alphabet, "GET", "/api/info", basic("b3BlbmNvZGU6YT8+fg==")).status, 200)
  blocked = Testing.request(app, "GET", "/api/info?auth_token=!!!", basic(GOOD))
  try Test.eq(blocked.status, 401)
  quoted_app = OpencodeApp.app("secret", [], "/tmp/a\"b")
  quoted_body = try text(Testing.request(quoted_app, "GET", "/api/info", basic(GOOD)))
  try Test.assert(quoted_body.include?("\"tmp\":\"/tmp/a\\\"b\""), "the info body: #{quoted_body}")

  token = Testing.request(app, "GET", "/api/info?auth_token=#{GOOD}", [])
  try Test.eq(token.status, 200)
  padded = Testing.request(app, "GET", "/api/info?auth_token=#{GOOD}=", [])
  Test.eq(padded.status, 200)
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

  wrong_method = Testing.request(app, "POST", "/api/info", basic(GOOD))
  try Test.eq(wrong_method.status, 404)
  wrong_body = try text(wrong_method)
  try Test.assert(wrong_body.include?("NotFoundError"), "the 404 body: #{wrong_body}")
  try Test.eq(Testing.request(app, "OPTIONS", "/api/info", basic(GOOD)).status, 404)

  same_site = basic(GOOD)
    .push(HTTP.Header(name: "Origin", value: "https://evil.example"))
    .push(HTTP.Header(name: "Sec-Fetch-Site", value: "same-site"))
    .push(HTTP.Header(name: "Sec-Fetch-Mode", value: "cors"))

  try Test.eq(Testing.request(app, "GET", "/api/info", same_site).status, 403)

  # A rebinding name that resolves here is same-site with a Host matching its Origin: no same-host
  # allowance may let it through, credentials or not.
  rebinding = basic(GOOD)
    .push(HTTP.Header(name: "Origin", value: "https://evil.example"))
    .push(HTTP.Header(name: "Host", value: "evil.example"))
    .push(HTTP.Header(name: "Sec-Fetch-Site", value: "same-site"))
    .push(HTTP.Header(name: "Sec-Fetch-Mode", value: "cors"))

  rebound = Testing.request(app, "GET", "/api/info", rebinding)
  try Test.eq(rebound.status, 403)
  try Test.eq(header_value(rebound, "access-control-allow-origin"), [])
  try Test.eq(Testing.request(app, "GET", "//api/info", evil).status, 403)
  try Test.eq(Testing.request(app, "GET", "/%61pi/info", evil).status, 403)

  navigating = basic(GOOD)
    .push(HTTP.Header(name: "Origin", value: "https://evil.example"))
    .push(HTTP.Header(name: "Sec-Fetch-Site", value: "cross-site"))
    .push(HTTP.Header(name: "Sec-Fetch-Mode", value: "navigate"))

  try Test.eq(Testing.request(app, "GET", "/api/info", navigating).status, 403)
  try Test.eq(Testing.request(app, "GET", "/API/info", navigating).status, 403)

  extra = OpencodeApp.app("secret", ["https://extra.example"], "/tmp")
  extra_denied = Testing.request(
    extra,
    "GET",
    "/api/info",
    [
      HTTP.Header(name: "Origin", value: "https://extra.example"),
      HTTP.Header(name: "Sec-Fetch-Site", value: "cross-site"),
      HTTP.Header(name: "Sec-Fetch-Mode", value: "cors"),
    ],
  )

  try Test.eq(extra_denied.status, 401)
  try Test.eq(header_value(extra_denied, "access-control-allow-origin"), ["https://extra.example"])
  Test.eq(Testing.request(app, "GET", "/api/session", basic(GOOD)).status, 404)
end

def preflight_headers(origin: String, requested: String) -> List[HTTP.Header]
  [
    HTTP.Header(name: "Origin", value: origin),
    HTTP.Header(name: "Access-Control-Request-Method", value: "POST"),
    HTTP.Header(name: "Access-Control-Request-Headers", value: requested),
  ]
end

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def text_of(json: JSON.Value, key: String) -> String = JSON.string(field(json, key)).unwrap_or("")

def array_items(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(items) -> items
    _ -> []
  end
end

# The preflight answers for the app's origins match the recorded OpenCode 2.5.1 ones: the requested headers are
# reflected and `Vary` names what the answer depends on. Only a plain list of header names is reflected, and only
# for an allowed origin.
def test_preflight_reflects_the_requested_headers_as_the_recording() -> Result[Void]
  app = OpencodeApp.app("secret", [], "/tmp")
  recorded = try JSON.parse(try File.read_text("tests/fixtures/opencode/cors.preflight.json"))
  items = array_items(field(recorded, "timeline"))
  answers = items.select { |item| text_of(item, "kind") == "response" }
  asked = items.select { |item| text_of(item, "kind") == "request" }
  try Test.assert(asked.size >= 4, "the recorded preflights: #{asked.size}")
  for item in asked
    sent = field(item, "headers")
    origin = text_of(sent, "Origin")
    requested = text_of(sent, "Access-Control-Request-Headers")
    got = Testing.request(app, "OPTIONS", "/api/session/ses_x/prompt", preflight_headers(origin, requested))
    heard = field(answers.select { |answer| text_of(answer, "label") == text_of(item, "label") }[0], "headers")
    try Test.eq(got.status, 204)
    for name in ["access-control-allow-origin", "access-control-allow-headers", "access-control-allow-methods", "vary"]
      try Test.eq(header_value(got, name), [text_of(heard, name)])
    end
  end

  for hostile in ["authorization, bad header", "x-a,", "a" * 2000, "authorization;x=y", ""]
    refused = Testing.request(app, "OPTIONS", "/api/info", preflight_headers("https://app.opencode.ai", hostile))
    try Test.eq(header_value(refused, "access-control-allow-headers"), ["authorization"])
  end

  no_method = Testing.request(
    app,
    "OPTIONS",
    "/api/info",
    [
      HTTP.Header(name: "Origin", value: "https://app.opencode.ai"),
      HTTP.Header(name: "Authorization", value: "Basic #{GOOD}"),
      HTTP.Header(name: "Access-Control-Request-Headers", value: "x-secret"),
    ],
  )

  try Test.eq(header_value(no_method, "access-control-allow-headers"), [])
  try Test.eq(header_value(no_method, "vary"), ["Origin"])
  stranger = Testing.request(app, "OPTIONS", "/api/info", preflight_headers("https://evil.example", "x-secret"))
  try Test.eq(header_value(stranger, "access-control-allow-origin"), [])
  try Test.eq(header_value(stranger, "access-control-allow-headers"), [])
  try Test.eq(header_value(stranger, "vary"), ["Origin, Access-Control-Request-Headers"])
  simple = Testing.request(
    app,
    "GET",
    "/api/info",
    [
      HTTP.Header(name: "Origin", value: "https://app.opencode.ai"),
      HTTP.Header(name: "Authorization", value: "Basic #{GOOD}"),
    ],
  )

  Test.eq(header_value(simple, "vary"), ["Origin"])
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

def test_compat_settings_come_from_the_environment() -> Result[Void]
  values = {
    "FINN_COMPAT_PASSWORD": "secret",
    "FINN_COMPAT_HOST": "0.0.0.0",
    "FINN_COMPAT_PORT": "4100",
    "FINN_COMPAT_CORS": "https://a.example, https://b.example",
  }

  options = try Config.from_env(reader_of(values))
  try Test.eq(options.compat_password, some("secret"))
  try Test.eq(options.compat_port, 4100)
  try Test.eq(options.compat_host, "0.0.0.0")
  try Test.eq(options.compat_cors, ["https://a.example", "https://b.example"])

  empty = try Config.from_env(reader_of({"FINN_COMPAT_PASSWORD": ""}))
  Test.eq(empty.compat_password, none)
end

def test_a_bad_compat_port_fails_the_start() -> Result[Void]
  for bad in ["lots", "-1", "70000"]
    try Test.error?(Config.from_env(reader_of({"FINN_COMPAT_PORT": bad})))
  end

  ok()
end
