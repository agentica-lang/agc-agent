import OP from "std/option_parser"
import Client from "pkg/client/client"
import {Kind, Opt, Parsed} from "std/option_parser"

# The options of a client that take the next word.
VALUE_OPTIONS = [
  "--state-dir", "--server-command", "--session", "--cwd", "--model", "--api", "--provider", "--profile", "--prompt",
  "-p", "--delete", "--logout",
]
SERVER_ACTIONS = Set.new(["status", "start", "stop", "restart", "logs"])

## The options of a run. `none` takes the default: the state folder from the environment, a new session in the current
## folder, the server command of `FINN_SERVER_COMMAND`. The server command is the words after `--`, or the
## `--server-command` text split on spaces (no quotes).
struct Options
  state_dir: Optional[String]
  server_command: Optional[List[String]]
  session: Optional[String]
  cwd: Optional[String]
  model: Optional[String]
  api: Optional[String] = none
  provider: Optional[String] = none
  profile: Optional[String] = none
  thinking: Bool
  ## One-shot: the task to send; the client prints the turn and exits with its status.
  prompt: Optional[String] = none
  ## One-shot: stdout carries JSON lines instead of the answer (see `Outcome`).
  json: Bool = false
  ## One-shot: exit once the server took the task, without following the turn.
  detach: Bool = false
  ## Every approval is allowed without asking.
  yolo: Bool = false
  ## The code mode asked for: off with `--no-codemode`, else as `FINN_CODE_MODE` says; none when neither says.
  code_mode: Optional[Bool] = none
  ## A server of another version is restarted without asking (`--restart`).
  restart: Bool = false
end

## What `finn server` does.
enum Action
  Status
  Start
  ## Waits for the running turns to end; `now` cancels them.
  Stop
  Restart
  Logs
end

## The options of `finn server`: the state folder and the server command as in `Options`, `now` for a stop, and `follow`
## for the logs.
struct ServerOptions
  action: Action
  state_dir: Optional[String]
  server_command: Optional[List[String]]
  now: Bool = false
  follow: Bool = false
  code_mode: Optional[Bool] = none
end

enum Command
  Run(Options)
  Server(ServerOptions)
  ## Deletes the session of that id, on the server of the options.
  Delete(Options, String)
  ## Writes the branch of the session of that id to the file (`ID.md` here when none); the flag replaces a file.
  Export(Options, String, Optional[String], Bool)
  ## Removes the stored key of that provider, or every one when none, on the server of the options.
  Logout(Options, Optional[String])
  ## Prints a page of Finn's own documentation, or lists them when none.
  Docs(Optional[String])
  Version
  Help(String)
end

def parse(args: List[String]) -> Result[Command]
  at = word_at(args, "server")
  return parse_server(args.take(at) + args.drop(at + 1)) if at >= 0

  at = word_at(args, "export")
  return parse_export(args.take(at) + args.drop(at + 1)) if at >= 0

  at = word_at(args, "docs")
  return parse_docs(args.take(at) + args.drop(at + 1)) if at >= 0

  parser = OP.new(
    "finn chat",
    "The line-mode client of Finn Agent: it starts the server when none runs, and leaves it running. With -p it " +
    "runs one task: the answer on stdout, the rest on stderr, approvals (when on) denied unless --yolo; exit 0 " +
    "when the turn ends normally (even after a denied call), 130 when it is cancelled, 1 otherwise.",
    [],
    [
      Opt(name: "state-dir", help: "folder of server.json (default: FINN_STATE_DIR, else the user's state folder)"),
      Opt(
        name: "server-command",
        help: "program and arguments that start a server, split on spaces (or put them after --)",
      ),
      Opt(name: "session", help: "id of the session to resume (default: a new one)"),
      Opt(name: "cwd", help: "folder of a new session (default: the current folder)"),
      Opt(name: "model", help: "model of a new session (default: the server's)"),
      Opt(name: "api", help: "model API of a new session: openai or openai_responses (default: the server's)"),
      Opt(name: "provider", help: "provider of a new session (default: the server's)"),
      Opt(name: "profile", help: "profile of a new session: the tools its model sees (default: build)"),
      Opt(name: "thinking", kind: Kind.Flag, help: "show the model's thinking, dimmed"),
      Opt(
        name: "prompt",
        short: "p",
        help: "run this one task (- reads it from stdin) and exit: 0 end_turn, 130 cancelled, 1 otherwise",
      ),
      Opt(
        name: "json",
        kind: Kind.Flag,
        help: (
          "with -p: stdout gets JSON lines, a session line once the session opens and a result line at the end " +
          "(the final answer, the stop reason, the usage); the text goes to stderr"
        ),
      ),
      Opt(
        name: "detach",
        kind: Kind.Flag,
        help: (
          "with -p: exit once the server took the task: queued into the running turn of --session (read after its " +
          "tool call), or a new turn that runs on without a client"
        ),
      ),
      Opt(
        name: "yolo",
        kind: Kind.Flag,
        help: "with approvals on (FINN_APPROVALS=1), allow the tool calls of the turns this client starts (also -p)",
      ),
      Opt(
        name: "no-codemode",
        kind: Kind.Flag,
        help: "a server this client starts has no code mode (run_script); one that runs with it must be stopped first",
      ),
      Opt(
        name: "restart",
        kind: Kind.Flag,
        help: (
          "restart a server of another version without asking (FINN_RESTART=1 does the same); it keeps the sessions"
        ),
      ),
      Opt(name: "delete", help: "id of a session to delete (with its file), then exit"),
      Opt(
        name: "logout",
        help: "remove the stored key (or base URL) of this provider (all: every stored key and URL), then exit",
      ),
      Opt(name: "version", kind: Kind.Flag, help: "print the version"),
    ],
    "SERVER_COMMAND",
  )

  case OP.parse(parser, args)
    ok(parsed) -> command(parsed)
    error(e) if OP.help?(e.message) -> ok(Command.Help(OP.usage(parser)))
    error(e) -> error(OP.message(e.message), kind: "cli.usage")
  end
end

## `finn server ACTION [options]`: status, start, stop, restart or logs of the server of the state folder.
def parse_server(args: List[String]) -> Result[Command]
  parser = OP.new(
    "finn server",
    "Manages the server of the state folder. Actions: status (exit 1 when none runs), start, stop (waits for the " +
    "running turns; --now cancels them), restart, logs (the end of the log; -f follows it).",
    [],
    [
      Opt(name: "state-dir", help: "folder of server.json (default: FINN_STATE_DIR, else the user's state folder)"),
      Opt(
        name: "server-command",
        help: "program and arguments that start a server, split on spaces (or put them after --)",
      ),
      Opt(name: "now", kind: Kind.Flag, help: "stop and restart: cancel the running turns instead of waiting"),
      Opt(name: "no-codemode", kind: Kind.Flag, help: "start and restart: a server without code mode (run_script)"),
      Opt(name: "follow", short: "f", kind: Kind.Flag, help: "logs: keep reading the log as it grows"),
    ],
    "ACTION",
  )

  case OP.parse(parser, args)
    ok(parsed) -> server_command_of(parsed)
    error(e) if OP.help?(e.message) -> ok(Command.Help(OP.usage(parser)))
    error(e) -> error(OP.message(e.message), kind: "cli.usage")
  end
end

## `finn export SESSION [PATH] [options]`: the branch the session is on, as a Markdown file made 0600.
def parse_export(args: List[String]) -> Result[Command]
  parser = OP.new(
    "finn export",
    "finn export SESSION [PATH] writes the branch the session is on to a Markdown file (default: SESSION.md in the " +
    "current folder), made 0600: " +
    "its messages, each tool call in short, and its todo list. The file holds what the session holds.",
    [],
    [
      Opt(name: "state-dir", help: "folder of server.json (default: FINN_STATE_DIR, else the user's state folder)"),
      Opt(
        name: "server-command",
        help: "program and arguments that start a server, split on spaces (or put them after --)",
      ),
      Opt(name: "force", kind: Kind.Flag, help: "replace the file when it exists"),
    ],
    "SESSION_PATH",
  )

  case OP.parse(parser, args)
    ok(parsed) -> export_of(parsed)
    error(e) if OP.help?(e.message) -> ok(Command.Help(OP.usage(parser)))
    error(e) -> error(OP.message(e.message), kind: "cli.usage")
  end
end

## `finn docs [PAGE]`: a page of the documentation of this install, or the list of pages.
def parse_docs(args: List[String]) -> Result[Command]
  parser = OP.new(
    "finn docs",
    "finn docs lists the pages of Finn's own documentation, in the version that runs; finn docs PAGE prints one as " +
    "Markdown, without its front matter (a link in it names a page of the same folder).",
    [],
    [],
    "PAGE",
  )

  case OP.parse(parser, args)
    ok(parsed) if OP.rest(parsed).size > 1 -> error("give one page, or none for the list", kind: "cli.usage")
    ok(parsed) if OP.rest(parsed).empty? -> ok(Command.Docs(none))
    ok(parsed) -> ok(Command.Docs(some(OP.rest(parsed)[0])))
    error(e) if OP.help?(e.message) -> ok(Command.Help(OP.usage(parser)))
    error(e) -> error(OP.message(e.message), kind: "cli.usage")
  end
end

## How this client finds or starts its server.
def launch(options: Options) -> Client.Launch
  Client.Launch(
    main: "cli/main.agc",
    state_dir: options.state_dir,
    server_command: options.server_command,
    code_mode: options.code_mode != some(false),
    restart: options.restart,
  )
end

private

# Where the word `name` is, the first that is not an option or the value of one (so `finn --state-dir X server stop`
# works); -1 when there is none.
def word_at(args: List[String], name: String) -> Int
  at = 0
  while at < args.size
    word = args[at]
    return -1 if word == "--"
    return at if word == name
    return -1 if not word.start_with?("-")

    takes_value = VALUE_OPTIONS.include?(word)
    at = at + 1
    if takes_value
      at = at + 1
    end
  end

  -1
end

def command(parsed: Parsed) -> Result[Command]
  return ok(Command.Version) if OP.flag(parsed, "version")

  server_command = try server_command(parsed)
  options = Options(
    state_dir: OP.optional_string(parsed, "state-dir"),
    server_command: server_command,
    session: OP.optional_string(parsed, "session"),
    cwd: OP.optional_string(parsed, "cwd"),
    model: OP.optional_string(parsed, "model"),
    api: OP.optional_string(parsed, "api"),
    provider: OP.optional_string(parsed, "provider"),
    profile: OP.optional_string(parsed, "profile"),
    thinking: OP.flag(parsed, "thinking"),
    prompt: OP.optional_string(parsed, "prompt"),
    json: OP.flag(parsed, "json"),
    detach: OP.flag(parsed, "detach"),
    yolo: OP.flag(parsed, "yolo"),
    code_mode: Client.code_mode_asked(OP.flag(parsed, "no-codemode")),
    restart: OP.flag(parsed, "restart"),
  )

  return error("--json goes with -p", kind: "cli.usage") if options.json and options.prompt.none?
  return error("--detach goes with -p", kind: "cli.usage") if options.detach and options.prompt.none?
  return error("--yolo does not go with --detach", kind: "cli.usage") if options.detach and options.yolo

  for id in option_list(OP.optional_string(parsed, "delete"))
    return ok(Command.Delete(options, id))
  end

  for name in option_list(OP.optional_string(parsed, "logout"))
    return ok(Command.Logout(options, logout_of(name)))
  end

  ok(Command.Run(options))
end

def logout_of(name: String) -> Optional[String]
  return none if name == "all"

  some(name)
end

def export_of(parsed: Parsed) -> Result[Command]
  words = OP.rest(parsed).take(OP.rest(parsed).size - OP.after_dashes(parsed).size)
  return error("give the session, then the path if you want one", kind: "cli.usage") if words.empty? or words.size > 2

  options = Options(
    state_dir: OP.optional_string(parsed, "state-dir"),
    server_command: try given_server_command(parsed),
    session: none,
    cwd: none,
    model: none,
    thinking: false,
  )

  path: Optional[String] = none
  if words.size == 2
    path = some(words[1])
  end

  ok(Command.Export(options, words[0], path, OP.flag(parsed, "force")))
end

def server_command_of(parsed: Parsed) -> Result[Command]
  after = OP.after_dashes(parsed)
  words = OP.rest(parsed).take(OP.rest(parsed).size - after.size)
  return error("give one action: status, start, stop, restart or logs", kind: "cli.usage") if words.size != 1

  action = try action_named(words[0])
  text = OP.optional_string(parsed, "server-command")
  if text.some? and not after.empty?
    return error("give the server command with --server-command or after --, not both", kind: "cli.usage")
  end

  command = case text
    some(line) -> some(line.split(" ").select { |word| word != "" })
    none if after.empty? -> none
    none -> some(after)
  end

  ok(
    Command.Server(
      ServerOptions(
        action: action,
        state_dir: OP.optional_string(parsed, "state-dir"),
        server_command: command,
        now: OP.flag(parsed, "now"),
        follow: OP.flag(parsed, "follow"),
        code_mode: Client.code_mode_asked(OP.flag(parsed, "no-codemode")),
      ),
    ),
  )
end

def action_named(name: String) -> Result[Action]
  case name
    "status" -> ok(Action.Status)
    "start" -> ok(Action.Start)
    "stop" -> ok(Action.Stop)
    "restart" -> ok(Action.Restart)
    "logs" -> ok(Action.Logs)
    _ -> error("unknown action #{name}: status, start, stop, restart or logs", kind: "cli.usage")
  end
end

def server_command(parsed: Parsed) -> Result[Optional[List[String]]]
  after = OP.after_dashes(parsed)
  if OP.rest(parsed).size != after.size
    first = OP.rest(parsed)[0]
    if SERVER_ACTIONS.include?(first)
      return error("unexpected argument #{first}: did you mean `finn server #{first}`?", kind: "cli.usage")
    end

    return error("unexpected argument: the server command goes after --", kind: "cli.usage")
  end

  given_server_command(parsed)
end

# The words after --, or the `--server-command` text split on spaces; not both.
def given_server_command(parsed: Parsed) -> Result[Optional[List[String]]]
  after = OP.after_dashes(parsed)
  text = OP.optional_string(parsed, "server-command")
  return ok(some(after)) if text.none? and not after.empty?
  return ok(none) if text.none?
  if not after.empty?
    return error("give the server command with --server-command or after --, not both", kind: "cli.usage")
  end

  ok(some(text.unwrap!.split(" ").select { |word| word != "" }))
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end
