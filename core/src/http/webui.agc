## The web UI login: its in-memory sessions, the login/logout routes and the page shell at `/webui`.
##
## A web session is a random token in an `HttpOnly; Secure` cookie; the store keeps only its SHA-256 and the
## username it belongs to (`"username|expiry_ms"`, 7 days), so a copy of the store holds no token that works.
## Sessions live in memory only: a server restart forgets them, and the cookie stops working with them.
##
## HTTPS only: Bond has no TLS listener yet, so the web UI exists only behind a TLS terminator — a loopback
## bind plus exactly one `X-Forwarded-Proto: https` header (`https?`). With a non-loopback bind that header
## would be forgeable by any remote client, so the gate stays shut there until Bond grows a TLS listener; the
## docs say to terminate TLS in front of a loopback bind.

import HTTP from "std/http"
import Bond from "pkg/bond/bond"
import Password from "pkg/password/password"
import Protocol from "pkg/protocol/protocol"
import Users from "../config/users"
import Sessions from "../session/session"

HTTPS_MESSAGE = "the web UI is only served over HTTPS"
COOKIE_NAME = "finn_webui"
## How long a web session lives, from its login (7 days).
SESSION_MS = 604_800_000
INVALID_LOGIN = "invalid username or password"

LOGIN_PAGE = <<~HTML
  <!doctype html>
  <html><head><title>Finn</title><meta name="viewport" content="width=device-width, initial-scale=1"></head>
  <body>
  <h1>Finn</h1>
  <form id="login">
  <label>Username <input name="username" autocomplete="username" required></label>
  <label>Password <input name="password" type="password" autocomplete="current-password" required></label>
  <button type="submit">log in</button>
  <p id="error"></p>
  </form>
  <script>
  document.getElementById('login').addEventListener('submit', async (event) => {
    event.preventDefault();
    const data = new FormData(event.target);
    const reply = await fetch('/webui/login', {
      method: 'POST',
      headers: {'content-type': 'application/json'},
      body: JSON.stringify({username: data.get('username'), password: data.get('password')}),
    });
    if (reply.ok) {
      location.reload();
    } else {
      document.getElementById('error').textContent = 'invalid username or password';
    }
  });
  </script>
  </body></html>
HTML

struct Store
  cells: ATS[String, String]
end

## An empty session store.
def new_store() -> Store = Store(cells: ATS.new())

## Whether the request arrived over HTTPS, as the gate in `server` reads it: the bind is loopback (this
## configured host is `127.0.0.1`, `localhost` or `::1`) and exactly one `X-Forwarded-Proto` header is
## `https`. A repeated header is refused as a wrong one, like in `server`.
def https?(bind_host: String, conn: Bond.Conn) -> Bool
  return false if not loopback_bind?(bind_host)

  values = HTTP.header_values(conn.headers, "x-forwarded-proto")
  values.size == 1 and values[0] == "https"
end

## The username the cookie of `conn` names, when its session is there and has not ended; an ended or malformed
## entry is dropped as it is found.
def username_of(store: Store, conn: Bond.Conn) -> Optional[String]
  for token in option_list(cookie_token(conn))
    key = token_hash(token)
    for stored in option_list(stored_value(store, key))
      return some(stored.split("|").first) if live?(stored)

      ATS.delete(store.cells, key)
    end
  end

  none
end

## `POST /webui/login`: check the JSON credentials against the users file, reloaded here on every attempt so a
## `finn user` edit needs no restart. An unknown user takes the same time and gets the same 401 body as a wrong
## password; a file that does not load surfaces its own message (never a secret, never a bypass) as a 500.
def login(store: Store, sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case login_request(conn)
    ok(request) -> login_with(store, sessions, conn, request)
    error(_) -> ok(invalid_body(conn))
  end
end

## `POST /webui/logout`: forget the cookie's session and clear the cookie, logged in or not.
def logout(store: Store, conn: Bond.Conn) -> Result[Bond.Conn]
  username = username_of(store, conn)
  for token in option_list(cookie_token(conn))
    ATS.delete(store.cells, token_hash(token))
  end

  body = JSON.encode(JSON.object({"username": JSON.from(username.unwrap_or(""))}))
  ok(Bond.header(json_conn(conn, 200, body), "set-cookie", cookie_value("", 0)))
end

## `GET /webui`: the login form, or — with a live session — the logged-in placeholder the app replaces later.
def page(store: Store, conn: Bond.Conn) -> Result[Bond.Conn]
  for username in option_list(username_of(store, conn))
    return ok(html(conn, home_page(username)))
  end

  ok(html(conn, LOGIN_PAGE))
end

private

struct LoginRequest
  username: String
  password: String
end

def loopback_bind?(host: String) -> Bool = ["127.0.0.1", "localhost", "::1"].include?(host)

def token_hash(token: String) -> String = OpenSSL.Digest.sha256_hexdigest(token.bytes)

def cookie_value(token: String, max_age: Int) -> String
  "#{COOKIE_NAME}=#{token}; HttpOnly; Secure; SameSite=Lax; Path=/; Max-Age=#{max_age}"
end

# The token of the single Cookie header: split on `;`, exact name match; a repeated Cookie header reads as none.
def cookie_token(conn: Bond.Conn) -> Optional[String]
  values = HTTP.header_values(conn.headers, "cookie")
  return none if values.size != 1

  prefix = "#{COOKIE_NAME}="
  for part in values[0].split(";")
    pair = part.strip
    if pair.start_with?(prefix)
      token = pair.slice(prefix.length, pair.length - prefix.length)
      return some(token) if not token.empty?
    end
  end

  none
end

def stored_value(store: Store, key: String) -> Optional[String]
  case ATS.get(store.cells, key)
    ok(found) -> some(found)
    error(_) -> none
  end
end

# A stored `"username|expiry_ms"` that has not ended.
def live?(stored: String) -> Bool
  parts = stored.split("|")
  return false if parts.size != 2

  case parts[1].to_i
    ok(expiry) -> expiry > Time.now_ms()
    error(_) -> false
  end
end

def login_request(conn: Bond.Conn) -> Result[LoginRequest]
  JSON.decode(try String.from_bytes(conn.body), LoginRequest, true)
end

def invalid_body(conn: Bond.Conn) -> Bond.Conn
  failure_conn(conn, 400, "invalid", "the login body must be {\"username\", \"password\"}")
end

def login_with(store: Store, sessions: Sessions.Sessions, conn: Bond.Conn, request: LoginRequest) -> Result[Bond.Conn]
  for found in option_list(Users.path(sessions.options.env))
    return login_at(store, conn, found, Users.normalize(request.username), request.password)
  end

  ok(failure_conn(conn, 500, "users_unavailable", "no users file is configured"))
end

def login_at(store: Store, conn: Bond.Conn, path: String, username: String, password: String) -> Result[Bond.Conn]
  case Users.load(path)
    ok(accounts) -> check_password(store, conn, accounts, username, password)
    error(e) -> ok(failure_conn(conn, 500, "users_unavailable", e.message))
  end
end

def check_password(
  store: Store,
  conn: Bond.Conn,
  accounts: List[Users.Account],
  username: String,
  password: String,
) -> Result[Bond.Conn]
  for account in accounts
    if account.username == username
      case Password.verify(password, account.password_hash)
        ok(matched) if matched -> return ok(logged_in(store, conn, username))
        ok(_) -> return ok(invalid_login(conn))
        error(_) -> return ok(invalid_login(conn))
      end
    end
  end

  Password.verify_nobody()
  ok(invalid_login(conn))
end

def invalid_login(conn: Bond.Conn) -> Bond.Conn = failure_conn(conn, 401, "unauthorized", INVALID_LOGIN)

def logged_in(store: Store, conn: Bond.Conn, username: String) -> Bond.Conn
  token = OpenSSL.Random.hex(32)
  ATS.put(store.cells, token_hash(token), "#{username}|#{Time.now_ms() + SESSION_MS}")
  body = JSON.encode(JSON.object({"username": JSON.from(username)}))
  Bond.header(json_conn(conn, 200, body), "set-cookie", cookie_value(token, SESSION_MS / 1000))
end

def failure_conn(conn: Bond.Conn, status: Int, kind: String, message: String) -> Bond.Conn
  json_conn(conn, status, Protocol.encode_failure(Protocol.Failure(kind: kind, message: message)))
end

def json_conn(conn: Bond.Conn, status: Int, text: String) -> Bond.Conn
  Bond.header(Bond.text(conn, status, text), "content-type", "application/json")
end

def html(conn: Bond.Conn, page: String) -> Bond.Conn
  Bond.header(Bond.text(conn, 200, page), "content-type", "text/html; charset=utf-8")
end

def home_page(username: String) -> String
  [
    "<!doctype html>",
    "<html><head><title>Finn</title></head><body>",
    "<p>logged in as #{username}</p>",
    "<button id=\"logout\" type=\"button\">log out</button>",
    "<script>document.getElementById('logout').addEventListener('click', async () => {",
    "  await fetch('/webui/logout', {method: 'POST'});",
    "  location.reload();",
    "});</script>",
    "</body></html>",
  ].join("\n")
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(found) -> [found]
    none -> []
  end
end
