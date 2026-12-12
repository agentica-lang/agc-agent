# Login throttling: per-username failure backoff (known and unknown names alike), success clearing it, and
# the failure store's bound (oldest entry evicted at the cap, never a whole-table reset). Seeded with
# minimum-cost digests; the unknown-user rows pay the nobody verify each, as they must.

import HTTP from "std/http"
import Exchange from "../src/providers/exchange"
import Users from "../src/config/users"
import Webui from "../src/http/webui"
import H from "support/harness"

def test_repeated_login_failures_throttle_only_that_user() -> Result[Void]
  H.using(H.Setup(replies: [], profiles: true)) do |h|
    try seed_users(h)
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

def test_unknown_users_throttle_like_known_ones() -> Result[Void]
  H.using(H.Setup(replies: [], profiles: true)) do |h|
    try seed_users(h)
    wrong = login_body("mallory", "wrong horse battery")
    n = 0
    while n < 3
      try Test.eq((try call(h, "POST", "/webui/login", wrong, [xfp()])).status, 401)
      n = n + 1
    end

    Test.eq((try call(h, "POST", "/webui/login", wrong, [xfp()])).status, 429)
  end
end

def test_the_failure_store_evicts_the_oldest_entry_at_the_cap() -> Result[Void]
  store = Webui.new_store()
  for _round in [1, 2, 3]
    Webui.register_failure(store, "aaa-victim")
  end

  for _round in [1, 2, 3]
    Webui.register_failure(store, "zzz-recent")
  end

  try Test.assert(Webui.throttled?(store, "aaa-victim"), "the victim was not throttled before the cap")
  # Fill to the cap (1024 entries with these), then one fresh name past it: exactly one eviction.
  n = 0
  while n < 1023
    Webui.register_failure(store, "user#{n}")
    n = n + 1
  end

  try Test.assert(not Webui.throttled?(store, "aaa-victim"), "the oldest entry was not evicted")
  Test.assert(Webui.throttled?(store, "zzz-recent"), "a recent entry was evicted instead")
end

private

def seed_users(h: H.Harness) -> Result[Void]
  accounts = [
    try account("ana", "0", "correct horse battery"),
    try account("bob", "1", "correct horse battery"),
    try account("carol", "2", "correct horse battery"),
  ]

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
