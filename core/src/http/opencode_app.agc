## The OpenCode-compatible app: a second Bond app, on its own listener, answering `GET /api/info` behind
## Basic auth and CORS, and OpenCode-shaped errors everywhere else until the later phases mount the API.
## The `/v1` app in `server` is untouched: this one shares nothing but the process.

import Bond from "pkg/bond/bond"
import Cli from "../config/cli"
import Auth from "opencode_auth"
import Wire from "opencode_wire"

CHALLENGE = "Basic realm=\"Secure Area\""
UNAUTHORIZED_MESSAGE = "Authentication required"

## The routes: cross-site refusal, preflight and the password in `guard` (before), the CORS headers on
## every answer in `cors_headers` (after, which also runs for halted and 404 answers), then the one route.
def app(password: String, cors: List[String], tmp: String) -> Bond.App
  Bond.app()
    |> Bond.before(->(conn) { ok(guard(password, cors, conn)) })
    |> Bond.after(->(conn) { answer_405_as_404(conn) })
    |> Bond.after(->(conn) { ok(cors_headers(cors, conn)) })
    |> Bond.get("/api/info", ->(conn) { ok(info(conn, tmp)) })
    |> Bond.not_found(->(conn) { ok(no_route(conn)) })
end

def info(conn: Bond.Conn, tmp: String) -> Bond.Conn
  host = Auth.header(conn, "host")
  urls: List[String] = []
  if not host.empty?
    urls = ["http://#{host}"]
  end

  answer = Wire.encode_info(Wire.Info(version: Cli.version(), pid: System.pid, urls: urls, tmp: tmp))
  Bond.header(Bond.text(conn, 200, answer), "content-type", "application/json")
end

def no_route(conn: Bond.Conn) -> Bond.Conn
  message = "no route for #{conn.method} #{conn.path}"
  Bond.header(Bond.text(conn, 404, Wire.encode_error("NotFoundError", message)), "content-type", "application/json")
end

## A wrong method on `/api/info` is a 404 in the OpenCode shape, not Bond's plain-text 405.
def answer_405_as_404(conn: Bond.Conn) -> Result[Bond.Conn]
  return ok(no_route(conn)) if conn.status == 405

  ok(conn)
end

private

## Unlike the `/v1` guard, any `Host` is accepted here and echoed in `/api/info`: the app reaches this
## listener by the URL the user typed, and the password is the credential, checked after the site guard.
def guard(password: String, cors: List[String], conn: Bond.Conn) -> Bond.Conn
  if Auth.cross_site?(conn, cors)
    return refuse(conn, 403, "ForbiddenError", "Cross-site requests to the API are not allowed")
  end

  return Bond.halt(conn, 204, "") if preflight?(conn)

  return conn if Auth.authorized?(conn, password)

  unauthorized(conn)
end

def unauthorized(conn: Bond.Conn) -> Bond.Conn
  body = Wire.encode_error("UnauthorizedError", UNAUTHORIZED_MESSAGE)
  answered = Bond.header(Bond.text(conn, 401, body), "content-type", "application/json")
  if Auth.challenge?(conn)
    answered = Bond.header(answered, "www-authenticate", CHALLENGE)
  end

  answered.with(halted: true)
end

def refuse(conn: Bond.Conn, status: Int, tag: String, message: String) -> Bond.Conn
  body = Wire.encode_error(tag, message)
  typed = Bond.header(Bond.text(conn, status, body), "content-type", "application/json")
  typed.with(halted: true)
end

## The CORS headers of an allowed origin, on every answer; the preflight ones only on an `OPTIONS`.
def cors_headers(cors: List[String], conn: Bond.Conn) -> Bond.Conn
  origin = Auth.header(conn, "origin")
  return conn if origin.empty?

  return conn if not Auth.allowed_origin?(conn, cors)

  answered = Bond.header(conn, "access-control-allow-origin", origin)
  answered = Bond.header(answered, "vary", "Origin")
  if conn.method == "OPTIONS"
    answered = Bond.header(answered, "access-control-allow-methods", "GET, HEAD, PUT, PATCH, POST, DELETE")
    answered = Bond.header(answered, "access-control-allow-headers", "authorization")
    answered = Bond.header(answered, "access-control-max-age", "86400")
  end

  answered
end

## A real CORS preflight: `OPTIONS` to the API with an `Origin` and a requested method. Any other
## `OPTIONS` goes through auth and the routes like every other method.
def preflight?(conn: Bond.Conn) -> Bool
  return false if conn.method != "OPTIONS"
  return false if not api_path?(conn.path)
  return false if Auth.header(conn, "origin").empty?

  not Auth.header(conn, "access-control-request-method").empty?
end

def api_path?(path: String) -> Bool = path == "/api" or path.start_with?("/api/")
