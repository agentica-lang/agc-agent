## Basic auth (user `opencode`), CORS origins and cross-site rejection for the compat listener, mirroring
## OpenCode's `middleware/authorization.ts`, `cors.ts` and `request-site.ts`. Decisions over a `Bond.Conn`
## only: no I/O and no state, so the wiring in `opencode_app` stays thin.

import HTTP from "std/http"
import Regex from "std/regex"
import Bond from "pkg/bond/bond"

OPENCODE_USER = "opencode"
HEADER_NAME = /\A[A-Za-z0-9!#$%&'*+.^_`|~-]{1,128}\z/
MAX_REQUESTED_HEADERS = 1024
LABEL_CHARS = "abcdefghijklmnopqrstuvwxyz0123456789-"

## Whether the request carries the password, by `Authorization: Basic` or by the `auth_token` query
## parameter (base64 of `user:password`, as OpenCode's media and socket clients send it).
def authorized?(conn: Bond.Conn, password: String) -> Bool
  case credential(conn)
    some(text) -> matches?(text, password)
    none -> false
  end
end

## Whether the request's `Origin` may call the API: absent, or an allowed CORS origin. There is no
## same-host allowance: this listener serves no same-origin UI, and trusting `Host` would let a
## rebinding name that resolves here pass both checks.
def allowed_origin?(conn: Bond.Conn, extras: List[String]) -> Bool
  origin = header(conn, "origin")
  origin.empty? or allowed_cors_origin?(origin, extras)
end

## The CORS allowlist: localhost and loopback on any port, the OpenCode app's own origins, the desktop
## shells, and the origins the user asked for (`FINN_COMPAT_CORS`).
def allowed_cors_origin?(origin: String, extras: List[String]) -> Bool
  return true if extras.include?(origin)
  return true if origin.start_with?("http://localhost:") or origin.start_with?("http://127.0.0.1:")
  return true if origin == "oc://renderer"

  return true if ["tauri://localhost", "http://tauri.localhost", "https://tauri.localhost"].include?(origin)

  opencode_origin?(origin)
end

## Whether a 401 to this request carries the `WWW-Authenticate` challenge: only browser-less clients and
## page navigations get it, so a fetch from the app is not stalled by the browser's own credentials prompt.
def challenge?(conn: Bond.Conn) -> Bool
  mode = header(conn, "sec-fetch-mode")
  mode.empty? or mode == "navigate"
end

## Whether the path is the API's, as upstream compares it: lowercased and cut at `;` or `#`, so `/API/info`
## and `/api;/info` are the API too (Bond canonicalizes `//` and `%XX`, but not case).
def api_path?(conn: Bond.Conn) -> Bool
  path = conn.path.downcase.split(";")[0].split("#")[0]
  path == "/api" or path.start_with?("/api/")
end

## Whether a write comes from a page that may not call the API: it has an `Origin` that is not an allowed one, or two.
## Unlike a read, it is refused even without `Sec-Fetch-Site`: a form post is a write that a browser makes without a
## CORS check, and a cached Basic login would go with it.
def foreign_write?(conn: Bond.Conn, extras: List[String]) -> Bool
  return false if not write?(conn)

  origins = HTTP.header_values(conn.headers, "origin")
  origins.size > 1 or origins.any? { |origin| not allowed_cors_origin?(origin, extras) }
end

## Why the body of a write is refused, if it is: it must be `application/json`, which a form or a `text/plain` post
## from a page cannot send without a preflight. A write with no body and no content type (an interrupt) passes.
def media_problem(conn: Bond.Conn) -> Optional[String]
  return none if not write?(conn)

  types = HTTP.header_values(conn.headers, "content-type")
  return none if types.empty? and conn.body.size == 0
  return none if types.size == 1 and types[0].split(";")[0].strip.downcase == "application/json"

  some("Content-Type must be application/json")
end

## Whether to refuse the request before CORS, as OpenCode's request-site guard does: a cross-site or
## same-site browser request to `/api` from an origin that may not call it, navigations included.
def cross_site?(conn: Bond.Conn, extras: List[String]) -> Bool
  site = header(conn, "sec-fetch-site")
  return false if site != "cross-site" and site != "same-site"

  return false if not api_path?(conn)

  return true if header(conn, "sec-fetch-mode") == "navigate"

  origin = header(conn, "origin")
  return false if origin.empty?

  not allowed_origin?(conn, extras)
end

## The header names a preflight asks to send, as given: none unless it is one list of header names, so no
## other text is ever copied into an answer.
def requested_headers(conn: Bond.Conn) -> Optional[String]
  asked = header(conn, "access-control-request-headers")
  return none if asked.empty? or asked.length > MAX_REQUESTED_HEADERS

  for name in asked.split(",")
    return none if not Regex.match?(name.strip, HEADER_NAME)
  end

  some(asked)
end

## A request header; a repeated one reads as absent, as `server`'s guard does.
def header(conn: Bond.Conn, name: String) -> String
  values = HTTP.header_values(conn.headers, name)
  return "" if values.size != 1

  values[0]
end

## Whether a write starts work (a session, a turn, a compaction): what a server that is stopping refuses, as `/v1`
## does.
def starts_work?(conn: Bond.Conn) -> Bool
  return false if conn.method != "POST"

  (
    conn.path == "/api/session" or
    (conn.path.start_with?("/api/session/") and (conn.path.end_with?("/prompt") or conn.path.end_with?("/compact")))
  )
end

private

def write?(conn: Bond.Conn) -> Bool = ["POST", "PUT", "PATCH", "DELETE"].include?(conn.method) and api_path?(conn)

## The decoded `user:password` text of the request's credential, if it carries one. As upstream, a present
## `auth_token` is the credential even when it does not decode; the header is then not tried.
def credential(conn: Bond.Conn) -> Optional[String]
  case Bond.query_all(conn, "auth_token")
    ok(values) ->
      for value in values
        return decode64_text(value) if not value.empty?
      end

    error(_) -> nil
  end

  fields: List[String] = []
  for part in header(conn, "authorization").replace("\t", " ").split(" ")
    if not part.empty?
      fields = fields.push(part)
    end
  end

  return decode64_text(fields[1]) if fields.size == 2 and fields[0].downcase == "basic"

  none
end

## OpenCode sends standard base64 (`btoa`, `Buffer`); tolerate the urlsafe alphabet and missing padding too.
def decode64_text(encoded: String) -> Optional[String]
  urlsafe = encoded.replace("+", "-").replace("/", "_")
  for candidate in [encoded, urlsafe, without_padding(urlsafe)]
    case Base64.urlsafe_decode64(candidate)
      ok(bytes) ->
        case String.from_bytes(bytes)
          ok(text) -> return some(text)
          error(_) -> nil
        end

      error(_) -> nil
    end
  end

  none
end

def without_padding(text: String) -> String
  trimmed = text
  while trimmed.end_with?("=")
    trimmed = trimmed.slice(0, trimmed.length - 1)
  end

  trimmed
end

## The user must be `opencode` and the password must match, in constant time.
def matches?(text: String, password: String) -> Bool
  case split_user_pass(text)
    some(parts) ->
      return false if parts[0] != OPENCODE_USER

      OpenSSL.HMAC.secure_compare(parts[1].bytes, password.bytes)

    none -> false
  end
end

## Splits at the first colon; a password may carry more colons.
def split_user_pass(text: String) -> Optional[List[String]]
  case text.index_of(":")
    some(at) -> some([text.slice(0, at), text.slice(at + 1, text.length - at - 1)])
    none -> none
  end
end

## `https://` followed by `opencode.ai` or a subdomain of it with plain DNS labels.
def opencode_origin?(origin: String) -> Bool
  return false if not origin.start_with?("https://")

  host = origin.slice(8, origin.length - 8)
  return false if host.empty? or host.include?("/") or host.include?(":")

  return true if host == "opencode.ai"

  return valid_labels?(host.slice(0, host.length - ".opencode.ai".length)) if host.end_with?(".opencode.ai")

  false
end

def valid_labels?(labels: String) -> Bool
  for label in labels.split(".")
    return false if not label_ok?(label)
  end

  true
end

def label_ok?(label: String) -> Bool
  return false if label.empty?

  for index in (0...label.length).to_a
    case LABEL_CHARS.index_of(label.slice(index, 1))
      some(_) -> nil
      none -> return false
    end
  end

  true
end
