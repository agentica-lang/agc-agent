## The OpenCode-compatible app: a second Bond app, on its own listener, answering `GET /api/info` behind
## Basic auth and CORS, and OpenCode-shaped errors everywhere else until the later phases mount the API.
## The `/v1` app in `server` is untouched: this one shares nothing but the process.

import URI from "std/uri"
import Bond from "pkg/bond/bond"
import Protocol from "pkg/protocol/protocol"
import Cli from "../config/cli"
import Sessions from "../session/session"
import Auth from "opencode_auth"
import Catalog from "opencode_catalog"
import Translate from "opencode_sessions"
import Wire from "opencode_wire"

CHALLENGE = "Basic realm=\"Secure Area\""
UNAUTHORIZED_MESSAGE = "Authentication required"

## The routes: cross-site refusal, preflight and the password in `guard` (before), the CORS headers on
## every answer in `cors_headers` (after, which also runs for halted and 404 answers), then the one route.
def app(password: String, cors: List[String], tmp: String, sessions: Optional[Sessions.Sessions] = none) -> Bond.App
  built = Bond.app()
  built = built |> Bond.before(->(conn) { ok(guard(password, cors, conn)) })
  built = built |> Bond.after(->(conn) { answer_405_as_404(conn) })
  built = built |> Bond.after(->(conn) { ok(cors_headers(cors, conn)) })
  built = built |> Bond.get("/api/info", ->(conn) { ok(info(conn, tmp)) })
  case sessions
    some(real) -> built = with_reads(built, real)
    none -> nil
  end

  built |> Bond.not_found(->(conn) { ok(no_route(conn)) })
end

## The phase 2 reads over Finn's sessions: the session list, active, one and its messages, and the
## model, provider, agent, location, project and config reads.
def with_reads(app: Bond.App, sessions: Sessions.Sessions) -> Bond.App
  app
    |> Bond.get("/api/session", ->(conn) { list_sessions(sessions, conn) })
    |> Bond.get("/api/session/active", ->(conn) { active_sessions(sessions, conn) })
    |> Bond.get("/api/session/:sessionID", ->(conn) { get_session(sessions, conn) })
    |> Bond.get("/api/session/:sessionID/message", ->(conn) { list_messages(sessions, conn) })
    |> Bond.get("/api/model", ->(conn) { list_models(sessions, conn) })
    |> Bond.get("/api/model/default", ->(conn) { default_model(sessions, conn) })
    |> Bond.get("/api/provider", ->(conn) { list_providers(sessions, conn) })
    |> Bond.get("/api/provider/:providerID", ->(conn) { get_provider(sessions, conn) })
    |> Bond.get("/api/agent", ->(conn) { list_agents(sessions, conn) })
    |> Bond.get("/api/agent/:agentID", ->(conn) { get_agent(sessions, conn) })
    |> Bond.get("/api/location", ->(conn) { get_location(sessions, conn) })
    |> Bond.get("/api/project", ->(conn) { list_projects(sessions, conn) })
    |> Bond.get("/api/config", ->(conn) { get_config(sessions, conn) })
end

def info(conn: Bond.Conn, tmp: String) -> Bond.Conn
  host = Auth.header(conn, "host")
  urls: List[String] = []
  if not host.empty?
    urls = ["http://#{host}"]
  end

  answer = Wire.encode_info(Wire.Info(version: Cli.version(), pid: System.pid, urls: urls, tmp: tmp))
  json(conn, 200, answer)
end

def no_route(conn: Bond.Conn) -> Bond.Conn
  message = "no route for #{conn.method} #{conn.path}"
  json(conn, 404, Wire.encode_error("NotFoundError", message))
end

## A wrong method on `/api/info` is a 404 in the OpenCode shape, not Bond's plain-text 405.
def answer_405_as_404(conn: Bond.Conn) -> Result[Bond.Conn]
  return ok(no_route(conn)) if conn.status == 405

  ok(conn)
end

def list_sessions(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  limit = 50
  limit_text = query_text(conn, "limit")
  if not limit_text.empty?
    case limit_text.to_i
      ok(parsed) if parsed > 0 -> limit = parsed
      _ -> return ok(invalid_request(conn, "limit must be a positive number", "limit"))
    end
  end

  archived = query_text(conn, "archived")
  return ok(json(conn, 200, Wire.encode_session_list([], none, none))) if archived == "true"

  if archived != "" and archived != "false"
    return ok(invalid_request(conn, "archived must be true or false", "archived"))
  end

  order = query_text(conn, "order")
  if order != "" and order != "asc" and order != "desc"
    return ok(invalid_request(conn, "order must be asc or desc", "order"))
  end

  start = 0
  cursor = query_text(conn, "cursor")
  if not cursor.empty?
    case offset_of(cursor)
      ok(parsed) -> start = parsed
      error(_) -> return ok(invalid_cursor(conn))
    end
  end

  parent = query_text(conn, "parentID")
  return ok(json(conn, 200, Wire.encode_session_list([], none, none))) if parent != "" and parent != "null"

  case Sessions.list(sessions)
    ok(summaries) ->
      ordered = ordered_summaries(summaries, conn, order)
      page = page_of(ordered, start, limit).map { |summary| Translate.session_info(summary) }
      body = Wire.encode_session_list(page, previous_cursor(start, limit), next_cursor(start, limit, ordered.size))
      ok(json(conn, 200, body))

    error(e) -> ok(json(conn, 500, Wire.encode_error("UnknownError", e.message)))
  end
end

def ordered_summaries(
  summaries: List[Protocol.SessionSummary],
  conn: Bond.Conn,
  order: String,
) -> List[Protocol.SessionSummary]
  filtered = filter_summaries(summaries, conn)
  return reverse_of(filtered) if order == "asc"

  filtered
end

def filter_summaries(summaries: List[Protocol.SessionSummary], conn: Bond.Conn) -> List[Protocol.SessionSummary]
  directory = query_text(conn, "directory")
  if directory.empty?
    directory = directory_of(conn)
  end

  project = query_text(conn, "project")
  search = query_text(conn, "search").downcase
  filtered: List[Protocol.SessionSummary] = []
  for summary in summaries
    if directory_matches(summary, directory, project) and search_matches(summary, search)
      filtered = filtered.push(summary)
    end
  end

  filtered
end

def directory_matches(summary: Protocol.SessionSummary, directory: String, project: String) -> Bool
  return false if not directory.empty? and summary.cwd != directory

  project.empty? or Translate.project_id(summary.cwd) == project
end

def search_matches(summary: Protocol.SessionSummary, search: String) -> Bool
  search.empty? or summary.title.downcase.include?(search)
end

def active_sessions(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case Sessions.list(sessions)
    ok(summaries) ->
      entries: List[String] = []
      for summary in summaries
        case Sessions.snapshot(sessions, summary.id)
          ok(snapshot) ->
            if snapshot.turn_id.some?
              entries = entries.push("#{Wire.quoted(Translate.session_id(summary.id))}:{\"type\":\"running\"}")
            end

          error(_) -> nil
        end
      end

      ok(json(conn, 200, "{\"data\":{#{entries.join(",")}}}"))

    error(e) -> ok(json(conn, 500, Wire.encode_error("UnknownError", e.message)))
  end
end

def get_session(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  oc_id = try Bond.param(conn, "sessionID")
  case Sessions.snapshot(sessions, Translate.finn_session_id(oc_id))
    ok(snapshot) ->
      info = Translate.snapshot_info(snapshot, updated_s_of(sessions, snapshot.id))
      ok(json(conn, 200, "{\"data\":#{Wire.encode_session_info(info)}}"))

    error(e) -> ok(session_not_found(conn, oc_id, e.message))
  end
end

def list_messages(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  oc_id = try Bond.param(conn, "sessionID")
  case Sessions.snapshot(sessions, Translate.finn_session_id(oc_id))
    ok(snapshot) -> ok(messages_answer(sessions, conn, snapshot))
    error(e) -> ok(session_not_found(conn, oc_id, e.message))
  end
end

def messages_answer(sessions: Sessions.Sessions, conn: Bond.Conn, snapshot: Protocol.Session) -> Bond.Conn
  order = query_text(conn, "order")
  if order != "" and order != "asc" and order != "desc"
    return invalid_request(conn, "order must be asc or desc", "order")
  end

  limit = 50
  limit_text = query_text(conn, "limit")
  if not limit_text.empty?
    case limit_text.to_i
      ok(parsed) if parsed > 0 -> limit = parsed
      _ -> return invalid_request(conn, "limit must be a positive number", "limit")
    end
  end

  start = 0
  cursor = query_text(conn, "cursor")
  if not cursor.empty?
    case offset_of(cursor)
      ok(parsed) -> start = parsed
      error(_) -> return invalid_cursor(conn)
    end
  end

  provider = Translate.provider_of(snapshot.provider, snapshot.api)
  agent = "build"
  case snapshot.profile
    some(profile) -> agent = profile.name
    none -> nil
  end

  fallback_ms = updated_s_of(sessions, snapshot.id) * 1000
  records = Translate.encode_messages(
    snapshot.history,
    0,
    snapshot.id,
    agent,
    Translate.model_ref(provider, snapshot.model),
    provider,
    fallback_ms,
  )

  filtered = filter_records(records, query_text(conn, "type"))
  ordered = filtered
  if order != "asc"
    ordered = reverse_of(filtered)
  end

  page = page_of(ordered, start, limit).map { |record| record.text }
  cursor_body = Wire.encode_cursor(previous_cursor(start, limit), next_cursor(start, limit, ordered.size))
  json(conn, 200, "{\"data\":[#{page.join(",")}],\"cursor\":#{cursor_body}}")
end

def list_models(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_first(sessions, conn)
  models = Catalog.models(Sessions.providers(sessions).providers)
  ok(json(conn, 200, Wire.encode_model_list(directory, models)))
end

def default_model(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_first(sessions, conn)
  case Catalog.default_model(Sessions.providers(sessions))
    some(model) -> ok(json(conn, 200, Wire.encode_location_response(directory, Wire.encode_model(model))))
    none -> ok(json(conn, 200, "{\"location\":{\"directory\":#{Wire.quoted(directory)}}}"))
  end
end

def list_providers(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_first(sessions, conn)
  providers = Catalog.providers(Sessions.providers(sessions))
  ok(json(conn, 200, Wire.encode_provider_list(directory, providers)))
end

def get_provider(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  id = try Bond.param(conn, "providerID")
  for provider in Catalog.providers(Sessions.providers(sessions))
    if provider.id == id
      directory = directory_or_first(sessions, conn)
      return ok(json(conn, 200, Wire.encode_location_response(directory, Wire.encode_provider(provider))))
    end
  end

  message = "no such provider: #{id}"
  body = "{\"_tag\":\"ProviderNotFoundError\",\"providerID\":#{Wire.quoted(id)},\"message\":#{Wire.quoted(message)}}"
  ok(json(conn, 404, body))
end

def list_agents(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_first(sessions, conn)
  ok(json(conn, 200, Wire.encode_agent_list(directory, [Catalog.agent()])))
end

def get_agent(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  id = try Bond.param(conn, "agentID")
  case Catalog.agent_by_id(id)
    some(agent) ->
      directory = directory_or_first(sessions, conn)
      ok(json(conn, 200, Wire.encode_location_response(directory, Wire.encode_agent(agent))))

    none ->
      message = "no such agent: #{id}"
      body = "{\"_tag\":\"AgentNotFoundError\",\"agentID\":#{Wire.quoted(id)},\"message\":#{Wire.quoted(message)}}"
      ok(json(conn, 404, body))
  end
end

def get_location(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_first(sessions, conn)
  ok(json(conn, 200, Wire.encode_location(Catalog.location(directory))))
end

def list_projects(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case Sessions.list(sessions)
    ok(summaries) ->
      directories: List[String] = []
      requested = directory_of(conn)
      if not requested.empty?
        directories = directories.push(requested)
      end

      for summary in summaries
        directories = directories.push(summary.cwd)
      end

      ok(json(conn, 200, Wire.encode_project_list(Catalog.projects(directories))))

    error(e) -> ok(json(conn, 500, Wire.encode_error("UnknownError", e.message)))
  end
end

def get_config(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  ok(json(conn, 200, Wire.encode_config_entries(Catalog.config_entries())))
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
  return false if not Auth.api_path?(conn)
  return false if Auth.header(conn, "origin").empty?

  not Auth.header(conn, "access-control-request-method").empty?
end

def json(conn: Bond.Conn, status: Int, text: String) -> Bond.Conn
  Bond.header(Bond.text(conn, status, text), "content-type", "application/json")
end

def session_not_found(conn: Bond.Conn, oc_id: String, message: String) -> Bond.Conn
  body = "{\"_tag\":\"SessionNotFoundError\",\"sessionID\":#{Wire.quoted(oc_id)},\"message\":#{Wire.quoted(message)}}"
  json(conn, 404, body)
end

def invalid_cursor(conn: Bond.Conn) -> Bond.Conn
  json(conn, 400, Wire.encode_error("InvalidCursorError", "the cursor is not valid"))
end

def invalid_request(conn: Bond.Conn, message: String, field: String) -> Bond.Conn
  body = "{\"_tag\":\"InvalidRequestError\",\"message\":#{Wire.quoted(message)},\"field\":#{Wire.quoted(field)}}"
  json(conn, 400, body)
end

def query_text(conn: Bond.Conn, name: String) -> String
  case Bond.query_all(conn, name)
    ok(values) ->
      for value in values
        return value if not value.empty?
      end

      ""

    error(_) -> ""
  end
end

## The directory a read is about: the `location[directory]` query, else the `x-opencode-directory` header
## (percent-encoded by clients), else none.
def directory_of(conn: Bond.Conn) -> String
  from_query = query_text(conn, "location[directory]")
  return from_query if not from_query.empty?

  header_text = Auth.header(conn, "x-opencode-directory")
  return "" if header_text.empty?

  case URI.decode_uri_component(header_text)
    ok(decoded) -> decoded
    error(_) -> header_text
  end
end

def directory_or_first(sessions: Sessions.Sessions, conn: Bond.Conn) -> String
  directory = directory_of(conn)
  return directory if not directory.empty?

  first_cwd(sessions)
end

def first_cwd(sessions: Sessions.Sessions) -> String
  case Sessions.list(sessions)
    ok(summaries) ->
      for summary in summaries
        return summary.cwd
      end

      ""

    error(_) -> ""
  end
end

def updated_s_of(sessions: Sessions.Sessions, finn_id: String) -> Int
  case Sessions.list(sessions)
    ok(summaries) ->
      for summary in summaries
        return summary.updated_s if summary.id == finn_id
      end

      0

    error(_) -> 0
  end
end

def offset_of(text: String) -> Result[Int]
  case text.to_i
    ok(parsed) if parsed >= 0 -> ok(parsed)
    _ -> error("the cursor is not valid")
  end
end

def previous_cursor(start: Int, limit: Int) -> Optional[String]
  return none if start == 0

  before = start - limit
  if before < 0
    before = 0
  end

  some("#{before}")
end

def next_cursor(start: Int, limit: Int, size: Int) -> Optional[String]
  return none if start + limit >= size

  some("#{start + limit}")
end

def page_of[T](items: List[T], start: Int, limit: Int) -> List[T]
  page: List[T] = []
  index = start
  while index < items.size and page.size < limit
    page = page.push(items[index])
    index = index + 1
  end

  page
end

def reverse_of[T](items: List[T]) -> List[T]
  reversed: List[T] = []
  index = items.size - 1
  while index >= 0
    reversed = reversed.push(items[index])
    index = index - 1
  end

  reversed
end

def filter_records(records: List[Translate.EncodedMessage], kind: String) -> List[Translate.EncodedMessage]
  return records if kind.empty?

  filtered: List[Translate.EncodedMessage] = []
  for record in records
    if record.kind == kind
      filtered = filtered.push(record)
    end
  end

  filtered
end
