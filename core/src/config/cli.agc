import LLM from "pkg/llm/llm"

## The variable that holds the version of Finn: the UTC time of the commit it runs, `YYYYMMDDhhmmss`, which `bin/finn`
## sets.
VERSION_ENV = "FINN_VERSION"
UNKNOWN_VERSION = "unknown"

USAGE = <<~TEXT
  usage: finn serve [options]

  Runs the server in the foreground. `finn` starts one by itself when none runs.

  Model (a flag wins over its variable)
    --provider NAME   provider of new sessions                  FINN_PROVIDER
    --model NAME      default model of new sessions             FINN_MODEL
    --api NAME        openai, openai_responses or anthropic     FINN_API
    --base-url URL    where the model API is                    FINN_BASE_URL
                      (default: http://127.0.0.1:8080/v1)

  Server
    --host NAME       address to listen on                      FINN_HOST
                      (default: 127.0.0.1)
    --approvals       ask before risky calls                    FINN_APPROVALS=1
    --no-codemode     no Python scripts that call the tools     FINN_CODE_MODE=0
    -h, --help        show this help

  Approvals are off by default: the model runs commands and edits files without
  asking. Use --approvals, or run Finn in a sandbox or a container.

  OpenCode app (off until the password is set)
    FINN_COMPAT_PASSWORD   password of the app, user `opencode`
    FINN_COMPAT_HOST       address (default: 127.0.0.1)
    FINN_COMPAT_PORT       port (default: 4096)

  Files (the defaults)
    ~/.config/finn/config.json    settings, permission rules, providers
    ~/.config/finn/mcp.json       MCP servers
    ~/.local/share/finn/sessions  the sessions, in plain text
    ~/.local/state/finn           the address and the log of the server

  More
    finn docs config         every setting, variable and folder
    finn docs providers      providers, keys and logins
    finn docs security       approvals and permission rules
    finn docs sessions       history and compaction
    finn docs opencode-app   Finn as the server of the OpenCode app
TEXT

USER_USAGE = <<~TEXT
  usage: finn user ACTION

  The users of the web page. It works with no server running.

    add NAME       add a user
    passwd NAME    change the password of a user
    list           list the names
    remove NAME    remove a user

  The password is asked twice, hidden. For scripts, --password-stdin after NAME
  reads the two lines from stdin.
TEXT

## Where `finn user add` and `finn user passwd` read the new password from: asked hidden on a terminal, or the
## lines of stdin with `--password-stdin`.
enum PasswordInput
  Hidden
  Stdin
end

enum Command
  Serve
  Version
  Help
  UserHelp
  UserAdd(String, PasswordInput)
  UserPasswd(String, PasswordInput)
  UserList
  UserRemove(String)
end

## The version of Finn this server runs, which `/v1/health`, `/v1/server` and `--version` give: `FINN_VERSION`, else
## `unknown`.
def version() -> String
  case System.env(VERSION_ENV)
    ok(text) if text != "" -> text
    _ -> UNKNOWN_VERSION
  end
end

def parse(args: List[String]) -> Result[Command]
  text = args.join(" ")
  case text
    "", "--help", "-h" -> ok(Command.Help)
    "--version" -> ok(Command.Version)
    "serve" -> ok(Command.Serve)
    "user --help", "user -h" -> ok(Command.UserHelp)
    _ -> user_command(args)
  end
end

## The help for arguments that `parse` refused.
def usage(args: List[String]) -> String
  return USER_USAGE.strip if not args.empty? and args[0] == "user"

  USAGE.strip
end

def output(command: Command) -> String
  case command
    Command.Version -> "Finn Agent core #{version()} (llm #{LLM.VERSION})"
    Command.Help, Command.Serve -> USAGE.strip
    Command.UserHelp, Command.UserAdd(_, _), Command.UserPasswd(_, _), Command.UserList, Command.UserRemove(_) ->
      USER_USAGE.strip
  end
end

private

def user_command(args: List[String]) -> Result[Command]
  unknown = "unknown arguments: #{args.join(" ")}"
  return error(unknown) if args.size < 2 or args.size > 4
  return error(unknown) if args[0] != "user"

  case args[1]
    "list" ->
      return error(unknown) if args.size != 2

      ok(Command.UserList)
    "add", "passwd" ->
      input = try password_input(args, unknown)
      if args[1] == "add"
        ok(Command.UserAdd(args[2], input))
      else
        ok(Command.UserPasswd(args[2], input))
      end

    "remove" ->
      return error(unknown) if args.size != 3 or args[2].start_with?("-")

      ok(Command.UserRemove(args[2]))
    _ -> error(unknown)
  end
end

# The input of `user add NAME [--password-stdin]` and `user passwd NAME [--password-stdin]`, exactly; an
# abbreviated flag or one in the name's place is unknown arguments, never a password from an argument.
def password_input(args: List[String], unknown: String) -> Result[PasswordInput]
  return error(unknown) if args.size < 3 or args.size > 4
  return error(unknown) if args[2].start_with?("-")
  return ok(PasswordInput.Stdin) if args.size == 4 and args[3] == "--password-stdin"
  return ok(PasswordInput.Hidden) if args.size == 3

  error(unknown)
end
