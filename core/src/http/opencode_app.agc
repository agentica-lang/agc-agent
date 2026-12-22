## The OpenCode-compatible app: a second Bond app, on its own listener, answering `GET /api/info` and the
## phase 2 reads behind Basic auth and CORS, and OpenCode-shaped errors for the rest until later phases.
## The writes chatting needs (`opencode_writes`) are routes of it too, behind the same password and the write
## checks of `guard`.
## The `/v1` app in `server` is untouched: this one shares nothing but the process.

import URI from "std/uri"
import HTTP from "std/http"
import Bond from "pkg/bond/bond"
import Protocol from "pkg/protocol/protocol"
import Cli from "../config/cli"
import EventTypes from "opencode_event_types"
import Events from "opencode_events"
import Hub from "opencode_hub"
import Form from "opencode_form"
import Permission from "opencode_permission"
import Config from "../config/config"
import Sessions from "../session/session"
import Auth from "opencode_auth"
import Catalog from "opencode_catalog"
import Fs from "opencode_fs"
import Translate from "opencode_sessions"
import Types from "opencode_types"
import Wire from "opencode_wire"
import Writes from "opencode_writes"

MACHINE_READ = "/api/experimental/machine/file/read"
FS_READ = "/api/fs/read/"
CHALLENGE = "Basic realm=\"Secure Area\""
UNAUTHORIZED_MESSAGE = "Authentication required"
## How long a read of a running turn waits for the frames of its view to reach the sockets (see `Hub.flushed`).
FLUSH_MS = 50
## The bytes of a page of shell output when the request names no limit.
SHELL_PAGE = 65_536
JOB_KINDS = ["shell", "subagent", "image", "video", "codemode"]
JOB_STATUSES = ["running", "completed", "error", "cancelled"]
MESSAGE_TYPES = [
  "agent-switched",
  "model-switched",
  "location-switched",
  "user",
  "synthetic",
  "system",
  "skill",
  "shell",
  "assistant",
  "compaction",
  "idle",
]

struct Ticket
  requested: String
  real: String
  expires: Int
end

## The routes: cross-site refusal, preflight and the password in `guard` (before), the CORS headers on
## every answer in `cors_headers` (after, which also runs for halted and 404 answers), then `/api/info`
## and, when sessions are given, the phase 2 reads.
def app(
  password: String,
  cors: List[String],
  tmp: String,
  sessions: Optional[Sessions.Sessions] = none,
  draining: Optional[Fn[Bool]] = none,
  hub: Optional[Hub.Hub] = none,
  ticket_ms: Int = 300_000,
) -> Bond.App
  built = Bond.app()
  built = built |> Bond.before(->(conn) { ok(guard(password, cors, draining, conn)) })
  built = built |> Bond.after(->(conn) { answer_405_as_404(conn) })
  built = built |> Bond.after(->(conn) { ok(cors_headers(cors, conn)) })
  built = built |> Bond.get("/api/info", ->(conn) { ok(info(conn, tmp)) })
  case sessions
    some(real) ->
      claims: ATS[String, String] = ATS.new()
      incarnations: ATS[String, Int] = ATS.new()
      tickets: ATS[String, Ticket] = ATS.new()
      built = built
        |> Bond.post("/api/experimental/machine/file/ticket", ->(conn) { ticket(real, tickets, ticket_ms, conn) })

      built = built |> Bond.get(MACHINE_READ, ->(conn) { machine_read(real, tickets, conn) })
      built = with_writes(with_reads(built, real, hub), real, claims, incarnations)
    none -> nil
  end

  case hub
    some(events) -> built = built |> Bond.get("/api/event", ->(conn) { event_stream(events, conn) })
    none -> nil
  end

  built |> Bond.not_found(->(conn) { read_image_or_no_route(sessions, conn) })
end

## `GET /api/fs/read/PATH`, here because a route of Bond has a fixed number of segments.
def read_image_or_no_route(sessions: Optional[Sessions.Sessions], conn: Bond.Conn) -> Result[Bond.Conn]
  case sessions
    some(real) if ["GET", "HEAD"].include?(conn.method) and conn.path.start_with?(FS_READ) -> read_image(real, conn)
    _ -> ok(no_route(conn))
  end
end

def read_image(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  named = conn.path.slice(FS_READ.length, conn.path.length - FS_READ.length)
  # Bond leaves the escapes of `/`, `%` and `:` in the path.
  path = URI.decode_uri_component(named).unwrap_or(named)
  lost = json(conn, 404, Wire.encode_file_not_found(path, "File not found: #{path}"))
  case Fs.image(sessions, directory_or_cwd(conn), path)
    ok(some(image)) ->
      case Bond.send_file(conn, image.path, some(""))
        ok(sent) ->
          typed = Bond.header(sent, "content-type", image.media_type)
          ok(Bond.header(typed, "content-security-policy", "default-src 'none'; sandbox"))

        error(_) -> ok(lost)
      end

    ok(none) -> ok(lost)
    error(_) -> ok(unknown_error(conn))
  end
end

## `GET /api/event`: the stream of the hub, which starts with `server.connected`. The password and the origin were
## checked before this runs, so nothing is made for a request that is refused; the query is too, before a place is
## taken. A `HEAD` gets the headers of the stream and no stream (OpenCode answers it so), and a `types` value that is
## not an event type of OpenCode 2.5.1, or a query that does not decode, is its `400`.
def event_stream(hub: Hub.Hub, conn: Bond.Conn) -> Result[Bond.Conn]
  types = Bond.query_all(conn, "types")
  return ok(json(conn, 400, Wire.encode_query_error("the query string is not valid"))) if not types.ok?

  case EventTypes.unknown(types.unwrap!)
    some(name) -> return ok(json(conn, 400, EventTypes.refusal(name)))
    none -> nil
  end

  if conn.method == "HEAD"
    return ok(stream_headers(Bond.header(Bond.text(conn, 200, ""), "content-type", "text/event-stream")))
  end

  case Hub.open(hub, types.unwrap!)
    ok(out) -> ok(stream_headers(Bond.sse(conn, out)))
    error(e) -> ok(json(conn, 503, Wire.encode_error("ServiceUnavailableError", e.message)))
  end
end

def stream_headers(conn: Bond.Conn) -> Bond.Conn
  headed = Bond.header(conn, "cache-control", "no-cache, no-transform")
  headed = Bond.header(headed, "x-accel-buffering", "no")
  Bond.header(headed, "x-content-type-options", "nosniff")
end

## The phase 2 reads over Finn's sessions: the session list, active, one and its messages (one by id, and the
## inbox), the model, provider, agent, location, project and config reads, and the folder reads (`fs/list`, `fs/find`).
def with_reads(app: Bond.App, sessions: Sessions.Sessions, hub: Optional[Hub.Hub]) -> Bond.App
  app
    |> Bond.get("/api/session", ->(conn) { list_sessions(sessions, conn) })
    |> Bond.get("/api/session/active", ->(conn) { active_sessions(sessions, conn) })
    |> Bond.get("/api/session/:sessionID", ->(conn) { get_session(sessions, conn) })
    |> Bond.get("/api/session/:sessionID/message", ->(conn) { list_messages(sessions, hub, conn) })
    |> Bond.get("/api/session/:sessionID/message/:messageID", ->(conn) { get_message(sessions, hub, conn) })
    |> Bond.get("/api/session/:sessionID/inbox", ->(conn) { list_inbox(sessions, hub, conn) })
    |> Bond.get("/api/session/:sessionID/permission", ->(conn) { list_permissions(sessions, conn) })
    |> Bond.get("/api/session/:sessionID/permission/:requestID", ->(conn) { list_permissions(sessions, conn) })
    |> Bond.get("/api/permission/request", ->(conn) { list_permission_requests(sessions, conn) })
    |> Bond.get("/api/form", ->(conn) { list_forms(sessions, conn) })
    |> Bond.get("/api/model", ->(conn) { list_models(sessions, conn) })
    |> Bond.get("/api/model/default", ->(conn) { default_model(sessions, conn) })
    |> Bond.get("/api/provider", ->(conn) { list_providers(sessions, conn) })
    |> Bond.get("/api/provider/:providerID", ->(conn) { get_provider(sessions, conn) })
    |> Bond.get("/api/agent", ->(conn) { list_agents(sessions, conn) })
    |> Bond.get("/api/agent/:agentID", ->(conn) { get_agent(sessions, conn) })
    |> Bond.get("/api/location", ->(conn) { get_location(sessions, conn) })
    |> Bond.get("/api/project", ->(conn) { list_projects(sessions, conn) })
    |> Bond.get("/api/config", ->(conn) { get_config(sessions, conn) })
    |> Bond.get("/api/experimental/machine/file/list", ->(conn) { machine_list(sessions, conn) })
    |> Bond.get("/api/experimental/media/:hash", ->(conn) { media(sessions, conn) })
    |> Bond.get("/api/fs/list", ->(conn) { list_folder(sessions, conn) })
    |> Bond.get("/api/fs/find", ->(conn) { find_entries(sessions, conn) })
    |> Bond.get("/api/session/:sessionID/context", ->(conn) { session_context(sessions, hub, conn) })
    |> Bond.get("/api/session/:sessionID/form", ->(conn) { session_forms(sessions, conn) })
    |> Bond.get("/api/session/:sessionID/form/:formID", ->(conn) { get_form(sessions, conn) })
    |> Bond.get("/api/command", ->(conn) { list_commands(sessions, conn) })
    |> Bond.get("/api/skill", ->(conn) { list_skills(sessions, conn) })
    |> Bond.get("/api/mcp", ->(conn) { list_mcp(sessions, conn) })
    |> Bond.get("/api/experimental/usage/limits", ->(conn) { usage_limits(conn) })
    |> Bond.get("/api/experimental/session/:sessionID/context/usage", ->(conn) { context_usage(sessions, hub, conn) })
    |> Bond.get("/api/experimental/session/:sessionID/context/raw", ->(conn) { context_raw(sessions, hub, conn) })
    |> Bond.get("/api/experimental/push", ->(conn) { push_info(conn) })
    |> Bond.get("/api/experimental/job", ->(conn) { with_query_read(conn, -> { job_list(sessions, conn) }) })
    |> Bond.get("/api/shell", ->(conn) { with_query_read(conn, -> { shell_list(sessions, conn) }) })
    |> Bond.get("/api/shell/:id", ->(conn) { with_shell_id(conn, -> { get_shell(sessions, conn) }) })
    |> Bond.get("/api/shell/:id/output", ->(conn) { with_shell_id(conn, -> { shell_output(sessions, conn) }) })
end

## The writes of a chat: create, prompt, interrupt, compact, rename, delete, the agent and model switches, and the
## calls the app makes around a turn that Finn has nothing to do for (`view`, `background`, an inbox cancel).
def with_writes(
  app: Bond.App,
  sessions: Sessions.Sessions,
  claims: ATS[String, String],
  incarnations: ATS[String, Int],
) -> Bond.App
  one = "/api/session/:sessionID"
  app
    |> Bond.post("/api/session", ->(conn) { create_session(sessions, conn) })
    |> Bond.post("#{one}/prompt", ->(conn) { prompt_session(sessions, claims, conn) })
    |> Bond.post("#{one}/interrupt", ->(conn) { interrupt_session(sessions, conn) })
    |> Bond.post("#{one}/compact", ->(conn) { compact_session(sessions, claims, incarnations, conn) })
    |> Bond.patch(one, ->(conn) { update_session(sessions, conn) })
    |> Bond.delete(one, ->(conn) { delete_session(sessions, claims, conn) })
    |> Bond.post("#{one}/agent", ->(conn) { switch_agent(sessions, conn) })
    |> Bond.post("#{one}/model", ->(conn) { switch_model(sessions, conn) })
    |> Bond.post("#{one}/permission/:requestID/reply", ->(conn) { reply_permission(sessions, conn) })
    |> Bond.post("#{one}/form/:formID/reply", ->(conn) { reply_form(sessions, conn) })
    |> Bond.delete("#{one}/form/:formID", ->(conn) { cancel_form(sessions, conn) })
    |> Bond.post("#{one}/view", ->(conn) { settle_session(sessions, conn) })
    |> Bond.post("#{one}/background", ->(conn) { settle_session(sessions, conn) })
    |> Bond.delete("#{one}/inbox/:inboxID", ->(conn) { settle_session(sessions, conn) })
    |> Bond.delete("/api/shell/:id", ->(conn) { with_shell_id(conn, -> { remove_shell(sessions, conn) }) })
    |> Bond.post("/api/experimental/job/:id/cancel", ->(conn) { cancel_job(sessions, conn) })
    |> Bond.post("/api/rpc/:rpcID/:method", ->(conn) { rpc_call(conn) })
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
  # No limit cap here: unlike messages, the sessions query has none upstream, and the page is bounded by the list.
  limit = 50
  limit_text = query_text(conn, "limit")
  if not limit_text.empty?
    case limit_text.to_i
      ok(parsed) if parsed > 0 -> limit = parsed
      _ -> return ok(invalid_request(conn, "limit must be a positive number", "limit"))
    end
  end

  state = Types.SessionCursor(
    order: "desc",
    start: 0,
    directory: directory_of(conn),
    project: query_text(conn, "project"),
    search: query_text(conn, "search"),
    archived: query_text(conn, "archived"),
    parent: query_text(conn, "parentID"),
  )

  state = with_query(
    state,
    conn,
    "directory",
    ->(s: Types.SessionCursor, v: String) { s.with(directory: canonical_directory(v)) },
  )

  state = with_query(state, conn, "order", ->(s: Types.SessionCursor, v: String) { s.with(order: v) })

  cursor = query_text(conn, "cursor")
  if not cursor.empty?
    case decode_session_cursor(cursor)
      ok(decoded) -> state = decoded
      error(_) -> return ok(invalid_cursor(conn))
    end
  end

  if state.order != "asc" and state.order != "desc"
    return ok(invalid_request(conn, "order must be asc or desc", "order"))
  end

  if not ["", "true", "false"].include?(state.archived)
    return ok(invalid_request(conn, "archived must be true or false", "archived"))
  end

  case Sessions.list(sessions, true)
    ok(listed) ->
      index = Sessions.by_id(listed)
      ordered = ordered_summaries(with_folder(listed), state, index)
      return ok(invalid_cursor(conn)) if state.start > 0 and state.start >= ordered.size

      page = page_of(ordered, state.start, limit).map { |summary|
        Translate.session_info(
          summary,
          resolved_model_id(sessions, summary.model, summary.provider.unwrap_or(""), summary.api),
          Sessions.root_folder(index, summary.parent, summary.cwd),
        )
      }

      previous = cursor_at(state, previous_start(state.start, limit), &session_moved, &encode_session_cursor)
      next = cursor_at(state, next_start(state.start, limit, ordered.size), &session_moved, &encode_session_cursor)
      ok(json(conn, 200, Wire.encode_session_list(page, previous, next)))

    error(_) -> ok(unknown_error(conn))
  end
end

## The sessions whose folder exists now, each distinct folder checked once; the app cannot open the others. They come
## back with their folder, and nothing is deleted.
def with_folder(summaries: List[Protocol.SessionSummary]) -> List[Protocol.SessionSummary]
  folders = Set.new(summaries.map { |summary| summary.cwd }).to_a
  present = Set.new(folders.select { |folder| Path.real(folder).ok? })
  summaries.select { |summary| present.include?(summary.cwd) }
end

def ordered_summaries(
  summaries: List[Protocol.SessionSummary],
  state: Types.SessionCursor,
  index: Map[String, Protocol.SessionSummary],
) -> List[Protocol.SessionSummary]
  filtered = filter_summaries(summaries, state, index)
  return reverse_of(filtered) if state.order == "asc"

  filtered
end

def filter_summaries(
  summaries: List[Protocol.SessionSummary],
  state: Types.SessionCursor,
  index: Map[String, Protocol.SessionSummary],
) -> List[Protocol.SessionSummary]
  search = state.search.downcase
  filtered: List[Protocol.SessionSummary] = []
  for summary in summaries
    parent = summary.parent.map { |id| Translate.session_id(id) }.unwrap_or("null")
    next if not state.parent.empty? and parent != state.parent
    next if not directory_matches(summary, index, state.directory, state.project)
    next if not search_matches(summary, search) or not archive_matches(summary, state.archived)

    filtered = filtered.push(summary)
  end

  filtered
end

def directory_matches(
  summary: Protocol.SessionSummary,
  index: Map[String, Protocol.SessionSummary],
  directory: String,
  project: String,
) -> Bool
  return true if directory.empty? and project.empty?

  root = Sessions.root_folder(index, summary.parent, summary.cwd)
  return false if not directory.empty? and summary.cwd != directory and root != directory

  project.empty? or Translate.project_id(root) == project or Translate.project_id(summary.cwd) == project
end

def search_matches(summary: Protocol.SessionSummary, search: String) -> Bool
  search.empty? or summary.title.downcase.include?(search)
end

def archive_matches(summary: Protocol.SessionSummary, archived: String) -> Bool
  archived.empty? or summary.archived_ms.some? == (archived == "true")
end

def active_sessions(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case running_in_location(sessions, conn)
    ok(ids) ->
      entries = ids.map { |id| "#{Wire.quoted(Translate.session_id(id))}:{\"type\":\"running\"}" }
      ok(json(conn, 200, "{\"data\":{#{entries.join(",")}}}"))

    error(_) -> ok(unknown_error(conn))
  end
end

## The running ids in the location a read names; an unscoped read is global, as the phase 0 captures are.
def running_in_location(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[List[String]]
  ids = try Sessions.running_ids(sessions)
  named = directory_of(conn)
  return ok(ids) if ids.empty? or named.empty?

  index = try Sessions.summaries_by_id(sessions)
  kept: List[String] = []
  for id in ids
    for summary in option_list(index.get(id))
      if directory_matches(summary, index, named, "")
        kept = kept.push(id)
      end
    end
  end

  ok(kept)
end

## Whether a session of `directory` is in the location a read names; unscoped reads are global.
def in_named_location(conn: Bond.Conn, directory: String) -> Bool
  named = directory_of(conn)
  named.empty? or directory == named
end

## The block over the session `sessionID` names, in its named location: the not-found and snapshot-error answers
## are `session_not_found` and `session_error`, as the session reads of this app have always answered.
def with_session(
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  act: Fn[String, Protocol.Session, Result[Bond.Conn]],
) -> Result[Bond.Conn]
  with_named_session(sessions, conn, try Bond.param(conn, "sessionID")) do |id, snapshot, _project|
    act.call(id, snapshot)
  end
end

## `with_session` over a session id the handler already read (because another parameter comes first).
def with_named_session(
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  oc_id: String,
  act: Fn[String, Protocol.Session, String, Result[Bond.Conn]],
) -> Result[Bond.Conn]
  case Sessions.snapshot(sessions, Translate.finn_session_id(oc_id))
    ok(snapshot) ->
      case project_folder(sessions, snapshot)
        ok(project) ->
          if not in_named_location(conn, snapshot.cwd) and not in_named_location(conn, project)
            return ok(session_not_found(conn, oc_id))
          end

          act.call(oc_id, snapshot, project)

        error(e) -> ok(session_error(conn, oc_id, e))
      end

    error(e) -> ok(session_error(conn, oc_id, e))
  end
end

def get_session(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  with_named_session(sessions, conn, try Bond.param(conn, "sessionID")) do |_oc_id, snapshot, project|
    ok(json(conn, 200, session_data(sessions, snapshot, project)))
  end
end

def project_folder(sessions: Sessions.Sessions, snapshot: Protocol.Session) -> Result[String]
  return ok(snapshot.cwd) if snapshot.parent.none?

  ok(Sessions.root_folder(try Sessions.summaries_by_id(sessions), snapshot.parent, snapshot.cwd))
end

def session_data(sessions: Sessions.Sessions, snapshot: Protocol.Session, project: String) -> String
  info = Translate.snapshot_info(
    snapshot,
    project,
    updated_s_of(sessions, snapshot.id),
    Sessions.created_ms(sessions, snapshot.id),
    resolved_model_id(sessions, snapshot.model, snapshot.provider, snapshot.api),
  )

  "{\"data\":#{Wire.encode_session_info(info)}}"
end

def list_messages(sessions: Sessions.Sessions, hub: Optional[Hub.Hub], conn: Bond.Conn) -> Result[Bond.Conn]
  with_session(sessions, conn) do |_oc_id, snapshot| ok(messages_answer(sessions, hub, conn, snapshot)) end
end

def get_message(sessions: Sessions.Sessions, hub: Optional[Hub.Hub], conn: Bond.Conn) -> Result[Bond.Conn]
  oc_id = try Bond.param(conn, "sessionID")
  message_id = try Bond.param(conn, "messageID")
  with_named_session(sessions, conn, oc_id) do |_oc_id, snapshot, _project|
    groups = groups_with_turn(sessions, hub, snapshot)
    found = groups.select { |group| Translate.id_of(group, snapshot.id) == message_id }
    return ok(json(conn, 404, Wire.encode_message_not_found(oc_id, message_id))) if found.empty?

    ok(json(conn, 200, "{\"data\":#{encoded_groups(sessions, snapshot, found)[0]}}"))
  end
end

## Finn keeps a message sent during a turn in the session's own state until the turn reads it, and no snapshot lists
## it: the inbox is what the event hub has told the app waits (`session.inbox.enqueued` and not yet delivered or
## cancelled), so it is empty for a message that the hub did not see.
def list_inbox(sessions: Sessions.Sessions, hub: Optional[Hub.Hub], conn: Bond.Conn) -> Result[Bond.Conn]
  with_session(sessions, conn) do |oc_id, snapshot|
    created = updated_s_of(sessions, snapshot.id) * 1000
    items = in_flight(hub, snapshot.id).map { |track| Events.waiting_texts(track) }.unwrap_or([])
    body = items.map { |item| Wire.encode_inbox_item(item[0], oc_id, item[1], created) }.join(",")
    ok(json(conn, 200, "{\"data\":[#{body}]}"))
  end
end

## The approvals that wait in the session, a child's included: from the session itself, so the list is right after a
## reconnect or a restart of the app, as the stream only tells the ones that come.
def list_permissions(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  with_session(sessions, conn) do |oc_id, snapshot| permission_answer(conn, oc_id, snapshot) end
end

## The approvals of the session with the `requestID` the query names, or all of them without one.
def permission_answer(conn: Bond.Conn, oc_id: String, snapshot: Protocol.Session) -> Result[Bond.Conn]
  case Bond.param(conn, "requestID")
    error(_) -> ok(json(conn, 200, Permission.encode_list(oc_id, snapshot.pending_approvals)))
    ok(id) ->
      case snapshot.pending_approvals.find { |request| Permission.request_id(request) == id }
        ok(found) -> ok(json(conn, 200, "{\"data\":#{Permission.encode_request(oc_id, found)}}"))
        error(_) -> ok(permission_missing(conn, id, "Permission not found"))
      end
  end
end

## The approvals that wait in the sessions of the location, as the app's list of the location.
def list_permission_requests(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  waiting_here(sessions, conn) do |oc_id, one|
    one.requests.map { |request| Permission.encode_request(oc_id, request) }
  end
end

## The questions that wait in the sessions of the location, as forms.
def list_forms(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  waiting_here(sessions, conn) do |oc_id, one|
    one.questions.map { |asked| Form.encode_form(oc_id, one.session, asked) }
  end
end

## What `encode` makes of each session of the location (its id for the app comes first) where something waits.
def waiting_here(
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  encode: Fn[String, Sessions.Waiting, List[String]],
) -> Result[Bond.Conn]
  case Sessions.waiting(sessions)
    ok(found) ->
      here = found.select { |one| in_named_location(conn, one.folder) }
      items = here.flat_map { |one| encode.call(Translate.session_id(one.session), one) }
      ok(json(conn, 200, Wire.encode_location_response(directory_or_cwd(conn), "[#{items.join(",")}]")))

    error(_) -> ok(unknown_error(conn))
  end
end

def session_forms(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  with_session(sessions, conn) do |oc_id, snapshot|
    forms = snapshot.pending_questions.map { |asked| Form.encode_form(oc_id, snapshot.id, asked) }
    ok(json(conn, 200, "{\"data\":[#{forms.join(",")}]}"))
  end
end

def get_form(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  form = try Bond.param(conn, "formID")
  with_session(sessions, conn) do |oc_id, snapshot| form_answer(conn, oc_id, snapshot, form) end
end

def form_answer(conn: Bond.Conn, oc_id: String, snapshot: Protocol.Session, form: String) -> Result[Bond.Conn]
  case Form.waiting(snapshot, form)
    some(asked) -> ok(json(conn, 200, "{\"data\":#{Form.encode_detail(oc_id, snapshot.id, asked)}}"))
    none -> ok(form_error(conn, 404, "FormNotFoundError", form, "Form not found: #{form}"))
  end
end

## The compaction facts of a session, from its records: the display history is never folded, so a snapshot
## alone cannot say whether one happened. A failure to read them is told, never silently taken as none.
def facts_of(sessions: Sessions.Sessions, snapshot: Protocol.Session) -> Result[Sessions.ContextFacts]
  Sessions.context_facts(sessions, snapshot.id)
end

## The public groups from the last compaction on, at turn granularity, live turn included.
def context_groups_of(
  sessions: Sessions.Sessions,
  hub: Optional[Hub.Hub],
  snapshot: Protocol.Session,
) -> Result[List[Translate.MessageGroup]]
  ok(
    Translate.context_groups(groups_with_turn(sessions, hub, snapshot), (try facts_of(sessions, snapshot)).drop_turns),
  )
end

## The messages the model would read next: the public messages after the last compaction (the whole
## history when there is none), encoded as `list_messages` encodes them, with no paging.
def session_context(sessions: Sessions.Sessions, hub: Optional[Hub.Hub], conn: Bond.Conn) -> Result[Bond.Conn]
  with_session(sessions, conn) do |_oc_id, snapshot|
    groups = try context_groups_of(sessions, hub, snapshot)
    encoded = encoded_groups(sessions, snapshot, groups)
    ok(json(conn, 200, "{\"data\":[#{encoded.join(",")}]}"))
  end
end

## `GET /api/experimental/session/:sessionID/context/usage`: what Finn can say of the context without inventing
## tokens, with the reference's own separations: the window's `measured` is the last model call's prompt (0
## when none was measured) and `estimatedTotal` is the estimate over the real text of the context messages
## (characters over four, rounded); the limit is the measured window, else the real catalog window of the
## session's resolved model, else 0; outputs exclude reasoning (`call_answer` when the call split it); the
## cache session sums and misses are over every counted call after the last compaction (in the same facts
## read); only the steps series is the one retained call (see `steps_of`); the prompt parts
## and buckets are not mounted, so the source is `estimated`; the one step is that last call.
def context_usage(sessions: Sessions.Sessions, hub: Optional[Hub.Hub], conn: Bond.Conn) -> Result[Bond.Conn]
  with_session(sessions, conn) do |_oc_id, snapshot|
    facts = try facts_of(sessions, snapshot)
    groups = Translate.context_groups(groups_with_turn(sessions, hub, snapshot), facts.drop_turns)
    # The estimate is over the real text of the context groups (idle rows are not prompt messages).
    steps = steps_of(snapshot, facts.drop_turns, groups)
    estimated = 0
    for group in groups
      if group.kind != "idle"
        estimated = estimated + Translate.estimated_count(Translate.group_chars(group))
      end
    end

    # The measured prompt is the last call's, or 0 when Finn measured none; the estimate above stays the
    # estimated total either way (the reference separates the two the same way).
    measured = 0
    last_output = 0
    last_reasoning = 0
    for usage in option_list(snapshot.usage)
      measured = usage.context
      last_output = usage.call_answer.unwrap_or(usage.call_output.unwrap_or(0))
      last_reasoning = usage.call_reasoning.unwrap_or(0)
    end

    # Media counts the images of the context groups, not of the whole (unfolded) history.
    images = groups.flat_map { |group| group.items.flat_map { |item| item.images } }
    media_bytes = 0
    for image in images
      media_bytes = media_bytes + image.size
    end

    # Session cache sums and misses are over every counted call the branch records persist after the last
    # compaction (in the same facts read, by the reference rule: a miss is a call after the first whose
    # cache read is under half its prompt) — not over the one call the snapshot retains.
    session_input = facts.usage_input
    session_read = facts.usage_cache_read
    session_write = facts.usage_cache_write
    misses = facts.usage_misses

    last_step_input = 0
    last_step_read = 0
    last_step_write = 0
    for step in steps
      last_step_input = step.input
      last_step_read = step.cache_read
      last_step_write = step.cache_write
    end

    through_seq = through_seq_of(snapshot)

    info = Types.ContextUsageInfo(
      session_id: Translate.session_id(snapshot.id),
      through_seq: through_seq,
      compacted: facts.count > 0,
      compaction_count: facts.count,
      estimated_total: estimated,
      window_measured: measured,
      window_limit: window_limit(sessions, snapshot),
      window_last_output: last_output,
      window_last_reasoning: last_reasoning,
      window_model_id: resolved_model_id(sessions, snapshot.model, snapshot.provider, snapshot.api),
      window_provider_id: Translate.provider_of(snapshot.provider, snapshot.api),
      cache_last_input: last_step_input,
      cache_last_read: last_step_read,
      cache_last_write: last_step_write,
      cache_session_input: session_input,
      cache_session_read: session_read,
      cache_session_write: session_write,
      cache_misses: misses,
      media_count: images.size,
      media_bytes: media_bytes,
      steps: steps,
    )

    ok(json(conn, 200, "{\"data\":#{Wire.encode_context_usage(info)}}"))
  end
end

## The window that the config sets, else the measured one of the last call when it is known, else the real catalog window of the session's
## resolved model, else 0. Never a default: a limit Finn does not know is 0, not a guessed context size.
def window_limit(sessions: Sessions.Sessions, snapshot: Protocol.Session) -> Int
  provider = Translate.provider_of(snapshot.provider, snapshot.api)
  for window in option_list(Sessions.set_window(sessions, provider, snapshot.model))
    return window
  end

  for usage in option_list(snapshot.usage)
    return usage.window.unwrap! if usage.window.unwrap_or(0) > 0
  end

  for named in option_list(resolved_model_id(sessions, snapshot.model, snapshot.provider, snapshot.api))
    for window in option_list(Sessions.model_window(sessions, provider, named))
      return window
    end
  end

  0
end

## The one step Finn answers: the last model call of `snapshot.usage`, named by the last completed assistant
## message of the context, at the real history row of its last included item. The groups are derived from the
## history alone (never the live turn's, whose items are the stream's and whose rows are unknown), with the
## same compaction drop the context uses. A message of the history carries no per-call usage (and the `Usage`
## struct is not extended here), so this single retained call is the whole series; its output excludes
## reasoning when the call split it (`call_answer`), never the session sum `output`. Its label is a snip of
## that message's last text.
def steps_of(
  snapshot: Protocol.Session,
  drop_turns: Int,
  groups: List[Translate.MessageGroup],
) -> List[Types.ContextStep]
  completed = Translate.context_groups(Translate.groups_of(snapshot.history, 0), drop_turns)
  named: Optional[Translate.MessageGroup] = none
  for group in completed
    if group.kind == "assistant" and group.parts.none? and said?(group)
      named = some(group)
    end
  end

  # No completed assistant yet: the measured call belongs to the turn still running (its group is the live
  # one, named by its anchor), so name that instead of having no step at all.
  if named.none?
    for group in groups
      if group.kind == "assistant"
        named = some(group)
      end
    end
  end

  steps: List[Types.ContextStep] = []
  for usage in option_list(snapshot.usage)
    for group in option_list(named)
      # A live group has no history rows yet: its message takes the next row when it is persisted.
      seq = group.last_index
      if group.parts.some?
        seq = snapshot.history.size
      end

      steps = steps.push(
        Types.ContextStep(
          seq: seq,
          message_id: Translate.id_of(group, snapshot.id),
          prompt: usage.context,
          input: usage.input,
          output: usage.call_answer.unwrap_or(usage.call_output.unwrap_or(0)),
          reasoning: usage.call_reasoning.unwrap_or(0),
          cache_read: usage.cache_read,
          cache_write: usage.cache_write,
          delta: usage.context,
          label: step_label(group),
        ),
      )
    end
  end

  steps
end

## Whether a group holds a plain assistant text item (not thinking, a call or a stop).
def said?(group: Translate.MessageGroup) -> Bool
  group.items.any? { |item| text_item?(item) and not item.text.empty? }
end

def text_item?(item: Protocol.Message) -> Bool
  item.role == Protocol.Role.Assistant and not item.thinking and item.tool.none? and item.stop.none?
end

## A snip of a group's last text: its first line, cut at 40 characters.
def step_label(group: Translate.MessageGroup) -> String
  label = "last model call"
  for item in group.items
    if text_item?(item) and not item.text.empty?
      first = item.text.split("\n")[0]
      if first.length > 40
        first = first.slice(0, 40)
      end

      label = first
    end
  end

  label
end

## `GET /api/experimental/session/:sessionID/context/raw`: the context messages in wire order, one part each,
## located by their place in the context array (`messages[<position>]`, idle rows counted in the numbering
## as the context lists them and left out as parts), with chars and estimated tokens from the real text of
## the group's items (characters over four, rounded; offsets their running sum). The measured prompt is the
## last call's measured prompt, or 0 when none was measured — never the estimate, which the parts carry.
## Each part is titled by the id the app knows it by.
def context_raw(sessions: Sessions.Sessions, hub: Optional[Hub.Hub], conn: Bond.Conn) -> Result[Bond.Conn]
  with_session(sessions, conn) do |_oc_id, snapshot|
    groups = try context_groups_of(sessions, hub, snapshot)
    parts: List[Types.RawPart] = []
    offset = 0
    position = 0
    for group in groups
      at = position
      position = position + 1
      next if group.kind == "idle"

      role = "assistant"
      if group.kind == "user"
        role = "user"
      end

      chars = Translate.group_chars(group)
      tokens = Translate.estimated_count(chars)
      parts = parts.push(
        Types.RawPart(
          index: parts.size,
          wire: "messages[#{at}]",
          role: role,
          title: Translate.id_of(group, snapshot.id),
          chars: chars,
          tokens: tokens,
          offset_tokens: offset,
        ),
      )

      offset = offset + tokens
    end

    measured = 0
    for usage in option_list(snapshot.usage)
      measured = usage.context
    end

    through_seq = through_seq_of(snapshot)

    info = Types.RawInfo(
      session_id: Translate.session_id(snapshot.id),
      through_seq: through_seq,
      measured_prompt: measured,
      parts: parts,
      model_id: resolved_model_id(sessions, snapshot.model, snapshot.provider, snapshot.api),
      provider_id: Translate.provider_of(snapshot.provider, snapshot.api),
    )

    ok(json(conn, 200, "{\"data\":#{Wire.encode_raw_info(info)}}"))
  end
end

## The slash commands a session in the location may run, through `Sessions` (which owns `ext`, as with the
## skills): the user's and a trusted project's that load, by name and description.
def list_commands(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_cwd(conn)
  items = Sessions.commands_of(sessions, directory).map do |command|
    description: Optional[String] = none
    if not command.description.empty?
      description = some(command.description)
    end

    Wire.encode_command(Types.CommandInfo(name: command.name, description: description))
  end

  ok(json(conn, 200, Wire.encode_location_response(directory, "[#{items.join(",")}]")))
end

## There is no login in an OpenCode Console: the usage limits are null, as the schema answers when signed out.
def usage_limits(conn: Bond.Conn) -> Result[Bond.Conn]
  ok(json(conn, 200, Wire.encode_location_response(directory_or_cwd(conn), "null")))
end

## The skills discovered in the location, through `Sessions` (which owns `ext`; `http` does not import it):
## a skill's id and name are its Finn name.
def list_skills(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_cwd(conn)
  items = Sessions.skills_of(sessions, directory).map do |skill|
    Wire.encode_skill(
      Types.SkillInfo(
        id: skill.name,
        name: skill.name,
        path: skill.path,
        content: skill.content,
        description: some(skill.description),
        autoinvoke: some(skill.autoinvoke),
      ),
    )
  end

  ok(json(conn, 200, Wire.encode_location_response(directory, "[#{items.join(",")}]")))
end

## The MCP servers of the location, through `Sessions.mcp`: their names and states, as the app reads them.
def list_mcp(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_cwd(conn)
  case Sessions.mcp(sessions, directory)
    ok(status) ->
      items = status.servers.map { |server| Wire.encode_mcp_server(mcp_server_of(server)) }
      ok(json(conn, 200, Wire.encode_location_response(directory, "[#{items.join(",")}]")))

    error(_) -> ok(unknown_error(conn))
  end
end

## A Finn MCP state as the app reads it: `connecting` has not connected yet, so it is `pending`; a failed
## server carries the error Finn knows.
def mcp_server_of(server: Protocol.McpServer) -> Types.McpServerInfo
  case server.state
    "connected" -> Types.McpServerInfo(name: server.name, status: "connected")
    "failed" -> Types.McpServerInfo(name: server.name, status: "failed", error: some(server.error))
    _ -> Types.McpServerInfo(name: server.name, status: "pending")
  end
end

## No phone is registered with Finn and push delivery is not served: no device is listed and nothing is paused.
## Registering a device (and delivering) stays with the later work; faking a registration would lose its notices.
def push_info(conn: Bond.Conn) -> Result[Bond.Conn]
  ok(json(conn, 200, "{\"data\":{\"settings\":{\"paused\":false},\"devices\":[],\"sessions\":{}}}"))
end

## The plugin RPC the app calls for a session goal. Finn has no goals and no plugin RPC registry: `get` answers
## the explicit absence (null) instead of a 404 the app keeps retrying, and any other rpcID or method is an
## `RpcError` (404 here, so the app stops asking for what will never be there). A body that is not the goal
## input (a JSON object with an `input` object naming a `sessionID`) is `rpc.invalid_input` at the reference's
## 400 (`RpcError` in `errors.ts`); the rpcID and method are settled first, as the reference dispatch does.
def rpc_call(conn: Bond.Conn) -> Result[Bond.Conn]
  rpc_id = try Bond.param(conn, "rpcID")
  method = try Bond.param(conn, "method")
  if rpc_id == "opencode.goal"
    if method == "get"
      if not goal_input?(text_of_body(conn))
        return ok(json(conn, 400, Wire.encode_rpc_error("rpc.invalid_input", "Invalid RPC input")))
      end

      return ok(json(conn, 200, "{\"output\":null}"))
    end

    message = "Unknown RPC method: #{rpc_id}.#{method}"
    return ok(json(conn, 404, Wire.encode_rpc_error("rpc.method_not_found", message)))
  end

  ok(json(conn, 404, Wire.encode_rpc_error("rpc.unavailable", "RPC is unavailable: #{rpc_id}")))
end

## Whether a body is the `opencode.goal` `get` input: a JSON object whose `input` is an object with a string
## `sessionID` (the dispatch checks nothing else: Finn has no goal of any session's to name).
def goal_input?(text: String) -> Bool
  case JSON.parse(text)
    ok(body) ->
      case JSON.node(body)
        JSON.Node.Object(_) ->
          case JSON.node(field_of(body, "input"))
            JSON.Node.Object(_) -> JSON.string(field_of(field_of(body, "input"), "sessionID")).ok?
            _ -> false
          end

        _ -> false
      end

    error(_) -> false
  end
end

def field_of(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

## The background jobs, as `Job.Shell` (the only kind Finn has): filtered by session, kind and status as the
## protocol names them, with `descendants=true` also taking the jobs of a session's child sessions.
def job_list(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  kind = query_text(conn, "kind")
  if not kind.empty? and not JOB_KINDS.include?(kind)
    return ok(invalid_request(conn, "kind is not a job kind", "kind"))
  end

  status = query_text(conn, "status")
  if not status.empty? and not JOB_STATUSES.include?(status)
    return ok(invalid_request(conn, "status is not a job status", "status"))
  end

  descendants_text = query_text(conn, "descendants")
  if not ["", "true", "false"].include?(descendants_text)
    return ok(invalid_request(conn, "descendants must be true or false", "descendants"))
  end

  session_text = query_text(conn, "sessionID")
  target: Optional[String] = none
  named = directory_of(conn)
  if not session_text.empty?
    target = some(Translate.finn_session_id(session_text))
    # A location that the session is not in does not see it, as on the other session reads.
    case Sessions.summaries_by_id(sessions)
      ok(index) ->
        if not session_in?(index, Translate.finn_session_id(session_text), named)
          return ok(session_not_found(conn, session_text))
        end

      error(e) -> return ok(session_error(conn, session_text, e))
    end
  end

  case jobs_listed(sessions, conn, target, descendants_text == "true")
    ok(entries) ->
      shown = entries.select { |entry| job_shown?(entry, kind, status) }
      items = shown.map { |entry| Wire.encode_job(Translate.job_info(entry)) }
      ok(json(conn, 200, "{\"data\":[#{items.join(",")}]}"))

    error(e) ->
      if session_text.empty?
        ok(unknown_error(conn))
      else
        ok(session_error(conn, session_text, e))
      end
  end
end

def job_shown?(entry: Sessions.JobEntry, kind: String, status: String) -> Bool
  return false if not kind.empty? and kind != "shell"

  status.empty? or Translate.job_status(entry.state, entry.status) == status
end

## The shell commands still running in the location (everywhere when none is named), from the running
## background jobs of the sessions in it.
def shell_list(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case jobs_listed(sessions, conn, none, false)
    ok(entries) ->
      items = entries.select { |entry| entry.state == "running" }
        .map { |entry| Wire.encode_shell(Translate.shell_info(entry)) }

      ok(json(conn, 200, Wire.encode_location_response(directory_or_cwd(conn), "[#{items.join(",")}]")))

    error(_) -> ok(unknown_error(conn))
  end
end

## `act` when the query string decodes, else a `400`: the reads of a parameter take one that does not decode for a
## missing one, so the location would not count.
def with_query_read(conn: Bond.Conn, act: Fn[Result[Bond.Conn]]) -> Result[Bond.Conn]
  if not Bond.query_all(conn, "location[directory]").ok?
    return ok(json(conn, 400, Wire.encode_query_error("the query string is not valid")))
  end

  act.call()
end

## `with_query_read` on a route with the id of a shell: one that cannot be an id is a `400`, as in OpenCode.
def with_shell_id(conn: Bond.Conn, act: Fn[Result[Bond.Conn]]) -> Result[Bond.Conn]
  id = try Bond.param(conn, "id")
  if not id.start_with?(Translate.SHELL_PREFIX)
    return ok(json(conn, 400, Wire.encode_params_error("a shell id starts with #{Translate.SHELL_PREFIX}")))
  end

  with_query_read(conn, act)
end

## The job that a shell id names; none when the id, its session or its job is not known.
def job_named(sessions: Sessions.Sessions, id: String) -> Result[Optional[Sessions.JobEntry]]
  for ref in option_list(Translate.shell_ref(id))
    case Sessions.session_job(sessions, ref.session, ref.job)
      ok(job) if Translate.shell_id(job) == id -> return ok(some(job))
      ok(_) -> nil
      error(e) if shell_gone?(e) -> nil
      error(e) -> return error(e.message, kind: e.kind)
    end
  end

  ok(none)
end

## `job_named` within the location that the request names.
def shell_named(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Optional[Sessions.JobEntry]]
  found = try job_named(sessions, try Bond.param(conn, "id"))
  for job in try in_location(sessions, conn, option_list(found))
    return ok(some(job))
  end

  ok(none)
end

## The jobs of the sessions in the location that the request names, by their folder or the one of their root session;
## all of them when it names none.
def in_location(
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  jobs: List[Sessions.JobEntry],
) -> Result[List[Sessions.JobEntry]]
  named = directory_of(conn)
  return ok(jobs) if named.empty? or jobs.empty?

  index = try Sessions.summaries_by_id(sessions)
  ok(jobs.select { |job| session_in?(index, job.session, named) })
end

def session_in?(index: Map[String, Protocol.SessionSummary], id: String, directory: String) -> Bool
  option_list(index.get(id)).any? { |summary| directory_matches(summary, index, directory, "") }
end

def jobs_listed(
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  target: Optional[String],
  descendants: Bool,
) -> Result[List[Sessions.JobEntry]]
  in_location(sessions, conn, try Sessions.session_jobs(sessions, target, descendants))
end

def shell_gone?(e: Error) -> Bool = [Protocol.KIND_SESSION_NOT_FOUND, Protocol.KIND_JOB_NOT_FOUND].include?(e.kind)

def shell_missing(conn: Bond.Conn) -> Result[Bond.Conn]
  ok(json(conn, 404, Wire.encode_shell_not_found(try Bond.param(conn, "id"))))
end

def get_shell(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case shell_named(sessions, conn)
    ok(some(job)) ->
      data = Wire.encode_shell(Translate.shell_info(job))
      ok(json(conn, 200, Wire.encode_location_response(directory_or_cwd(conn), data)))

    ok(none) -> shell_missing(conn)
    error(_) -> ok(unknown_error(conn))
  end
end

def shell_output(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  cursor = count_of(conn, "cursor", 0)
  return ok(json(conn, 400, Wire.encode_query_error("cursor must be a number from 0"))) if cursor.none?

  limit = count_of(conn, "limit", SHELL_PAGE)
  return ok(json(conn, 400, Wire.encode_query_error("limit must be a number from 0"))) if limit.none?

  case shell_named(sessions, conn)
    ok(some(job)) ->
      case Sessions.job_page(sessions, job, cursor.unwrap!, limit.unwrap!)
        ok(page) ->
          data = Wire.encode_shell_output(page.text, page.cursor, page.size)
          ok(json(conn, 200, Wire.encode_location_response(directory_or_cwd(conn), data)))

        error(e) if shell_gone?(e) -> shell_missing(conn)
        error(_) -> ok(unknown_error(conn))
      end

    ok(none) -> shell_missing(conn)
    error(_) -> ok(unknown_error(conn))
  end
end

## The number from 0 of a query parameter, `missing` without one; none when it is something else.
def count_of(conn: Bond.Conn, name: String, missing: Int) -> Optional[Int]
  text = query_text(conn, name)
  return some(missing) if text.empty?

  case text.to_i
    ok(count) if count >= 0 -> some(count)
    _ -> none
  end
end

def remove_shell(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  ended(sessions, conn, shell_named(sessions, conn))
end

def cancel_job(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  ended(sessions, conn, job_named(sessions, try Bond.param(conn, "id")))
end

## Ends the job when it runs. As in OpenCode, one that ended already and one that is not known are a `204` too. The
## record and the output of the job stay, as the model can still read them.
def ended(
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  found: Result[Optional[Sessions.JobEntry]],
) -> Result[Bond.Conn]
  return ok(unknown_error(conn)) if not found.ok?

  for job in option_list(found.unwrap!)
    next if job.state != "running"

    case Sessions.end_job(sessions, job.session, job.id)
      ok(_) -> nil
      error(e) if shell_gone?(e) -> nil
      error(_) -> return ok(unknown_error(conn))
    end
  end

  ok(Bond.text(conn, 204, ""))
end

def permission_missing(conn: Bond.Conn, request: String, message: String) -> Bond.Conn
  head = "{\"_tag\":\"PermissionNotFoundError\",\"requestID\":#{Wire.quoted(request)}"
  json(conn, 404, "#{head},\"message\":#{Wire.quoted(message)}}")
end

## The app's answer to a request: `204`; `404` for a request that does not wait in this session (or no longer).
def reply_permission(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  oc_id = try Bond.param(conn, "sessionID")
  request = try Bond.param(conn, "requestID")
  case Permission.reply(sessions, Translate.finn_session_id(oc_id), request, text_of_body(conn))
    ok(_) -> ok(Bond.text(conn, 204, ""))
    error(e) if e.kind == Permission.KIND_PERMISSION_NOT_FOUND -> ok(permission_missing(conn, request, e.message))

    error(e) -> ok(write_failure(sessions, conn, oc_id, e))
  end
end

def reply_form(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  form = try Bond.param(conn, "formID")
  form_settled(sessions, conn, form) do |id| Form.reply(sessions, id, form, text_of_body(conn)) end
end

def cancel_form(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  form = try Bond.param(conn, "formID")
  form_settled(sessions, conn, form) do |id| Form.cancel(sessions, id, form, query_text(conn, "message")) end
end

## `204` once `act` (which takes the session's id in Finn) settled the form, else OpenCode's error for why not.
def form_settled(
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  form: String,
  act: Fn[String, Result[Void]],
) -> Result[Bond.Conn]
  oc_id = try Bond.param(conn, "sessionID")
  case act.call(Translate.finn_session_id(oc_id))
    ok(_) -> ok(Bond.text(conn, 204, ""))
    error(e) if e.kind == Protocol.KIND_QUESTION_NOT_FOUND ->
      ok(form_error(conn, 404, "FormNotFoundError", form, "Form not found: #{form}"))
    error(e) if e.kind == Protocol.KIND_QUESTION_RESOLVED ->
      ok(form_error(conn, 409, "FormAlreadySettledError", form, "Form already settled: #{form}"))
    error(e) if e.kind == Form.KIND_INVALID_ANSWER ->
      ok(form_error(conn, 400, "FormInvalidAnswerError", form, e.message))
    error(e) -> ok(write_failure(sessions, conn, oc_id, e))
  end
end

def form_error(conn: Bond.Conn, status: Int, tag: String, form: String, message: String) -> Bond.Conn
  json(conn, status, "{\"_tag\":\"#{tag}\",\"id\":#{Wire.quoted(form)},\"message\":#{Wire.quoted(message)}}")
end

def messages_answer(
  sessions: Sessions.Sessions,
  hub: Optional[Hub.Hub],
  conn: Bond.Conn,
  snapshot: Protocol.Session,
) -> Bond.Conn
  limit = 50
  limit_text = query_text(conn, "limit")
  if not limit_text.empty?
    case limit_text.to_i
      ok(parsed) if parsed > 0 and parsed <= 200 -> limit = parsed
      _ -> return invalid_request(conn, "limit must be a number from 1 to 200", "limit")
    end
  end

  state = Types.MessagesCursor(order: "desc", start: 0, kind: query_text(conn, "type"))
  state = with_query(state, conn, "order", ->(s: Types.MessagesCursor, v: String) { s.with(order: v) })

  cursor = query_text(conn, "cursor")
  if not cursor.empty?
    case decode_messages_cursor(cursor)
      ok(decoded) -> state = decoded
      error(_) -> return invalid_cursor(conn)
    end
  end

  return invalid_request(conn, "order must be asc or desc", "order") if state.order != "asc" and state.order != "desc"

  if not state.kind.empty? and not MESSAGE_TYPES.include?(state.kind)
    return invalid_request(conn, "type is not a message type", "type")
  end

  groups = groups_with_turn(sessions, hub, snapshot)
  filtered = filter_groups(groups, state.kind)
  ordered = filtered
  if state.order != "asc"
    ordered = reverse_of(filtered)
  end

  return invalid_cursor(conn) if state.start > 0 and state.start >= ordered.size

  page = encoded_groups(sessions, snapshot, page_of(ordered, state.start, limit))

  previous = cursor_at(state, previous_start(state.start, limit), &messages_moved, &encode_messages_cursor)
  next = cursor_at(state, next_start(state.start, limit, ordered.size), &messages_moved, &encode_messages_cursor)

  json(conn, 200, "{\"data\":[#{page.join(",")}],\"cursor\":#{Wire.encode_cursor(previous, next)}}")
end

# The hub's track of a session, once the hub has stopped, none; the read does not wait for the hub's task.
def in_flight(hub: Optional[Hub.Hub], session: String) -> Optional[Events.Track]
  case hub
    some(events) -> Hub.view(events, session)
    none -> none
  end
end

# The messages of the history, and those that the stream has told of the turn that runs, each after the user message
# it answers. The hub's frames leave their queues first, then the view and then the history are taken, so the view is
# not older than the frames that the client has had; a turn that ended meanwhile, or another one, adds nothing. The
# history holds none of that turn's calls or text until it is over, so what stands in its place is dropped.
def groups_with_turn(
  sessions: Sessions.Sessions,
  hub: Optional[Hub.Hub],
  snapshot: Protocol.Session,
) -> List[Translate.MessageGroup]
  return Translate.groups_of(snapshot.history, 0) if snapshot.turn_id.none?

  for events in option_list(hub)
    _ = Hub.flushed(events, FLUSH_MS)
  end

  track = in_flight(hub, snapshot.id)
  fresh = snapshot
  case Sessions.snapshot(sessions, snapshot.id)
    ok(now) -> fresh = now
    error(_) -> nil
  end

  groups = Translate.groups_of(fresh.history, 0, fresh.turn_id.some?)
  case track
    some(live) if fresh.turn_id == some(live.turn) ->
      shown = Events.live_groups(live, updated_s_of(sessions, snapshot.id) * 1000)
      placed(groups.select { |group| not own_answer?(group, live) }, shown, live)
    _ -> groups
  end
end

def own_answer?(group: Translate.MessageGroup, track: Events.Track) -> Bool
  group.kind != "user" and group.anchor.map { |anchor| track.delivered.include?(anchor) }.unwrap_or(false)
end

# Each user message after the group before it, and what the stream told of the answers after the user message they
# answer. A message that the turn read and the history does not hold yet (one that was steered in) comes after the
# groups, from the text that the stream told.
def placed(
  groups: List[Translate.MessageGroup],
  live: List[Translate.MessageGroup],
  track: Events.Track,
) -> List[Translate.MessageGroup]
  out: List[Translate.MessageGroup] = []
  for group in groups
    out = out.push(group)
    if group.kind == "user"
      out = List.concat(out, live.select { |one| one.anchor == group.anchor })
    end
  end

  for id in track.delivered
    if not groups.any? { |group| group.kind == "user" and group.anchor == some(id) }
      out = out.push(Events.user_group(track, id))
      out = List.concat(out, live.select { |one| one.anchor == some(id) })
    end
  end

  out
end

# The catalog offers only `build` in this phase, so messages name it whatever Finn profile the session has.
def encoded_groups(
  sessions: Sessions.Sessions,
  snapshot: Protocol.Session,
  groups: List[Translate.MessageGroup],
) -> List[String]
  provider = Translate.provider_of(snapshot.provider, snapshot.api)
  model_id = resolved_model_id(sessions, snapshot.model, snapshot.provider, snapshot.api)
  fallback_ms = updated_s_of(sessions, snapshot.id) * 1000
  groups.map { |group| Translate.encode_group(group, snapshot.id, "build", model_id, provider, fallback_ms).text }
end

def list_models(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_cwd(conn)
  models = Catalog.models(Sessions.providers(sessions).providers)
  ok(json(conn, 200, Wire.encode_model_list(directory, models)))
end

def default_model(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_cwd(conn)
  list = Sessions.providers(sessions)
  # Like the messages path, resolve against the last picked provider and model, not the startup options.
  named = Catalog.model_named(
    list,
    list.provider,
    Sessions.default_model(Config.now(sessions.options), list.provider, api_of(list)),
  )

  case named
    some(model) -> return ok(json(conn, 200, Wire.encode_location_response(directory, Wire.encode_model(model))))
    none -> nil
  end

  case Catalog.default_model(list)
    some(model) -> ok(json(conn, 200, Wire.encode_location_response(directory, Wire.encode_model(model))))
    none -> ok(json(conn, 404, Wire.encode_error("ModelNotFoundError", "no model is offered")))
  end
end

def api_of(list: Protocol.ProviderList) -> String
  for provider in list.providers
    return provider.api if provider.name == list.provider
  end

  ""
end

def list_providers(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_cwd(conn)
  providers = Catalog.providers(Sessions.providers(sessions))
  ok(json(conn, 200, Wire.encode_provider_list(directory, providers)))
end

def get_provider(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  id = try Bond.param(conn, "providerID")
  for provider in Catalog.providers(Sessions.providers(sessions))
    if provider.id == id
      directory = directory_or_cwd(conn)
      return ok(json(conn, 200, Wire.encode_location_response(directory, Wire.encode_provider(provider))))
    end
  end

  message = "no such provider: #{id}"
  body = "{\"_tag\":\"ProviderNotFoundError\",\"providerID\":#{Wire.quoted(id)},\"message\":#{Wire.quoted(message)}}"
  ok(json(conn, 404, body))
end

def list_agents(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_cwd(conn)
  ok(json(conn, 200, Wire.encode_agent_list(directory, [Catalog.agent()])))
end

def get_agent(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  id = try Bond.param(conn, "agentID")
  case Catalog.agent_by_id(id)
    some(agent) ->
      directory = directory_or_cwd(conn)
      ok(json(conn, 200, Wire.encode_location_response(directory, Wire.encode_agent(agent))))

    none ->
      message = "no such agent: #{id}"
      body = "{\"_tag\":\"AgentNotFoundError\",\"agentID\":#{Wire.quoted(id)},\"message\":#{Wire.quoted(message)}}"
      ok(json(conn, 404, body))
  end
end

def get_location(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  directory = directory_or_cwd(conn)
  ok(json(conn, 200, Wire.encode_location(Catalog.location(directory))))
end

def list_projects(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case Sessions.list(sessions)
    ok(listed) ->
      directories: List[String] = []
      requested = directory_of(conn)
      if not requested.empty?
        directories = directories.push(requested)
      end

      for summary in with_folder(listed)
        directories = directories.push(summary.cwd)
      end

      ok(json(conn, 200, Wire.encode_project_list(Catalog.projects(directories))))

    error(_) -> ok(unknown_error(conn))
  end
end

def file_missing(conn: Bond.Conn, path: String) -> Bond.Conn
  json(conn, 404, Wire.encode_file_not_found(path, "File not found: #{path}"))
end

def machine_list(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  path = query_text(conn, "path")
  case Fs.machine_path(sessions, path, true)
    ok(dir) -> folder_reply(conn, Fs.list(sessions, dir.root, dir.path, true))
    error(_) -> ok(file_missing(conn, path))
  end
end

## Reusable for range requests. The listener owns the grants; restarting it revokes them all.
def ticket(
  sessions: Sessions.Sessions,
  tickets: ATS[String, Ticket],
  ticket_ms: Int,
  conn: Bond.Conn,
) -> Result[Bond.Conn]
  path = query_text(conn, "path")
  checked = Fs.machine_path(sessions, path, false)
  return ok(file_missing(conn, path)) if not checked.ok?

  now = Time.now_ms
  for key in ATS.keys(tickets)
    case ATS.get(tickets, key)
      ok(old) if old.expires <= now -> ATS.delete(tickets, key)
      _ -> nil
    end
  end

  token = OpenSSL.Random.hex(32)
  expires = now + ticket_ms
  ATS.put(tickets, token, Ticket(requested: path, real: checked.unwrap!.path, expires: expires))
  url = "#{MACHINE_READ}?path=#{URI.encode_uri_component(path)}&ticket=#{token}"
  ok(json(conn, 200, "{\"data\":{\"url\":#{Wire.quoted(url)},\"expires\":#{expires}}}"))
end

def machine_read(sessions: Sessions.Sessions, tickets: ATS[String, Ticket], conn: Bond.Conn) -> Result[Bond.Conn]
  path = query_text(conn, "path")
  case ATS.get(tickets, query_text(conn, "ticket"))
    ok(grant) if grant.expires > Time.now_ms and grant.requested == path ->
      case Fs.machine_path(sessions, path, false)
        ok(file) if file.path == grant.real ->
          # Bond sends by pathname only (there is no fd-based send), so re-run the check immediately before
          # `send_file` opens the path again: a swap to an escaping link in between is then refused. The race
          # between this recheck and that open remains; it needs write access inside a session folder in the
          # same instant, and is accepted under the single-password model of this listener.
          case Fs.machine_path(sessions, path, false)
            ok(again) if again.path == grant.real ->
              case Bond.send_file(conn, again.path, some(""))
                ok(sent) -> ok(sandboxed(sent))
                error(_) -> ok(file_missing(conn, path))
              end

            _ -> ok(file_missing(conn, path))
          end

        _ -> ok(file_missing(conn, path))
      end

    _ -> ok(unauthorized(conn))
  end
end

def sandboxed(conn: Bond.Conn) -> Bond.Conn
  conn
    |> Bond.header("content-security-policy", "default-src 'none'; sandbox")
    |> Bond.header("x-content-type-options", "nosniff")
    |> Bond.header("cache-control", "private, no-store")
end

def media(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  hash = try Bond.param(conn, "hash")
  case Sessions.media(sessions, hash)
    ok(image) ->
      sent = Bond.bytes(conn, 200, try Base64.strict_decode64(image.data))
      ok(sandboxed(Bond.header(sent, "content-type", image.media_type)))

    error(_) -> ok(file_missing(conn, hash))
  end
end

## `GET /api/fs/list`: the children of `path` (absolute, or from the location; the location by default).
def list_folder(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  folder_reply(conn, Fs.list(sessions, directory_or_cwd(conn), query_text(conn, "path")))
end

## `GET /api/fs/find`: the entries under the location that `query` names, of `type`, at most `limit`.
def find_entries(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  query: List[String] = Bond.query_all(conn, "query").unwrap_or([])
  asked: Optional[String] = none
  if not query.empty?
    asked = some(query[0])
  end

  folder_reply(
    conn,
    Fs.find(sessions, directory_or_cwd(conn), asked, query_text(conn, "type"), query_text(conn, "limit")),
  )
end

def folder_reply(conn: Bond.Conn, reply: Result[Fs.Reply]) -> Result[Bond.Conn]
  case reply
    ok(answer) -> ok(json(conn, answer.status, answer.body))
    error(_) -> ok(unknown_error(conn))
  end
end

def get_config(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  ok(json(conn, 200, Wire.encode_config_entries(Catalog.config_entries())))
end

def create_session(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  text = text_of_body(conn)
  case Writes.create(sessions, text, server_folder())
    ok(created) ->
      case Sessions.snapshot(sessions, created.id)
        ok(snapshot) ->
          case project_folder(sessions, snapshot)
            ok(project) -> ok(json(conn, 200, session_data(sessions, snapshot, project)))
            error(e) -> ok(write_failure(sessions, conn, Translate.session_id(created.id), e))
          end

        error(e) -> ok(write_failure(sessions, conn, Translate.session_id(created.id), e))
      end

    error(e) if e.kind == Protocol.KIND_SESSION_EXISTS ->
      ok(json(conn, 409, Wire.encode_conflict(e.message, Writes.requested_id(text))))

    error(e) -> ok(write_failure(sessions, conn, "", e))
  end
end

def prompt_session(sessions: Sessions.Sessions, claims: ATS[String, String], conn: Bond.Conn) -> Result[Bond.Conn]
  oc_id = try Bond.param(conn, "sessionID")
  case Writes.prompt(sessions, claims, Translate.finn_session_id(oc_id), text_of_body(conn))
    ok(sent) -> ok(json(conn, 200, Wire.encode_prompted(oc_id, sent.id, sent.text, Time.now_ms)))
    error(e) -> ok(write_failure(sessions, conn, oc_id, e))
  end
end

def interrupt_session(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  oc_id = try Bond.param(conn, "sessionID")
  case Writes.interrupt(sessions, Translate.finn_session_id(oc_id), query_text(conn, "resume"))
    ok(stopped) -> ok(json(conn, 200, "{\"interrupted\":#{stopped}}"))
    error(e) -> ok(write_failure(sessions, conn, oc_id, e))
  end
end

## Compacting from the app: Finn folds now, as `/v1` compacting does, and the item is answered when the fold is
## done, with the delivery the app asked for echoed back. That deviates from OpenCode, which enqueues the fold to
## run before the next model call (`steer`) or after the current work (`queue`): here a fold that finds a turn (or
## another fold) running is the 409 ConflictError, never a queued fold.
def compact_session(
  sessions: Sessions.Sessions,
  claims: ATS[String, String],
  incarnations: ATS[String, Int],
  conn: Bond.Conn,
) -> Result[Bond.Conn]
  oc_id = try Bond.param(conn, "sessionID")
  case Writes.compact(sessions, claims, incarnations, Translate.finn_session_id(oc_id), text_of_body(conn))
    ok(item) -> ok(json(conn, 200, Wire.encode_compaction(oc_id, item.id, item.delivery, Time.now_ms)))
    error(e) if e.kind == Writes.KIND_CONFLICT ->
      message = "Compaction input ID conflicts with an existing durable record: #{e.message}"
      ok(json(conn, 409, Wire.encode_conflict(message, e.message)))

    error(e) if e.kind == Protocol.KIND_SESSION_BUSY -> ok(json(conn, 409, Wire.encode_conflict(e.message, oc_id)))
    error(e) if e.kind == Writes.KIND_COMPACT_FAILED ->
      ok(json(conn, 500, Wire.encode_error("UnknownError", e.message)))
    error(e) -> ok(write_failure(sessions, conn, oc_id, e))
  end
end

def update_session(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  written(
    sessions,
    conn,
    Bond.param(conn, "sessionID"),
    ->(id: String) { Writes.update(sessions, id, text_of_body(conn)) },
  )
end

def delete_session(sessions: Sessions.Sessions, claims: ATS[String, String], conn: Bond.Conn) -> Result[Bond.Conn]
  written(sessions, conn, Bond.param(conn, "sessionID"), ->(id: String) { Writes.delete(sessions, claims, id) })
end

def switch_agent(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  written(
    sessions,
    conn,
    Bond.param(conn, "sessionID"),
    ->(id: String) { Writes.switch_agent(sessions, id, text_of_body(conn)) },
  )
end

def switch_model(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  written(
    sessions,
    conn,
    Bond.param(conn, "sessionID"),
    ->(id: String) { Writes.switch_model(sessions, id, text_of_body(conn)) },
  )
end

def settle_session(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  written(sessions, conn, Bond.param(conn, "sessionID"), ->(id: String) { Writes.settled(sessions, id) })
end

## A write that answers `204` when `act` works on the Finn session of the OpenCode id, else its typed error.
def written(
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
  oc_id: Result[String],
  act: Fn[String, Result[Void]],
) -> Result[Bond.Conn]
  named = try oc_id
  case act.call(Translate.finn_session_id(named))
    ok(_) -> ok(Bond.text(conn, 204, ""))
    error(e) -> ok(write_failure(sessions, conn, named, e))
  end
end

private

## Unlike the `/v1` guard, any `Host` is accepted here and echoed in `/api/info`: the app reaches this
## listener by the URL the user typed, and the password is the credential, checked after the site guard.
def guard(password: String, cors: List[String], draining: Optional[Fn[Bool]], conn: Bond.Conn) -> Bond.Conn
  if Auth.cross_site?(conn, cors)
    return refuse(conn, 403, "ForbiddenError", "Cross-site requests to the API are not allowed")
  end

  if Auth.foreign_write?(conn, cors)
    return refuse(conn, 403, "ForbiddenError", "Cross-site requests to the API are not allowed")
  end

  return Bond.halt(conn, 204, "") if preflight?(conn)
  # A browser media element has only its ticket. The read handler requires it even with Basic auth.
  return conn if conn.path == MACHINE_READ and ["GET", "HEAD"].include?(conn.method)
  return unauthorized(conn) if not Auth.authorized?(conn, password)

  if Auth.starts_work?(conn) and draining.map { |stopping| stopping.call() }.unwrap_or(false)
    return refuse(conn, 503, "ServiceUnavailableError", "the server is stopping")
  end

  case Auth.media_problem(conn)
    some(message) -> json(conn, 415, Wire.encode_payload_error(message)).with(halted: true)
    none -> conn
  end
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

## The CORS headers of an allowed origin, on every answer, and `Vary` on any answer to a request with an `Origin`;
## the preflight ones only on a preflight, which reflects the headers it asks for.
def cors_headers(cors: List[String], conn: Bond.Conn) -> Bond.Conn
  origin = Auth.header(conn, "origin")
  return conn if origin.empty?

  answered = Bond.header(conn, "vary", vary_of(conn))
  return answered if not Auth.allowed_origin?(conn, cors)

  answered = Bond.header(answered, "access-control-allow-origin", origin)
  if preflight?(conn)
    allowed = Auth.requested_headers(conn).unwrap_or("authorization")
    answered = Bond.header(answered, "access-control-allow-methods", "GET, HEAD, PUT, PATCH, POST, DELETE")
    answered = Bond.header(answered, "access-control-allow-headers", allowed)
    answered = Bond.header(answered, "access-control-max-age", "86400")
  end

  answered
end

def vary_of(conn: Bond.Conn) -> String
  return "Origin, Access-Control-Request-Headers" if preflight?(conn)

  "Origin"
end

## A real CORS preflight: `OPTIONS` to the API with an `Origin` and a requested method. Any other
## `OPTIONS` goes through auth and the routes like every other method.
def preflight?(conn: Bond.Conn) -> Bool
  return false if conn.method != "OPTIONS"
  return false if not Auth.api_path?(conn)
  return false if Auth.header(conn, "origin").empty?

  not Auth.header(conn, "access-control-request-method").empty?
end

def server_folder() -> Optional[String]
  case Path.cwd()
    ok(folder) -> some(folder)
    error(_) -> none
  end
end

## The body as text; one that is not UTF-8 reads as no JSON, which the writes answer as a payload error.
def text_of_body(conn: Bond.Conn) -> String = String.from_bytes(conn.body).unwrap_or("{")

## A failed write as the OpenCode error it is. The messages that reach here name what the app sent (an id, a title, a
## model, a folder it gave), never a path of the server; any other failure is said generically.
def write_failure(sessions: Sessions.Sessions, conn: Bond.Conn, oc_id: String, e: Error) -> Bond.Conn
  return json(conn, 400, Wire.encode_payload_error(e.message)) if invalid?(e)

  if e.kind == Writes.KIND_CONFLICT
    message = "Prompt message ID conflicts with an existing durable record: #{e.message}"
    return json(conn, 409, Wire.encode_conflict(message, e.message))
  end

  return json(conn, 409, Wire.encode_session_busy(oc_id, e.message)) if e.kind == Protocol.KIND_SESSION_BUSY

  return json(conn, 409, Wire.encode_conflict(e.message, oc_id)) if e.kind == Protocol.KIND_SESSION_EXISTS

  # A session deleted while the write reached it fails in ways of its own: whatever it was, the session is gone.
  gone = not oc_id.empty? and not Sessions.folder_of(sessions, Translate.finn_session_id(oc_id)).ok?
  return session_not_found(conn, oc_id) if gone or e.kind == "channel.gone"

  session_error(conn, oc_id, e)
end

# An image that the core refuses is the app's to fix, as any request that is not valid is: the reason is in
# its message.
def invalid?(e: Error) -> Bool
  refused = [Protocol.KIND_IMAGE_INVALID, Protocol.KIND_IMAGE_TOO_LARGE, Protocol.KIND_IMAGE_UNSUPPORTED]
  e.kind == Protocol.KIND_INVALID or e.kind == Protocol.KIND_UNKNOWN or refused.include?(e.kind)
end

def json(conn: Bond.Conn, status: Int, text: String) -> Bond.Conn
  Bond.header(Bond.text(conn, status, text), "content-type", "application/json")
end

## A snapshot failure as the OpenCode error it is: not found, or unavailable while the session loads.
## Messages stay generic: the underlying error can carry filesystem paths.
def session_error(conn: Bond.Conn, oc_id: String, e: Error) -> Bond.Conn
  if e.kind == Protocol.KIND_SESSION_UNAVAILABLE
    return json(conn, 503, Wire.encode_error("ServiceUnavailableError", "the session is not available yet"))
  end

  return session_not_found(conn, oc_id) if e.kind == Protocol.KIND_SESSION_NOT_FOUND

  unknown_error(conn)
end

def session_not_found(conn: Bond.Conn, oc_id: String) -> Bond.Conn
  json(conn, 404, Wire.encode_session_not_found(oc_id))
end

def unknown_error(conn: Bond.Conn) -> Bond.Conn = json(conn, 500, Wire.encode_error("UnknownError", "internal error"))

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
## (percent-encoded by clients), else none. A repeated header takes its first non-empty value, as
## `query_text` does for query parameters: treating repetition as absent would answer unscoped. The
## directory is named once, canonically, so a trailing slash or a symlinked spelling still matches
## the folder Finn stored.
def directory_of(conn: Bond.Conn) -> String
  from_query = query_text(conn, "location[directory]")
  return canonical_directory(from_query) if not from_query.empty?

  header_text = first_header(conn, "x-opencode-directory")
  return "" if header_text.empty?

  decoded = case URI.decode_uri_component(header_text)
    ok(text) -> text
    error(_) -> header_text
  end

  canonical_directory(decoded)
end

def first_header(conn: Bond.Conn, name: String) -> String
  for value in HTTP.header_values(conn.headers, name)
    return value if not value.empty?
  end

  ""
end

## The real path of a named directory, or the name itself when it is not a folder that exists.
def canonical_directory(directory: String) -> String = Path.real(directory).unwrap_or(directory)

def directory_or_cwd(conn: Bond.Conn) -> String
  directory = directory_of(conn)
  return directory if not directory.empty?

  Path.cwd().unwrap_or("/")
end

def updated_s_of(sessions: Sessions.Sessions, finn_id: String) -> Int = Sessions.updated_s(sessions, finn_id)

## The model a session read names (list, detail and messages alike): its own when it has one, else the
## resolved default (the `default` sentinel is resolved per turn, never stored), else the first model the
## catalog offers for the session's own provider. Another provider's model is never named for it, and the
## sentinel never is: a provider that offers no model leaves the read without a model.
def resolved_model_id(
  sessions: Sessions.Sessions,
  model: String,
  provider_text: String,
  api: String,
) -> Optional[String]
  case Translate.model_of(model)
    some(named) -> some(named)
    none ->
      provider = Translate.provider_of(provider_text, api)
      resolved = Sessions.default_model(Config.now(sessions.options), provider, api)
      case Translate.model_of(resolved)
        some(named) -> some(named)
        none ->
          for offered in Catalog.models(Sessions.providers(sessions).providers)
            return some(offered.model_id) if offered.provider_id == provider
          end

          none
      end
  end
end

## The last history row a context answer covers: the history's size less one, or 0 when it is empty.
def through_seq_of(snapshot: Protocol.Session) -> Int
  seq = 0
  if snapshot.history.size > 0
    seq = snapshot.history.size - 1
  end

  seq
end

## `state` with the query parameter `name` applied by `apply` when it is present, else `state`.
def with_query[T](state: T, conn: Bond.Conn, name: String, apply: Fn[T, String, T]) -> T
  text = query_text(conn, name)
  return state if text.empty?

  apply.call(state, text)
end

## The fields of a cursor `text` of `size` fields, its order (`asc`/`desc`) first: every other shape is invalid.
def cursor_parts(text: String, size: Int) -> Result[List[String]]
  parts = text.split("|")
  return error("the cursor is not valid") if parts.size != size
  return error("the cursor is not valid") if parts[0] != "asc" and parts[0] != "desc"

  ok(parts)
end

## The cursors carry their page's order and filters (upstream's contract), so following one needs no
## other parameter: a present cursor replaces the query's order and filters entirely.
def cursor_at[T](state: T, start: Optional[Int], moved: Fn[T, Int, T], encode: Fn[T, String]) -> Optional[String]
  case start
    some(offset) -> some(encode.call(moved.call(state, offset)))
    none -> none
  end
end

def session_moved(state: Types.SessionCursor, start: Int) -> Types.SessionCursor = state.with(start: start)

def messages_moved(state: Types.MessagesCursor, start: Int) -> Types.MessagesCursor = state.with(start: start)

def previous_start(start: Int, limit: Int) -> Optional[Int]
  return none if start == 0
  return some(0) if limit >= start

  some(start - limit)
end

## Overflow-safe: a forged start or a huge limit must not wrap `start + limit` (nor crash).
def next_start(start: Int, limit: Int, size: Int) -> Optional[Int]
  return none if start >= size
  return none if limit >= size - start

  some(start + limit)
end

def encode_session_cursor(state: Types.SessionCursor) -> String
  fields = [
    state.order,
    "#{state.start}",
    escape_field(state.directory),
    escape_field(state.project),
    escape_field(state.search),
    escape_field(state.archived),
    escape_field(state.parent),
  ]

  fields.join("|")
end

def decode_session_cursor(text: String) -> Result[Types.SessionCursor]
  parts = try cursor_parts(text, 7)

  case parts[1].to_i
    ok(start) if start >= 0 ->
      ok(
        Types.SessionCursor(
          order: parts[0],
          start: start,
          directory: unescape_field(parts[2]),
          project: unescape_field(parts[3]),
          search: unescape_field(parts[4]),
          archived: unescape_field(parts[5]),
          parent: unescape_field(parts[6]),
        ),
      )

    _ -> error("the cursor is not valid")
  end
end

def encode_messages_cursor(state: Types.MessagesCursor) -> String
  "#{state.order}|#{state.start}|#{escape_field(state.kind)}"
end

def decode_messages_cursor(text: String) -> Result[Types.MessagesCursor]
  parts = try cursor_parts(text, 3)

  case parts[1].to_i
    ok(start) if start >= 0 -> ok(Types.MessagesCursor(order: parts[0], start: start, kind: unescape_field(parts[2])))

    _ -> error("the cursor is not valid")
  end
end

def escape_field(text: String) -> String = text.replace("%", "%25").replace("|", "%7C")

def unescape_field(text: String) -> String = text.replace("%7C", "|").replace("%25", "%")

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

def filter_groups(groups: List[Translate.MessageGroup], kind: String) -> List[Translate.MessageGroup]
  return groups if kind.empty?

  filtered: List[Translate.MessageGroup] = []
  for group in groups
    if group.kind == kind
      filtered = filtered.push(group)
    end
  end

  filtered
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
