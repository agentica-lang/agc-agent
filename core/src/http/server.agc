## The HTTP API of the agent: the routes of the protocol, the event stream of each session, and the checks in
## front of them (`Host`, `Origin`, the Bearer token — or, on the web UI's HTTPS gate, its session cookie; see
## `webui.agc`). The sessions are `Sessions`.
##
## The state folder (0700) holds `server.json` (0600, `Protocol.ServerInfo`) for the clients and `core.lock`, which
## the running server holds locked so that a second one does not start. A client holds `server.lock` while it starts
## a server, so the server takes another file.

import HTTP from "std/http"
import Bond from "pkg/bond/bond"
import Protocol from "pkg/protocol/protocol"
import Config from "../config/config"
import Cli from "../config/cli"
import Chatgpt from "../providers/chatgpt"
import Logins from "../providers/logins"
import Providers from "../providers/providers"
import Extensions from "../config/registry"
import Folders from "../config/folders"
import Sessions from "../session/session"
import OpencodeApp from "opencode_app"
import Hub from "opencode_hub"
import Webui from "webui"
import Log from "../log"

SERVER_JSON = "server.json"
LOCK_FILE = "core.lock"
## Large enough for a message with the images of its limits.
MAX_BODY_BYTES = Protocol.MAX_MESSAGE_BODY_BYTES
DRAIN_POLL_MS = 100
DEFAULT_LOG_LINES = 50
MAX_LOG_LINES = 1000
## A cancelled turn ends in this time at most before the sessions stop.
CANCEL_MS = 3000
## Then the connections that are still open are closed.
SHUTDOWN_MS = 5000
## How long `stop_requested` waits before it waits again.
STOP_POLL_MS = 3_600_000

## What the routes of the server control share with the task that owns it: a stop request, as `now`, the start, the
## flags `draining` (no new work) and `now` (cancel the turns), and how long a stop waits for the turns.
struct Control
  stopping: Channel[Bool]
  started_s: Int
  flags: ATS[String, Bool]
  drain_ms: Int
  state_dir: String = ""
  code_mode: Bool = false
  no_worker: Bool = false
end

struct Server
  http: HTTP.Server
  port: Int
  token: String
  sessions: Sessions.Sessions
  lock: File.Handle
  state_dir: String
  control: Control
  ## The services of the extensions that started: they run while the server holds its lock.
  services: List[Extensions.Running] = []
  ## The OpenCode compat listener, none when `FINN_COMPAT_PASSWORD` is not set; `compat_port` is its bound port.
  compat_http: Optional[HTTP.Server] = none
  compat_port: Int = 0
  ## The hub of the compat listener's event stream, which the sessions feed as an observer.
  hub: Optional[Hub.Hub] = none
end

## Starts the server in the calling task, which owns it: call it from the task that keeps it.
def start(options: Config.Options) -> Result[Server]
  try Folders.private_folder(options.state_dir)
  try Folders.private_folder(options.data_dir)
  try Folders.private_folder(Sessions.folder(options))
  lock = try File.open("#{options.state_dir}/#{LOCK_FILE}", "append")
  locked = File.try_lock(lock, 1000)
  if locked != ok(true)
    _ = File.close(lock)
    return error(
      "a server already runs for #{options.state_dir}: `finn server stop` stops it, `finn server restart` replaces it",
    )
  end

  registry = options.registry.map { |served| served.registry }.unwrap_or(Extensions.Registry())
  begun = Extensions.start_services(registry.services, registry.service_ms)
  if not begun.ok?
    _ = File.close(lock)
    return error(begun.message)
  end

  running = begun.unwrap!

  hub: Optional[Hub.Hub] = none
  watched = options
  if not options.compat_password.unwrap_or("").empty?
    made = Hub.start(
      Hub.Options(
        heartbeat_ms: options.compat_heartbeat_ms,
        queue: options.compat_queue,
        streams_max: options.compat_streams_max,
        version: Cli.version(),
      ),
    )

    hub = some(made)
    watched = options.with(observers: options.observers + [made.observer])
  end

  sessions = Sessions.start(watched)
  started = serve(options, sessions, lock, hub)
  if not started.ok?
    Sessions.stop(sessions)
    Extensions.stop_services(running)
    _ = File.close(lock)
  end

  case started
    ok(server) -> ok(server.with(services: running))
    error(e) -> error(e)
  end
end

def new_control(drain_ms: Int) -> Control
  Control(stopping: Channel.new(1), started_s: Time.now_ms / 1000, flags: ATS.new(), drain_ms: drain_ms)
end

## Asks the server to stop, as `POST /v1/server/stop` does; a signal does the same with `now`.
def request_stop(server: Server, now: Bool) -> Void
  asked(server.control, now)
end

## Waits for the request to stop (it waits again after `poll_ms` without one): whether it asks to cancel the turns.
def stop_requested(server: Server, poll_ms: Int = STOP_POLL_MS) -> Bool
  while true
    case server.control.stopping.recv(poll_ms)
      ok(now) -> return now
      error(_) -> nil
    end
  end

  false
end

## The stop that a request asked for, from the task that owns the server. The server stops starting work but still
## answers its status and the stop (a second one with `now` cancels the turns); the turns end (cancelled at once with
## `now`, else after `drain_ms` at most, a turn that waits for an approval counts as ended); the sessions are flushed,
## which ends the event streams; then no connection is taken, and the files of the server go. `http_ms` is how long the
## connections that are still open get.
def shutdown(server: Server, now: Bool, http_ms: Int = SHUTDOWN_MS) -> Void
  asked(server.control, now)
  drain(server.sessions, server.control)
  Sessions.stop(server.sessions)
  case server.compat_http
    some(listener) -> HTTP.shutdown(listener, http_ms)
    none -> nil
  end

  HTTP.shutdown(server.http, http_ms)
  Extensions.stop_services(server.services)
  for stop in server.sessions.options.stops
    stop.call()
  end

  _ = Path.remove("#{server.state_dir}/#{SERVER_JSON}")
  _ = File.close(server.lock)
end

def stop(server: Server) -> Void
  case server.hub
    some(hub) -> Hub.close(hub)
    none -> nil
  end

  case server.compat_http
    some(listener) ->
      Bond.stop(listener)
      _ = Bond.wait(listener)

    none -> nil
  end

  Bond.stop(server.http)
  _ = Bond.wait(server.http)
  Sessions.stop(server.sessions)
  Extensions.stop_services(server.services)
  for stop in server.sessions.options.stops
    stop.call()
  end

  _ = Path.remove("#{server.state_dir}/#{SERVER_JSON}")
  _ = File.close(server.lock)
end

## The routes of the protocol behind the checks, over the sessions: what `start` serves. `host` is the address
## bound (the default for the tests that build the app themselves); the web UI's sessions are this app's alone.
def app(token: String, sessions: Sessions.Sessions, control: Control, host: String = "127.0.0.1") -> Bond.App
  all = Protocol.SESSIONS_PATH
  one = "#{all}/:id"
  provider = Protocol.auth_path(":provider")
  status_slots: Channel[Bool] = Channel.new(4)
  store = Webui.new_store()
  Bond.app()
    |> Bond.before(->(conn) { ok(guard(token, control, host, store, sessions, conn)) })
    |> Bond.get("/webui", ->(conn) { Webui.page(store, sessions, conn) })
    |> Bond.post("/webui/login", ->(conn) { Webui.login(store, sessions, conn) })
    |> Bond.post("/webui/logout", ->(conn) { Webui.logout(store, sessions, conn) })
    |> Bond.get(Protocol.HEALTH_PATH, &health)
    |> Bond.get(Protocol.SERVER_PATH, ->(conn) { reply(conn, 200, status(sessions, control)) })
    |> Bond.get(Protocol.LOGS_PATH, ->(conn) { reply(conn, 200, logs(control, conn)) })
    |> Bond.get(Protocol.MCP_PATH, ->(conn) { reply(conn, 200, mcp(sessions, conn)) })
    |> Bond.post("#{Protocol.MCP_PATH}/:name/reconnect", ->(conn) { reply(conn, 200, mcp_reconnect(sessions, conn)) })
    |> Bond.get("#{Protocol.MCP_PATH}/:name/log", ->(conn) { reply(conn, 200, mcp_log(sessions, conn)) })
    |> Bond.post(Protocol.RELOAD_PATH, ->(conn) { reply(conn, 200, reload(sessions)) })
    |> Bond.post(Protocol.SERVER_STOP_PATH, ->(conn) { reply(conn, 200, stop_route(control, conn)) })
    |> Bond.post(all, ->(conn) { created(sessions, conn) })
    |> Bond.get(all, ->(conn) { reply(conn, 200, list(sessions)) })
    |> Bond.get(Protocol.PROVIDERS_PATH, ->(conn) { reply(conn, 200, providers(sessions)) })
    |> Bond.post(Protocol.PROVIDERS_PATH, ->(conn) { reply(conn, 200, refreshed_models(sessions)) })
    |> Bond.get(Protocol.AUTH_PATH, ->(conn) { reply(conn, 200, logins(sessions)) })
    |> Bond.delete(Protocol.AUTH_PATH, ->(conn) { reply(conn, 200, logout(sessions, none)) })
    |> Bond.put(Protocol.AUTH_PATH, ->(conn) { reply(conn, 200, skip(sessions)) })
    |> Bond.post(provider, ->(conn) { reply(conn, 200, login(sessions, conn)) })
    |> Bond.get(provider, ->(conn) { reply(conn, 200, device_state(sessions, conn)) })
    |> Bond.delete(provider, ->(conn) { reply(conn, 200, logout(sessions, some(try Bond.param(conn, "provider")))) })
    |> Bond.get(one, ->(conn) { reply(conn, 200, snapshot(sessions, conn)) })
    |> Bond.patch(one, ->(conn) { reply(conn, 200, update(sessions, conn)) })
    |> Bond.delete(one, ->(conn) { reply(conn, 200, delete(sessions, conn)) })
    |> Bond.post("#{one}/messages", ->(conn) { reply(conn, 202, send(sessions, conn)) })
    |> Bond.post("#{one}/compact", ->(conn) { reply(conn, 200, compact(sessions, conn)) })
    |> Bond.get("#{one}/tree", ->(conn) { reply(conn, 200, tree(sessions, conn)) })
    |> Bond.get("#{one}/export", ->(conn) { reply(conn, 200, exported(sessions, conn)) })
    |> Bond.post("#{one}/branch", ->(conn) { reply(conn, 200, branch(sessions, conn)) })
    |> Bond.post("#{one}/fork", ->(conn) { reply(conn, 201, fork(sessions, conn)) })
    |> Bond.post("#{one}/shell", ->(conn) { reply(conn, 202, shell(sessions, conn)) })
    |> Bond.get("#{one}/files", ->(conn) { reply(conn, 200, files(sessions, conn)) })
    |> Bond.get("#{one}/profiles", ->(conn) { reply(conn, 200, profiles(sessions, conn)) })
    |> Bond.get("#{one}/commands", ->(conn) { reply(conn, 200, commands(sessions, conn)) })
    |> Bond.get("#{one}/status-segments", ->(conn) { status_reply(sessions, conn, status_slots) })
    |> Bond.get("#{one}/jobs", ->(conn) { reply(conn, 200, list_jobs(sessions, conn)) })
    |> Bond.get("#{one}/jobs/:job/output", ->(conn) { reply(conn, 200, job_output(sessions, conn)) })
    |> Bond.post("#{one}/jobs/:job/kill", ->(conn) { reply(conn, 200, kill_job(sessions, conn)) })
    |> Bond.get("#{one}/agents", ->(conn) { reply(conn, 200, list_agents(sessions, conn)) })
    |> Bond.post("#{one}/agents/:child/stop", ->(conn) { reply(conn, 200, stop_agent(sessions, conn)) })
    |> Bond.post("#{one}/stop", ->(conn) { reply(conn, 200, stop_turn(sessions, conn)) })
    |> Bond.post("#{one}/approvals/:approval", ->(conn) { reply(conn, 200, approve(sessions, conn)) })
    |> Bond.get("#{one}/events", ->(conn) { events(sessions, conn) })
    |> Bond.not_found(->(conn) { ok(no_route(conn)) })
    |> Bond.after(&answer_405_as_404)
end

private

STATUS_WAIT_MS = 55_000

struct Created
  body: String
  existed: Bool
end

def status_reply(sessions: Sessions.Sessions, conn: Bond.Conn, slots: Channel[Bool]) -> Result[Bond.Conn]
  if not slots.send(true, 0).ok?
    return reply(conn, 200, error("too many status requests at once", kind: Protocol.KIND_SESSION_UNAVAILABLE))
  end

  work = Task.spawn(-> { status_segments(sessions, conn) })
  answered = Task.await(work, STATUS_WAIT_MS)
  Task.cancel(work)
  _ = slots.recv(0)
  case answered
    Await.Done(result) -> reply(conn, 200, result)
    _ -> reply(conn, 200, error("the status segments took too long", kind: Protocol.KIND_SESSION_UNAVAILABLE))
  end
end

def status_segments(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  session = try Sessions.snapshot(sessions, try Bond.param(conn, "id"))
  context = Extensions.StatusContext(
    session: session.id,
    root: session.cwd,
    provider: session.provider,
    model: session.model,
  )

  case sessions.options.registry
    some(served) -> ok(Protocol.encode_status_segments(Extensions.status_segments(served.registry, context)))
    none -> ok(Protocol.encode_status_segments(Protocol.StatusSegments(segments: [])))
  end
end

def serve(
  options: Config.Options,
  sessions: Sessions.Sessions,
  lock: File.Handle,
  hub: Optional[Hub.Hub] = none,
) -> Result[Server]
  token = OpenSSL.Random.hex(32)
  control = new_control(options.drain_ms).with(
    state_dir: options.state_dir,
    code_mode: options.code_mode.some?,
    no_worker: options.no_worker,
  )

  http = try Bond.start_with(
    app(token, sessions, control, options.host),
    options.host,
    options.port,
    HTTP.ServerOptions(max_body_bytes: MAX_BODY_BYTES),
  )

  port = Bond.local_port(http)
  case write_server_json(options.state_dir, Protocol.ServerInfo(port: port, token: token, pid: System.pid))
    ok(_) ->
      case start_compat(options, sessions, control, hub)
        ok(compat_http) ->
          compat_port = 0
          case compat_http
            some(listener) -> compat_port = Bond.local_port(listener)
            none -> nil
          end

          ok(
            Server(
              http: http,
              port: port,
              token: token,
              sessions: sessions,
              lock: lock,
              state_dir: options.state_dir,
              control: control,
              compat_http: compat_http,
              compat_port: compat_port,
              hub: hub,
            ),
          )

        error(e) ->
          Bond.stop(http)
          _ = Bond.wait(http)
          _ = Path.remove("#{options.state_dir}/#{SERVER_JSON}")
          bind = "#{options.compat_host}:#{options.compat_port}"
          error("the OpenCode compat listener did not start on #{bind}: #{e.message}")
      end

    error(e) ->
      Bond.stop(http)
      error(e)
  end
end

## The compat listener of `serve`: none when no password is set, so its port is never opened by default.
def start_compat(
  options: Config.Options,
  sessions: Sessions.Sessions,
  control: Control,
  hub: Optional[Hub.Hub],
) -> Result[Optional[HTTP.Server]]
  return ok(none) if options.compat_password.unwrap_or("").empty?

  case options.compat_password
    some(password) ->
      tmp = System.env("TMPDIR").unwrap_or("/tmp")
      case Bond.start_with(
        OpencodeApp.app(
          password,
          options.compat_cors,
          tmp,
          some(sessions),
          some(-> { flag?(control, "draining") }),
          hub,
          options.compat_ticket_ms,
        ),
        options.compat_host,
        options.compat_port,
        HTTP.ServerOptions(max_body_bytes: MAX_BODY_BYTES),
      )
        ok(server) -> ok(some(server))
        error(e) -> error(e)
      end

    none -> ok(none)
  end
end

def write_server_json(dir: String, info: Protocol.ServerInfo) -> Result[Void]
  path = "#{dir}/#{SERVER_JSON}"
  try Path.remove(path)
  file = try File.open(path, "create_private")
  written = File.write(file, Protocol.encode_server_info(info))
  try File.close(file)
  written
end

def health(conn: Bond.Conn) -> Result[Bond.Conn]
  reply(
    conn,
    200,
    ok(Protocol.encode_health(Protocol.Health(version: Cli.version(), wire: some(Protocol.wire_digest())))),
  )
end

# The lines of the log are read through the server: the client may be on the other side of a tunnel. The warnings are
# those of the process, kept in memory.
def logs(control: Control, conn: Bond.Conn) -> Result[String]
  count = try line_count(conn)
  tail = try Log.tail(control.state_dir, count)
  warned = Log.warnings()
  ok(
    Protocol.encode_server_log(
      Protocol.ServerLog(lines: tail.lines, warnings: warned.lines, warning_count: warned.count),
    ),
  )
end

def status(sessions: Sessions.Sessions, control: Control) -> Result[String]
  activity = try Sessions.activity(sessions)
  now = Config.applied(sessions.options)
  ok(
    Protocol.encode_server_status(
      Protocol.ServerStatus(
        pid: System.pid,
        version: Cli.version(),
        started_s: control.started_s,
        sessions: activity.sessions,
        running_turns: activity.running,
        stopping: flag?(control, "draining"),
        approvals: some(now.asking),
        code_mode: some(control.code_mode),
        no_worker: some(control.no_worker),
        mouse: some(now.mouse),
        clipboard: some(Protocol.ClipboardSetting(provider: now.clipboard, command: now.clipboard_command)),
        keys: some(now.keys.keys.sort.map { |action| Protocol.KeySetting(action: action, key: now.keys[action]) }),
        statusline: now.status_line,
      ),
    ),
  )
end

# The server reads its config file, MCP servers, skills and project instructions again.
def reload(sessions: Sessions.Sessions) -> Result[String] = ok(Protocol.encode_reloaded(try Sessions.reload(sessions)))

# The answer goes out first: the task that owns the server stops it after, without cutting this request.
def stop_route(control: Control, conn: Bond.Conn) -> Result[String]
  request = try Protocol.decode_stop_server(try String.from_bytes(conn.body))
  asked(control, request.now.unwrap_or(false))
  ok("{}")
end

def asked(control: Control, now: Bool) -> Void
  ATS.put(control.flags, "draining", true)
  if now
    ATS.put(control.flags, "now", true)
  end

  _ = control.stopping.send(now, 0)
end

def flag?(control: Control, name: String) -> Bool = ATS.get(control.flags, name).unwrap_or(false)

# Waits until no session works but on an approval nobody answers now, or `drain_ms` pass, or a stop with `now` comes;
# then cancels what is left and waits for it to end.
def drain(sessions: Sessions.Sessions, control: Control) -> Void
  waited = 0
  while waited < control.drain_ms and not flag?(control, "now") and busy?(sessions)
    Task.sleep(DRAIN_POLL_MS)
    waited = waited + DRAIN_POLL_MS
  end

  _ = Sessions.cancel_turns(sessions)
  ended = 0
  while ended < CANCEL_MS and running?(sessions)
    Task.sleep(DRAIN_POLL_MS)
    ended = ended + DRAIN_POLL_MS
  end
end

def busy?(sessions: Sessions.Sessions) -> Bool
  case Sessions.activity(sessions)
    ok(activity) -> activity.busy > 0
    error(_) -> false
  end
end

def running?(sessions: Sessions.Sessions) -> Bool
  case Sessions.activity(sessions)
    ok(activity) -> activity.running > 0
    error(_) -> false
  end
end

# `201` for a new session, `200` for the session that the id of the request already was.
def created(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  case create(sessions, conn)
    ok(made) -> ok(json(conn, ok_status(made), made.body))
    error(e) -> ok(failure(conn, e))
  end
end

def ok_status(made: Created) -> Int
  return 200 if made.existed

  201
end

def create(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Created]
  request = try Protocol.decode_new_session(try String.from_bytes(conn.body))
  made = try Sessions.create(sessions, request)
  id = made.id
  profile = case Sessions.snapshot(sessions, id)
    ok(session) ->
      if not made.existed and request.remember == some(true) and (request.provider.some? or request.model.some?)
        remember(sessions, session)
      end

      session.profile
    error(_) -> none
  end

  body = Protocol.encode_session_created(Protocol.SessionCreated(id: id, profile: profile))
  ok(Created(body: body, existed: made.existed))
end

def list(sessions: Sessions.Sessions) -> Result[String]
  ok(Protocol.encode_session_list(Protocol.SessionList(sessions: try Sessions.list(sessions))))
end

def snapshot(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  ok(Protocol.encode_session(try Sessions.snapshot(sessions, try Bond.param(conn, "id"))))
end

def update(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  change = try Protocol.decode_update_session(try String.from_bytes(conn.body))
  id = try Bond.param(conn, "id")
  try Sessions.update(sessions, id, change)
  if change.provider.some? or change.model.some?
    case Sessions.snapshot(sessions, id)
      ok(session) -> remember(sessions, session)
      error(_) -> nil
    end
  end

  ok("{}")
end

# The provider and model a user picked for a session are those of the next new session.
def remember(sessions: Sessions.Sessions, session: Protocol.Session) -> Void
  case holder(sessions)
    ok(held) -> Logins.remember(held, session.provider, session.model)
    error(_) -> nil
  end
end

def delete(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  try Sessions.delete(sessions, try Bond.param(conn, "id"))
  ok("{}")
end

def send(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  message = try Protocol.decode_send_message(try String.from_bytes(conn.body))
  accepted = try Sessions.send(
    sessions,
    try Bond.param(conn, "id"),
    message.text,
    message.detach.unwrap_or(false),
    message.id,
    message.images.unwrap_or([]),
  )

  ok(Protocol.encode_message_accepted(accepted))
end

def compact(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  compacted = try Sessions.compact(sessions, try Bond.param(conn, "id"))
  ok(Protocol.encode_compacted(Protocol.Compacted(compacted: compacted)))
end

def tree(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  ok(Protocol.encode_session_tree(try Sessions.tree(sessions, try Bond.param(conn, "id"))))
end

def exported(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  ok(Protocol.encode_session_export(try Sessions.exported(sessions, try Bond.param(conn, "id"))))
end

def branch(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  request = try Protocol.decode_branch(try String.from_bytes(conn.body))
  ok(Protocol.encode_branched(try Sessions.branch(sessions, try Bond.param(conn, "id"), request.entry)))
end

def fork(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  request = try Protocol.decode_fork(try String.from_bytes(conn.body))
  ok(Protocol.encode_branched(try Sessions.fork(sessions, try Bond.param(conn, "id"), request.entry)))
end

def shell(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  request = try Protocol.decode_run_shell(try String.from_bytes(conn.body))
  ok(Protocol.encode_shell_accepted(try Sessions.shell(sessions, try Bond.param(conn, "id"), request)))
end

def stop_turn(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  request = try Protocol.decode_stop_turn(try String.from_bytes(conn.body))
  stopped = try Sessions.stop_turn(sessions, try Bond.param(conn, "id"), request.turn_id)
  ok(Protocol.encode_stopped(Protocol.Stopped(stopped: stopped)))
end

def list_jobs(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  reply = try Sessions.list_jobs(sessions, try Bond.param(conn, "id"))
  ok(Protocol.encode_job_list(reply))
end

def job_output(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  reply = try Sessions.job_output(sessions, try Bond.param(conn, "id"), try Bond.param(conn, "job"))
  ok(Protocol.encode_job_text(reply))
end

def kill_job(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  reply = try Sessions.kill_job(sessions, try Bond.param(conn, "id"), try Bond.param(conn, "job"))
  ok(Protocol.encode_job_text(reply))
end

def list_agents(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  ok(Protocol.encode_agent_list(try Sessions.list_agents(sessions, try Bond.param(conn, "id"))))
end

def stop_agent(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  stopped = try Sessions.stop_agent(sessions, try Bond.param(conn, "id"), try Bond.param(conn, "child"))
  ok(Protocol.encode_stopped(Protocol.Stopped(stopped: stopped)))
end

def commands(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  ok(Protocol.encode_command_list(try Sessions.commands(sessions, try Bond.param(conn, "id"))))
end

def profiles(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  ok(Protocol.encode_profile_list(try Sessions.profiles(sessions, try Bond.param(conn, "id"))))
end

def mcp(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  ok(Protocol.encode_mcp_status(try Sessions.mcp(sessions, try mcp_folder(sessions, conn))))
end

def mcp_log(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  count = try line_count(conn)
  name = try Bond.param(conn, "name")
  ok(Protocol.encode_mcp_log(try Sessions.mcp_log(sessions, try mcp_folder(sessions, conn), name, count)))
end

# The `lines` of the query: how many lines of a log to read, the default without one.
def line_count(conn: Bond.Conn) -> Result[Int]
  count = DEFAULT_LOG_LINES
  for text in try Bond.query_all(conn, "lines")
    wanted = text.to_i
    if not wanted.ok? or wanted.unwrap! < 0 or wanted.unwrap! > MAX_LOG_LINES
      return error("lines is a number from 0 to #{MAX_LOG_LINES}", kind: Protocol.KIND_INVALID)
    end

    count = wanted.unwrap!
  end

  ok(count)
end

def mcp_reconnect(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  one = try Sessions.mcp_reconnect(sessions, try mcp_folder(sessions, conn), try Bond.param(conn, "name"))
  ok(Protocol.encode_mcp_status(Protocol.McpStatus(servers: [one])))
end

# The folder of the session in `?session=ID`, empty without one: only the servers of the user then.
def mcp_folder(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  for id in try Bond.query_all(conn, "session")
    return Sessions.folder_of(sessions, id)
  end

  ok("")
end

def files(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  ok(Protocol.encode_file_list(try Sessions.files(sessions, try Bond.param(conn, "id"))))
end

def providers(sessions: Sessions.Sessions) -> Result[String]
  ok(Protocol.encode_provider_list(Sessions.providers(sessions)))
end

def refreshed_models(sessions: Sessions.Sessions) -> Result[String]
  try Logins.refresh_models(try holder(sessions))
  providers(sessions)
end

def logins(sessions: Sessions.Sessions) -> Result[String]
  listing = try Logins.list(try holder(sessions))
  ok(
    Protocol.encode_login_list(
      Protocol.LoginList(providers: listing.providers.map(&login_status), first: listing.first),
    ),
  )
end

# The key stays in this task and the holder: what goes back is where it is now. `local` takes a base URL instead.
def login(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  name = try Bond.param(conn, "provider")
  body = try String.from_bytes(conn.body)
  holder = try holder(sessions)
  if name == Chatgpt.NAME
    device = try Logins.device_start(holder)
    started = Protocol.DeviceLogin(user_code: device.user_code, url: device.url, expires_in: Chatgpt.DEVICE_MS / 1000)
    return ok(Protocol.encode_device_login(started))
  end

  if name == Providers.LOCAL
    request = try Protocol.decode_login_url(body)
    return ok(Protocol.encode_login_status(login_status(try Logins.login_url(holder, name, request.base_url))))
  end

  request = try Protocol.decode_login(body)
  ok(Protocol.encode_login_status(login_status(try Logins.login(holder, name, request.key))))
end

# Only a device login has a state to ask for.
def device_state(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  name = try Bond.param(conn, "provider")
  return error("only #{Chatgpt.NAME} has a login to wait for", kind: Protocol.KIND_INVALID) if name != Chatgpt.NAME

  found = try Logins.device_state(try holder(sessions))
  ok(
    Protocol.encode_device_state(
      Protocol.DeviceState(state: found.state, message: found.message, made_default: found.made_default),
    ),
  )
end

def logout(sessions: Sessions.Sessions, name: Optional[String]) -> Result[String]
  try Logins.logout(try holder(sessions), name)
  ok("{}")
end

def skip(sessions: Sessions.Sessions) -> Result[String]
  try Logins.skip(try holder(sessions))
  ok("{}")
end

def holder(sessions: Sessions.Sessions) -> Result[Logins.Holder]
  sessions.options.logins.to_result("this server has no login")
end

def login_status(found: Logins.Status) -> Protocol.LoginStatus
  Protocol.LoginStatus(
    name: found.name,
    label: found.label,
    key_env: found.key_env,
    from: found.from,
    coming: found.coming,
    asks: found.asks,
    base_url: found.base_url,
    made_default: found.made_default,
  )
end

def approve(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[String]
  approve = try Protocol.decode_approve(try String.from_bytes(conn.body))
  try Sessions.answer(sessions, try Bond.param(conn, "id"), try Bond.param(conn, "approval"), approve.decision)
  ok("{}")
end

def events(sessions: Sessions.Sessions, conn: Bond.Conn) -> Result[Bond.Conn]
  last: Optional[Int] = none
  for text in HTTP.header_values(conn.headers, Protocol.LAST_EVENT_ID_HEADER.downcase)
    case Protocol.parse_event_id(text)
      ok(value) -> last = some(value)
      error(e) -> return reply(conn, status_of(e.kind), error(e))
    end
  end

  case Sessions.subscribe(sessions, try Bond.param(conn, "id"), last)
    ok(out) -> ok(Bond.header(Bond.sse(conn, out), "content-type", "text/event-stream"))
    error(e) -> reply(conn, status_of(e.kind), error(e))
  end
end

# `Host` must name this machine, so a web page of another name that resolves here (DNS rebinding) is refused —
# unless the HTTPS gate is trusted (loopback bind, exactly one `X-Forwarded-Proto: https`): then any non-empty
# `Host` may name it, so a TLS terminator can serve a public hostname. A browser cannot forge that header
# (`fetch` forbids it and forms cannot set it), a rebinding page is http-only and fails the gate, credentials
# are still required, and `Origin` must still equal `http(s)://<that same Host>`. A browser sends `Origin`:
# only a page of this server may call it, over http or over the https the terminator provides. Then, on every
# other path, the Bearer token — or a web session cookie over HTTPS (the gate in `webui.agc`), which the
# draining check covers as it covers the token. The `/webui` paths need no Bearer: login does its own
# credential check, the gate stands in front of the page and logout, and a login POST during a drain is
# refused like work-starting routes.
def guard(
  token: String,
  control: Control,
  host: String,
  store: Webui.Store,
  sessions: Sessions.Sessions,
  conn: Bond.Conn,
) -> Bond.Conn
  trusted = Webui.https?(host, conn)
  sent = header(conn, "host")
  return refuse(conn, 403, Protocol.KIND_FORBIDDEN, "host not allowed") if not allowed_host?(sent, host, trusted)

  for origin in HTTP.header_values(conn.headers, "origin")
    if origin != "http://#{sent}" and origin != "https://#{sent}"
      return refuse(conn, 403, Protocol.KIND_FORBIDDEN, "origin not allowed")
    end
  end

  if webui_path?(conn.path)
    return refuse(conn, 403, Protocol.KIND_FORBIDDEN, Webui.HTTPS_MESSAGE) if not trusted

    if conn.method == "POST" and conn.path == "/webui/login" and flag?(control, "draining")
      return refuse(conn, 503, Protocol.KIND_SERVER_STOPPING, "the server is stopping")
    end

    return conn
  end

  if bearer_ok?(header(conn, "authorization"), token)
    return refuse(conn, 503, Protocol.KIND_SERVER_STOPPING, "the server is stopping") if draining?(control, conn)

    return conn
  end

  if Webui.username_of(store, sessions, conn).some?
    return refuse(conn, 403, Protocol.KIND_FORBIDDEN, Webui.HTTPS_MESSAGE) if not trusted
    return refuse(conn, 503, Protocol.KIND_SERVER_STOPPING, "the server is stopping") if draining?(control, conn)

    return conn
  end

  refuse(conn, 401, Protocol.KIND_UNAUTHORIZED, "missing or wrong token")
end

def bearer_ok?(given: String, token: String) -> Bool
  OpenSSL.HMAC.secure_compare(given.bytes, "Bearer #{token}".bytes)
end

# Draining, on a request that would start work: no new work while the server stops, by either credential.
def draining?(control: Control, conn: Bond.Conn) -> Bool = flag?(control, "draining") and starts_work?(conn)

def webui_path?(path: String) -> Bool = path == "/webui" or path.start_with?("/webui/")

# Whether `Host` may name this server: any non-empty name when the HTTPS gate is trusted (see `guard`); a
# loopback name always; the configured bind host (port stripped) when bound to one; and any `Host` when bound
# to a wildcard — the operator's explicit choice there, with `Origin` and the credentials still guarding (the
# recorded decision of the web UI design). A port, when present, must be numeric.
def allowed_host?(sent: String, bind_host: String, trusted: Bool) -> Bool
  return true if trusted and not sent.empty?
  return true if bind_host == "0.0.0.0" or bind_host == "::"
  return true if local_host?(sent)

  name = host_name(sent)
  (name == bind_host or name == "[#{bind_host}]") and host_port_ok?(sent)
end

def host_name(sent: String) -> String
  return "#{sent.split("]").first}]" if sent.start_with?("[")

  sent.split(":").first
end

def host_port_ok?(sent: String) -> Bool
  if sent.start_with?("[")
    rest = sent.split("]").drop(1).join("]")
    return rest.empty? or (rest.start_with?(":") and digits?(rest.slice(1, rest.length - 1)))
  end

  parts = sent.split(":")
  return true if parts.size == 1

  parts.size == 2 and digits?(parts[1])
end

def digits?(text: String) -> Bool
  return false if text.empty?

  text.bytes.to_a.all? { |byte| byte >= 48 and byte <= 57 }
end

# A request that would start a session, a turn, a shell command, a compaction or a branch.
def starts_work?(conn: Bond.Conn) -> Bool
  return false if conn.method != "POST"

  (
    conn.path == Protocol.SESSIONS_PATH or
    conn.path == Protocol.RELOAD_PATH or
    ["/messages", "/shell", "/compact", "/branch", "/fork", "/reconnect"].any? { |end_| conn.path.end_with?(end_) }
  )
end

# A repeated header is refused as a wrong one.
def header(conn: Bond.Conn, name: String) -> String
  values = HTTP.header_values(conn.headers, name)
  return "" if values.size != 1

  values[0]
end

def local_host?(host: String) -> Bool
  name = host_name(host).downcase
  if name.start_with?("[") and name.end_with?("]")
    name = name.slice(1, name.length - 2)
  end

  loopback_name?(name) and host_port_ok?(host)
end

# A loopback name: `localhost`, `::1`, or anywhere in 127.0.0.0/8.
def loopback_name?(name: String) -> Bool
  return true if name == "localhost" or name == "::1"

  parts = name.split(".")
  parts.size == 4 and parts[0] == "127" and parts.all? { |part| digits?(part) }
end

# A path with a route for other methods is a 404 of the protocol, not a 405.
def answer_405_as_404(conn: Bond.Conn) -> Result[Bond.Conn]
  return ok(no_route(conn)) if conn.status == 405

  ok(conn)
end

def no_route(conn: Bond.Conn) -> Bond.Conn
  json(conn, 404, failure_text("not_found", "no route for #{conn.method} #{conn.path}"))
end

def reply(conn: Bond.Conn, status: Int, body: Result[String]) -> Result[Bond.Conn]
  case body
    ok(text) -> ok(json(conn, status, text))
    error(e) -> ok(failure(conn, e))
  end
end

def failure(conn: Bond.Conn, e: Error) -> Bond.Conn
  # A request that reached a session as it was deleted.
  return refuse(conn, 404, Protocol.KIND_SESSION_NOT_FOUND, "session deleted") if e.kind == "channel.gone"

  json(conn, status_of(e.kind), failure_text(e.kind, e.message))
end

def status_of(kind: String) -> Int
  if [
    Protocol.KIND_INVALID,
    Protocol.KIND_UNKNOWN,
    Protocol.KIND_LOGIN_REJECTED,
    Protocol.KIND_IMAGE_INVALID,
  ].include?(kind)
    return 400
  end

  return 403 if kind == Protocol.KIND_SHELL_DENIED
  return 413 if kind == Protocol.KIND_IMAGE_TOO_LARGE
  not_found = [
    Protocol.KIND_SESSION_NOT_FOUND,
    Protocol.KIND_APPROVAL_NOT_FOUND,
    Protocol.KIND_MCP_NOT_FOUND,
    Protocol.KIND_JOB_NOT_FOUND,
  ]

  return 404 if not_found.include?(kind)

  if [
    Protocol.KIND_SESSION_BUSY,
    Protocol.KIND_SESSION_EXISTS,
    Protocol.KIND_APPROVAL_RESOLVED,
    Protocol.KIND_RELOAD_BUSY,
    Protocol.KIND_MCP_STARTING,
    Protocol.KIND_IMAGE_UNSUPPORTED,
  ].include?(kind)
    return 409
  end

  return 503 if kind == Protocol.KIND_SESSION_UNAVAILABLE

  500
end

def refuse(conn: Bond.Conn, status: Int, kind: String, message: String) -> Bond.Conn
  json(conn, status, failure_text(kind, message)).with(halted: true)
end

def failure_text(kind: String, message: String) -> String
  Protocol.encode_failure(Protocol.Failure(kind: kind, message: message))
end

def json(conn: Bond.Conn, status: Int, text: String) -> Bond.Conn
  Bond.header(Bond.text(conn, status, text), "content-type", "application/json")
end
