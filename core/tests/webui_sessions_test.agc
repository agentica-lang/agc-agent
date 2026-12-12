# Web sessions against the users file: a login's cookie dies when the password changes or the user is removed
# (the session revalidates fingerprint and file snapshot), and lives while the file does not change. Seeded
# with a minimum-cost digest; the only full-cost scrypt here is the `passwd` hash and the login that verifies
# it.

import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Users from "../src/config/users"
import H from "support/harness"

def test_sessions_die_when_the_password_changes_or_the_user_is_removed() -> Result[Void]
  H.using(H.Setup(replies: [], profiles: true)) do |h|
    path = "#{h.base}/config/finn/webui-users.json"
    try Users.save(path, [try account("ana", "correct horse battery")])
    first = try login(h, "correct horse battery")
    try Test.eq((try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(first)])).status, 200)
    try Users.passwd(path, "ana", "a new battery staple")
    try Test.eq((try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(first)])).status, 401)
    second = try login(h, "a new battery staple")
    try Test.eq((try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(second)])).status, 200)
    # An unchanged file since the second login: still signed in.
    try Test.eq((try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(second)])).status, 200)
    try Users.remove(path, "ana")
    Test.eq((try call(h, "GET", Protocol.SESSIONS_PATH, "", [xfp(), cookie(second)])).status, 401)
  end
end

private

def login(h: H.Harness, password: String) -> Result[String]
  body = JSON.encode(JSON.object({"username": JSON.from("ana"), "password": JSON.from(password)}))
  got = try call(h, "POST", "/webui/login", body, [xfp()])
  try Test.eq(got.status, 200)
  cookie_token(got)
end

def account(username: String, password: String) -> Result[Users.Account]
  ok(
    Users.Account(
      username: username,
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

def call(h: H.Harness, method: String, path: String, body: String, headers: List[HTTP.Header]) -> Result[HTTP.Response]
  Exchange.whole(method, "#{h.url}#{path}", body.bytes, headers, HTTP.ClientOptions(timeout_ms: 10000))
end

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
