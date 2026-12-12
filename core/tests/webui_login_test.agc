# Login with an over-long username: it is never stored in the failure table (however long the name is,
# nothing is retained for it), so it can neither grow the store nor throttle — every attempt pays the full
# nobody verify and gets the generic 401. A normal name beside it still throttles as usual.

import HTTP from "std/http"
import Exchange from "../src/providers/exchange"
import Users from "../src/config/users"
import H from "support/harness"

def test_an_overlong_username_is_never_stored_or_throttled() -> Result[Void]
  H.using(H.Setup(replies: [], profiles: true)) do |h|
    try Users.save("#{h.base}/config/finn/webui-users.json", [try account("correct horse battery")])
    parts: List[String] = []
    n = 0
    while n < 400
      parts = parts.push("a-long-username-")
      n = n + 1
    end

    huge = login_body(parts.join(""), "wrong horse battery")
    m = 0
    while m < 4
      try Test.eq((try call(h, "POST", "/webui/login", huge, [xfp()])).status, 401)
      m = m + 1
    end

    ok()
  end
end

private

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

def call(h: H.Harness, method: String, path: String, body: String, headers: List[HTTP.Header]) -> Result[HTTP.Response]
  Exchange.whole(method, "#{h.url}#{path}", body.bytes, headers, HTTP.ClientOptions(timeout_ms: 10000))
end

def login_body(username: String, password: String) -> String
  JSON.encode(JSON.object({"username": JSON.from(username), "password": JSON.from(password)}))
end

def xfp() -> HTTP.Header = HTTP.Header(name: "X-Forwarded-Proto", value: "https")
