## Finds the server of the state folder, or starts one. A server is alive when `GET /v1/health` with the token of
## `server.json` answers, not when its pid exists. Clients that start together take an exclusive lock on `server.lock`,
## so only the first starts a server and the others find it. A server that answers badly (wrong token, no answer in
## time) is reported, never started over.
##
## The state folder must be private to the user (0700, owned by them); so must `server.json`, `server.lock` and
## `server.log` (0600). Anything else is refused with the command that fixes it.

import Protocol from "pkg/protocol/protocol"
import Client from "http"
import Version from "version"

STATE_DIR_ENV = "FINN_STATE_DIR"
SERVER_COMMAND_ENV = "FINN_SERVER_COMMAND"
CODE_MODE_ENV = "FINN_CODE_MODE"
SERVER_FILE = "server.json"
LOCK_FILE = "server.lock"
LOG_FILE = "server.log"
## The file the running core holds locked (core/src/http/server.agc).
CORE_LOCK_FILE = "core.lock"
KIND_STATE = "client.state"
KIND_SERVER = "client.server"
KIND_VERSION = "client.version"
## A first start compiles the core and builds the native module of `bash`, which can take most of a minute.
START_WAIT_MS = 60_000
## Longer than a start, which another client may be waiting for.
LOCK_WAIT_MS = 70_000
## When a start that has not answered yet says that it builds.
SLOW_START_MS = 5_000
POLL_MS = 100
NOT_FOUND = 127
GROUP_AND_OTHERS = 63
LOG_KEEP_BYTES = 10_485_760
## The clock ticks of /proc/PID/stat (USER_HZ, 100 on Linux).
TICKS_PER_S = 100
NUL = String.from_code(0)

## How a client finds or starts its server. `none` takes the default: the state folder of the environment, and the
## server command of `FINN_SERVER_COMMAND`, else `core/main.agc serve` of the repository the client runs from, which
## `main` names (`cli/main.agc`, the client's own entry point from the repository root).
struct Launch
  main: String
  state_dir: Optional[String] = none
  server_command: Optional[List[String]] = none
  ## Off (`--no-codemode` or `FINN_CODE_MODE=0`): a server this client starts has no code mode.
  code_mode: Bool = true
  ## A server of another version is restarted without asking (`--restart`).
  restart: Bool = false
end

## What runs in the folder: a server of this client's protocol, one of another version (its pid and version), or nothing
## (why).
enum Found
  Running(Client.Server)
  Other(Int, String)
  Absent(String)
end

## The folder of `server.json`: `--state-dir`, else `FINN_STATE_DIR`, else the user's state folder, with its
## symlinks resolved. A symlink that is not yours is refused.
def state_dir(options: Launch) -> Result[String]
  dir = case options.state_dir
    some(text) -> text
    none -> try environment_dir()
  end

  path = try Path.resolve(dir)
  return ok(path) if not File.lstat(path).ok?

  try check_link(path)
  Path.real(path)
end

## The running server of the folder, started first when none runs.
def connect(options: Launch, dir: String) -> Result[Client.Server]
  if File.stat(dir).ok?
    try check_owned(dir, "700")
  end

  case probe(dir)
    Probe.Alive(server) -> ok(server)
    Probe.Unusable(reason, kind) -> refused(dir, reason, kind)
    Probe.Other(pid, version) -> other_version(dir, pid, version)
    Probe.Absent(reason) -> start(options, dir, reason)
  end
end

## The code mode a client asks for: off with `--no-codemode`, else what `FINN_CODE_MODE` (`env`) says; none when
## neither says.
def code_mode_wanted(no_codemode: Bool, env: Optional[String]) -> Optional[Bool]
  return some(false) if no_codemode

  case env
    some("0") -> some(false)
    some("1") -> some(true)
    _ -> none
  end
end

## `code_mode_wanted` of this process's `FINN_CODE_MODE`.
def code_mode_asked(no_codemode: Bool) -> Optional[Bool]
  case System.env(CODE_MODE_ENV)
    ok(value) -> code_mode_wanted(no_codemode, some(value))
    error(_) -> code_mode_wanted(no_codemode, none)
  end
end

## Code mode is the server's, set when it starts: one line when the running server's is not the one `wanted`, saying
## how to apply it; "" when it is, when nothing is wanted, or when the server does not say.
def code_mode_note(server: Client.Server, wanted: Optional[Bool]) -> String
  for want in option_list(wanted)
    case Client.server_status(server)
      ok(status) if status.code_mode == some(not want) -> return code_mode_line(want, status.no_worker == some(true))
      _ -> nil
    end
  end

  ""
end

## The server of the folder, without starting one. A server that answers badly is an error.
def find(dir: String) -> Result[Found]
  if File.stat(dir).ok?
    try check_owned(dir, "700")
  end

  case probe(dir)
    Probe.Alive(server) -> ok(Found.Running(server))
    Probe.Other(pid, version) -> ok(Found.Other(pid, version))
    Probe.Absent(reason) -> ok(Found.Absent(reason))
    Probe.Unusable(reason, kind) -> refused(dir, reason, kind)
  end
end

## The pid in the `server.json` of the folder.
def server_pid(dir: String) -> Result[Int]
  info = try read_info(file_in(dir, SERVER_FILE))
  ok(info.pid)
end

## True once the server that had `pid` is gone: its `server.json` is removed (or names another server), or, where there
## is a /proc, the process has exited. A server that stops refuses connections before it is gone, so the answer of its
## health check says nothing about this.
def exited?(dir: String, pid: Int) -> Bool
  case server_pid(dir)
    ok(now) if now == pid -> pid_gone?(pid)
    _ -> true
  end
end

## The file the server writes its output to.
def log_file(dir: String) -> String = file_in(dir, LOG_FILE)

## Checks again that the server speaks this client's protocol, as a client does before it reads the event stream again.
## A server that does not answer is left to the reconnect.
def recheck(server: Client.Server) -> Result[Void]
  case Client.health(server)
    ok(health) if health.wire != some(Protocol.wire_digest()) ->
      error(Version.changed(Version.finn_version(), health.version, "finn server restart"), kind: KIND_VERSION)
    _ -> ok()
  end
end

## One line when the server of `dir`, which serves this client, is of another version: which is older and how to get
## the new one; "" when it is the same, or one side does not say.
def version_note(server: Client.Server, dir: String) -> String
  case Client.health(server)
    ok(health) -> Version.note(Version.finn_version(), health.version, server_command(dir, "restart"))
    error(_) -> ""
  end
end

## How many turns the server of `dir`, which is of another version, runs now: none when it does not say (its status does
## not read as ours).
def running_turns(dir: String) -> Optional[Int]
  info = read_info(file_in(dir, SERVER_FILE))
  return none if not info.ok?

  server = Client.Server(url: "http://127.0.0.1:#{info.unwrap!.port}", token: info.unwrap!.token)
  status = Client.server_status(server)
  return none if not status.ok?

  some(status.unwrap!.running_turns)
end

## Why a client does not use the server of `dir` (pid `pid`, version `version`), which speaks another protocol: which
## side is older, and how to get the new one.
def other_version_text(dir: String, pid: Int, version: String) -> String
  Version.refusal(Version.finn_version(), version, dir, pid, server_command(dir, "restart"))
end

## `finn server ACTION` for the server of `dir`, with `--state-dir` when it is not the folder a client finds by default.
def server_command(dir: String, action: String) -> String
  command = "finn server #{action}"
  case state_dir(Launch(main: ""))
    ok(default) if default == dir -> command
    _ -> "#{command} --state-dir #{dir}"
  end
end

## True when a server holds the lock of the folder, so one runs there, whether it answers or not.
def held?(dir: String) -> Bool
  path = file_in(dir, CORE_LOCK_FILE)
  return false if not File.stat(path).ok?

  # A lock taken here is released when the file is closed, at the end of the block.
  taken = File.open(path, "append") do |lock| File.try_lock(lock, POLL_MS) end
  taken == ok(false)
end

## True when `pid` is the server of `dir` by every proof there is, as a signal to it needs: a server holds the lock of
## the folder; and where there is a /proc, the process is Agentica, started before `server.json` was written, and its
## `FINN_STATE_DIR` is the folder (without one, the folder is the default one).
def server_process?(dir: String, pid: Int) -> Bool
  return false if not held?(dir)
  return true if not File.stat("/proc/self").ok?
  return false if File.read_text("/proc/#{pid}/comm").unwrap_or("").strip != "agentica"

  started_before_file?(dir, pid) and serves_dir?(dir, pid)
end

## The default server command (`core/main.agc serve` next to `main_file`), reading `cmdline_path` when it exists
## (Linux `/proc/self/cmdline`) and falling back to `agentica_env` (else `agentica`) and `program_name` where it does
## not (macOS).
def default_command_from(
  main_file: String,
  cmdline_path: String,
  program_name: String,
  agentica_env: String,
) -> Result[List[String]]
  case cmdline_program_and_main(cmdline_path)
    some(pair) -> core_command(pair[0], pair[1], main_file)
    none -> core_command(agentica_program(agentica_env), program_name, main_file)
  end
end

private

enum Probe
  Alive(Client.Server)
  ## Nothing serves: start one.
  Absent(String)
  ## Something is there that does not serve this client: start nothing. The kind is `KIND_STATE` when the file is not
  ## safe to read (its owner or mode), `KIND_SERVER` when the server answers badly.
  Unusable(String, String)
  ## A server of another protocol, with its pid and version.
  Other(Int, String)
end

def environment_dir() -> Result[String]
  dir = setting(STATE_DIR_ENV)
  return ok(dir) if dir != ""

  user_state_dir()
end

## The value of a `FINN_` variable, else of its name before Finn (`AGC_AGENT_`); empty when neither is set.
def setting(name: String) -> String
  value = System.env(name).unwrap_or("")
  return value if value != ""

  System.env("AGC_AGENT_#{name.slice(5, name.length - 5)}").unwrap_or("")
end

## `finn` of the user's state folder, else `agc-agent` while only that one is there.
def user_state_dir() -> Result[String]
  base = case System.env("XDG_STATE_HOME")
    ok(xdg) if xdg != "" -> xdg
    _ -> try Path.join([try System.env("HOME"), ".local", "state"])
  end

  dir = try Path.join([base, "finn"])
  old = try Path.join([base, "agc-agent"])
  return ok(old) if not File.stat(dir).ok? and File.stat(old).ok?

  ok(dir)
end

def file_in(dir: String, name: String) -> String = "#{dir}/#{name}"

def refused[T](dir: String, reason: String, kind: String) -> Result[T]
  error(
    "a server is registered in #{file_in(dir, SERVER_FILE)} but does not serve this client: #{reason}; " +
    "not starting another (remove the file if the server is gone)",
    kind: kind,
  )
end

# A server from other code may not read what this client sends, nor send what it reads: it is never used. A restart
# waits for the turns it runs; the sessions are on disk, so the next server reads them.
def other_version[T](dir: String, pid: Int, version: String) -> Result[T]
  error(other_version_text(dir, pid, version), kind: KIND_VERSION)
end

def probe(dir: String) -> Probe
  path = file_in(dir, SERVER_FILE)
  return Probe.Absent("#{path} does not exist") if not File.stat(path).ok?

  checked = check_owned(path, "600")
  # A server that stops removes its file at any time: gone since the check is not unusable.
  return Probe.Absent("#{path} does not exist") if not checked.ok? and not File.stat(path).ok?
  return Probe.Unusable(checked.message, KIND_STATE) if not checked.ok?

  case read_info(path)
    ok(info) -> reach(info)
    error(e) -> Probe.Absent("#{path} cannot be read: #{e.message}")
  end
end

def read_info(path: String) -> Result[Protocol.ServerInfo] = Protocol.decode_server_info(try File.read_text(path))

def reach(info: Protocol.ServerInfo) -> Probe
  return Probe.Absent("the pid #{info.pid} of server.json is not a process of yours") if foreign_pid?(info.pid)

  server = Client.Server(url: "http://127.0.0.1:#{info.port}", token: info.token)
  case Client.health(server)
    ok(health) if health.wire != some(Protocol.wire_digest()) -> Probe.Other(info.pid, health.version)
    ok(_) -> Probe.Alive(server)
    error(e) if e.kind == Client.KIND_UNREACHABLE -> Probe.Absent(e.message)
    error(e) -> Probe.Unusable(e.message, KIND_SERVER)
  end
end

def pid_gone?(pid: Int) -> Bool = File.stat("/proc/self").ok? and not File.stat("/proc/#{pid}").ok?

# Where there is a /proc, a pid that is not there or belongs to someone else is not our server.
def foreign_pid?(pid: Int) -> Bool
  return false if not File.stat("/proc/self").ok?

  case File.stat("/proc/#{pid}")
    ok(info) -> info.user_id != owner_id().unwrap_or(info.user_id)
    error(_) -> true
  end
end

# The user id of this process, from the owner of its /proc entry or of the home folder; none where neither is there.
def owner_id() -> Optional[Int]
  case File.stat("/proc/self")
    ok(info) -> some(info.user_id)
    error(_) -> home_owner()
  end
end

def home_owner() -> Optional[Int]
  case System.env("HOME")
    ok(home) ->
      case File.stat(home)
        ok(info) -> some(info.user_id)
        error(_) -> none
      end

    error(_) -> none
  end
end

# `path` must be the user's and closed to the group and the others; `mode` is what to chmod it to otherwise.
def check_owned(path: String, mode: String) -> Result[Void]
  me = owner_id()
  return ok() if me.none?

  try check_link(path)
  info = try File.stat(path)
  if info.user_id != me.unwrap!
    return error("#{path} is not owned by you: do not use this state folder", kind: KIND_STATE)
  end

  if info.mode.bit_and(GROUP_AND_OTHERS) != 0
    return error("#{path} is open to other users: run `chmod #{mode} #{path}`", kind: KIND_STATE)
  end

  ok()
end

def check_link(path: String) -> Result[Void]
  me = owner_id()
  return ok() if me.none?

  info = try File.lstat(path)
  if info.kind == "link" and info.user_id != me.unwrap!
    return error("#{path} is a symlink you do not own: do not use this state folder", kind: KIND_STATE)
  end

  ok()
end

def start(options: Launch, dir: String, why_not: String) -> Result[Client.Server]
  try make_dir(dir)
  lock_path = file_in(dir, LOCK_FILE)
  try private_file(lock_path)
  try private_file(file_in(dir, LOG_FILE))
  File.open(lock_path, "append") do |lock|
    try take_lock(lock)
    case probe(dir)
      Probe.Alive(server) -> ok(server)
      Probe.Unusable(reason, kind) -> refused(dir, reason, kind)
      Probe.Other(pid, version) -> other_version(dir, pid, version)
      Probe.Absent(_) -> explained(started(options, dir), why_not)
    end
  end
end

def code_mode_line(wanted: Bool, no_worker: Bool) -> String
  return "code mode isn't available on this system: there is no Monty worker for it" if wanted and no_worker
  return "the running server has code mode off; `finn server restart` applies it" if wanted

  "the running server has code mode on; `finn server restart --no-codemode` applies it"
end

def started(options: Launch, dir: String) -> Result[Client.Server]
  try rotate_log(dir)
  try spawn_server(options, dir)
  wait_alive(dir)
end

# A log over `LOG_KEEP_BYTES` becomes `server.log.1` (the one before it goes), and a new one starts private.
def rotate_log(dir: String) -> Result[Void]
  path = file_in(dir, LOG_FILE)
  big = case File.stat(path)
    ok(info) -> info.size_bytes > LOG_KEEP_BYTES
    error(_) -> false
  end

  return ok() if not big

  _ = Path.remove("#{path}.1")
  try Path.rename(path, "#{path}.1")
  private_file(path)
end

def explained[T](result: Result[T], why_not: String) -> Result[T]
  case result
    ok(value) -> ok(value)
    error(e) -> error("#{e.message} (no server runs: #{why_not})", kind: e.kind, cause: e)
  end
end

# The folder is made 0700; the folders above it, when missing, get the default mode.
def make_dir(dir: String) -> Result[Void]
  if not File.stat(dir).ok?
    try Dir.mkdir(parent_of(dir))
    # Another client may make it first: it is checked below.
    _ = Dir.mkdir_private(dir)
  end

  check_owned(dir, "700")
end

def parent_of(dir: String) -> String
  parts = dir.split("/")
  parent = parts.take(parts.size - 1).join("/")
  return "/" if parent == ""

  parent
end

def private_file(path: String) -> Result[Void]
  if not File.stat(path).ok?
    # Another client may create it first: it is checked below.
    _ = File.open(path, "create_private") do |_file| ok() end
  end

  check_owned(path, "600")
end

def take_lock(lock: File.Handle) -> Result[Void]
  waited = 0
  while waited < LOCK_WAIT_MS
    return ok() if try File.try_lock(lock)

    Task.sleep(POLL_MS)
    waited = waited + POLL_MS
  end

  error("another client is starting the server and did not finish in #{LOCK_WAIT_MS / 1000} s", kind: "client.lock")
end

# The server command: the one given, else FINN_SERVER_COMMAND, else the core's entry point next to this client.
def command_words(options: Launch) -> Result[List[String]]
  return ok(options.server_command.unwrap!) if options.server_command.some?

  words = setting(SERVER_COMMAND_ENV).split(" ").select { |word| word != "" }
  return ok(words) if not words.empty?

  default_command(options.main)
end

# `core/main.agc serve` of the repository this client runs from, found by `/proc/self/cmdline` (Linux) or
# `System.program_name()` (macOS and other systems without `/proc`). Never the current folder: a repository you cd
# into must not run its code.
def default_command(main_file: String) -> Result[List[String]]
  default_command_from(main_file, "/proc/self/cmdline", System.program_name(), System.env("AGENTICA").unwrap_or(""))
end

def cmdline_program_and_main(cmdline_path: String) -> Optional[List[String]]
  read = File.read_text(cmdline_path)
  return none if not read.ok?

  words = read.unwrap!.split(NUL)
  return none if words.empty?

  case words.find { |word| word.end_with?("main.agc") }
    ok(main) -> some([words[0], main])
    error(_) -> none
  end
end

def agentica_program(agentica_env: String) -> String
  return agentica_env if agentica_env != ""

  "agentica"
end

def core_command(program: String, main: String, main_file: String) -> Result[List[String]]
  return no_command() if main == ""

  resolved = try Path.resolve(main)
  return no_command() if not resolved.end_with?("/#{main_file}")

  root = parent_of(parent_of(resolved))
  core = "#{root}/core/main.agc"
  return no_command() if not File.stat(core).ok?

  ok([program, core, "serve"])
end

def no_command() -> Result[List[String]]
  error("no server command: give one after --, or set #{SERVER_COMMAND_ENV}", kind: KIND_SERVER)
end

# The server must outlive this client, so a shell starts it in the background, in a session of its own.
def spawn_server(options: Launch, dir: String) -> Result[Void]
  command = try command_words(options)
  script = "log=$1; shift; command -v \"$1\" >/dev/null || exit #{NOT_FOUND}; \"$@\" </dev/null >>\"$log\" 2>&1 &"
  launcher = try Process.spawn(
    "sh",
    ["-c", script, "sh", file_in(dir, LOG_FILE)] + command,
    Process.Options(env: server_env(options, dir), pgroup: true),
  )

  status = try Process.wait(launcher, START_WAIT_MS)
  Process.close(launcher)
  return ok() if status == 0
  return error("the server command was not found: #{command.join(" ")}", kind: KIND_SERVER) if status == NOT_FOUND

  error("the server command could not be started (exit #{status}): #{command.join(" ")}", kind: KIND_SERVER)
end

# A server command that is not the core next to this client may be other code: it does not get this client's version.
def server_env(options: Launch, dir: String) -> Map[String, String]
  env = {STATE_DIR_ENV: dir}
  if options.server_command.some? or setting(SERVER_COMMAND_ENV) != ""
    env = env.put(Version.VERSION_ENV, "")
  end

  return env if options.code_mode

  env.put(CODE_MODE_ENV, "0")
end

def wait_alive(dir: String) -> Result[Client.Server]
  waited = 0
  while waited < START_WAIT_MS
    case probe(dir)
      Probe.Alive(server) -> return ok(server)
      Probe.Unusable(reason, kind) -> return refused(dir, reason, kind)
      Probe.Other(pid, version) -> return other_version(dir, pid, version)
      Probe.Absent(_) -> Task.sleep(POLL_MS)
    end

    waited = waited + POLL_MS
    if waited == SLOW_START_MS
      IO.warn("the server is still starting: a first start builds it, which can take a minute")
    end
  end

  error("no server answered in #{START_WAIT_MS / 1000} s; see #{file_in(dir, LOG_FILE)}", kind: KIND_SERVER)
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

# The start of the process (field 22 of /proc/PID/stat, in ticks of 1/100 s after the boot time of /proc/stat) is not
# after the time `server.json` was written: a process that took the pid later is another.
def started_before_file?(dir: String, pid: Int) -> Bool
  info = File.stat(file_in(dir, SERVER_FILE))
  start = process_start_s(pid)
  return false if not info.ok? or start.none?

  start.unwrap! <= info.unwrap!.modified_seconds + 1
end

def process_start_s(pid: Int) -> Optional[Int]
  stat = File.read_text("/proc/#{pid}/stat").unwrap_or("")
  parts = stat.split(") ")
  fields = parts[parts.size - 1].split(" ")
  return none if fields.size < 20

  ticks = fields[19].to_i.unwrap_or(-1)
  boot = boot_s()
  return none if ticks < 0 or boot < 0

  some(boot + ticks / TICKS_PER_S)
end

def boot_s() -> Int
  for line in File.read_text("/proc/stat").unwrap_or("").split("\n")
    return line.replace("btime ", "").strip.to_i.unwrap_or(-1) if line.start_with?("btime ")
  end

  -1
end

# Its `FINN_STATE_DIR` names the folder; without one, the folder is the default one. An environment that cannot be read
# proves nothing, so the process is not proved to be the server.
def serves_dir?(dir: String, pid: Int) -> Bool
  read = File.read_text("/proc/#{pid}/environ")
  return false if not read.ok?

  environ = NUL + read.unwrap! + NUL
  key = "#{NUL}#{STATE_DIR_ENV}="
  case environ.index_of(key)
    some(start) ->
      rest = environ.slice(start + key.length, environ.length - start - key.length)
      rest.slice(0, rest.index_of(NUL).unwrap_or(rest.length)) == dir
    none ->
      case state_dir(Launch(main: ""))
        ok(default) -> default == dir
        error(_) -> false
      end
  end
end
