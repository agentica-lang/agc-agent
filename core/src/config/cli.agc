import LLM from "pkg/llm/llm"

## The variable that holds the version of Finn: the UTC time of the commit it runs, `YYYYMMDDhhmmss`, which `bin/finn`
## sets.
VERSION_ENV = "FINN_VERSION"
UNKNOWN_VERSION = "unknown"

USAGE = <<~TEXT
  usage: finn serve [--api NAME] [--model NAME] [--base-url URL] [--host NAME] [--approvals]

  Each flag overrides its variable: FINN_API, FINN_MODEL, FINN_BASE_URL, FINN_APPROVALS=1.

  The Finn Agent core. `serve` runs the server on FINN_HOST (else "host" of the user's config file, else
  127.0.0.1) and writes server.json in the state folder: FINN_STATE_DIR,
  else $XDG_STATE_HOME/finn, else ~/.local/state/finn. The sessions are kept in sessions/ of FINN_DATA_DIR, else
  $XDG_DATA_HOME/finn, else ~/.local/share/finn: one file each, in plain text (tool output and file contents included),
  until it is deleted (finn --delete ID). A file keeps every event but the text deltas and grows with the session; the
  server reads a session's file when the session is first used. The model API is FINN_BASE_URL (a local llama-server by
  default) in the format FINN_API names: openai (chat completions, the default) or openai_responses; with FINN_API_KEY
  and FINN_MODEL. FINN_API=anthropic is the Anthropic Messages API (ANTHROPIC_BASE_URL, else Anthropic's) with
  ANTHROPIC_API_KEY, else ANTHROPIC_AUTH_TOKEN, else the token of `ant auth login` (fetched again after a 401), never
  logged; its default model is claude-opus-5-5, and it caches the prompt. A new session may name another model and API
  (finn --model, --api), kept in its file. FINN_MAX_TOKENS limits a reply, thinking included (default: the model's
  output limit in the models.dev catalog, else none on the OpenAI APIs and 64000 on Anthropic).
  Past 95 % of the model's window (FINN_COMPACT_PERCENT, else "compact_percent" of the user's config file, sets the
  percent; the window is FINN_CONTEXT_WINDOW, else llama-server's /props for a local server, else the catalog, else
  /props, else GET /models), or past FINN_COMPACT_AT tokens (else "compact_at" of the user's config file) when that
  is set and does not pass the window, the history after the first task becomes
  a summary by FINN_COMPACT_MODEL (a model of FINN_API; else the session's model), whose tokens are not in `usage` and
  are not costed; the last round of the running turn is kept whole. On Anthropic the history folds only between turns:
  past the limit inside a turn, the rest of the turn sends no thinking blocks. Code mode (run_script; off with
  --no-codemode or FINN_CODE_MODE=0, and where no Monty worker exists for the machine): the model calls the tools from a Python script in pydantic's Monty sandbox, each call approved as a direct one; the
  worker is FINN_MONTY (a Monty 1.6.0 binary you trust: its hash is not checked), else the pinned Monty 1.6.0 fetched
  from PyPI (sha256 checked) on first use into $XDG_CACHE_HOME/finn, else ~/.cache/finn (a folder open to others is
  refused). MCP servers come from a JSON file ({"mcpServers": {NAME: {"command", "args", "env"} or
  {"url", "headers"}}}): FINN_MCP_CONFIG, else $XDG_CONFIG_HOME/finn/mcp.json (else ~/.config/finn/mcp.json), and
  .finn/mcp.json of a trusted session folder, whose servers run with the sessions of that folder (a name the
  user's file has is left out; it cannot read ${NAME} of the environment). Their tools are mcp__NAME__TOOL and ask before each call. A server on stdio gets the short
  environment of bash plus its "env", which is passed on as given (put the keys it needs there); a slow server's tools
  come once it lists them, from the next turn. Skills (SKILL.md folders under .finn/skills and the extra paths in
  the user's config file) come from the home folder, and from the session folder when it is trusted; the model loads
  one with activate_skill, the user with /name in a message. Trust: every session folder is trusted (its .finn/ files
  and skills count, and worktrees start there) unless FINN_REQUIRE_TRUST=1, or "require_trust": true in the user's
  config file, limits it to the folders of FINN_TRUSTED_DIRS (separated by :) and below. The
  built-in skill finn has the pages of the docs/content folder of the install that FINN_HOME names (bin/finn sets
  it). The catalog of models.dev (FINN_MODELS_URL, "off" for none), loaded at the start and kept a day in models.json of the
  state folder, gives each usage event its cost in USD (FINN_MODELS_PROVIDER names the provider there; by default
  anthropic for that API, else openai). Approvals: off by default, so the model runs any command and edits any file
  that no deny rule refuses, without asking (use a sandbox or a container). FINN_APPROVALS=1 (finn serve --approvals),
  or "approvals": true in the user's config file, turns them on; FINN_APPROVALS=0 keeps them off over the file, and a
  project file cannot change them. The deny rules always count; the asks, the answers and accept_edits only with the
  approvals on. With no rules, they ask only for the risky calls: web_fetch, MCP tools, rm, sudo, git push, .env
  reads, a bash command that names .git/ or .finn/, changes under them by a file tool, paths outside the session
  folder (for bash only those that cat, cp, rm and the like name: ls /etc runs) and a bash line that cannot be read;
  the other commands and edits run. "ask bash(*)", "ask write_file", "ask edit_file" and "ask apply_patch" in
  permission ask for them too, and rules that only allow some commands need "ask bash(*)" before them. The rules
  {"permission": ["ask bash(*)", "allow bash(git *)", "deny read_file(*.pem)"]} come from
  FINN_CONFIG, else $XDG_CONFIG_HOME/finn/config.json, else ~/.config/finn/config.json, and from .finn/config.json of
  the session folder: its allow and ask rules (in a trusted folder only) after the defaults that allow bash and the
  file tools, and before the other defaults, Finn's denies of its key files and the user's rules, its deny rules after
  them; the last rule that matches wins. An answer may allow the same call (allow_session), what
  "always" allows (the first words of each bash command, allow_prefix) or the whole tool (allow_tool) for the session,
  until the server restarts; PATCH {"accept_edits": true} runs the edits of files without asking. None of them reaches
  into .git/ or past a deny rule. A bash rule matches each command of the line (best effort, not a sandbox), and a file
  rule covers only the file tools. Providers: local (FINN_BASE_URL with FINN_API_KEY) and anthropic always; openai,
  fireworks, openrouter, groq, deepseek and opencode-go when OPENAI_API_KEY, FIREWORKS_API_KEY, OPENROUTER_API_KEY,
  GROQ_API_KEY, DEEPSEEK_API_KEY or OPENCODE_API_KEY is set; and those of "providers" in the config file
  ([{"name", "api", "base_url", "key_env", "models"}], api openai or openai_responses; one with key_env only when that
  variable is set). FINN_PROVIDER is the provider of a session that names none (finn --provider names one); PATCH
  {"provider", "model"} moves a session to another. Logins: finn login (or /login in finn) checks a key with GET
  /models at the provider and stores it in $XDG_CONFIG_HOME/finn/auth.json (else ~/.config/finn/auth.json), mode 0600;
  a file others may read, or of another user, is not used. The key variable wins over a stored key. finn logout [NAME]
  removes stored keys. OpenCode compatibility (the `/api` listener for the OpenCode app): FINN_COMPAT_PASSWORD
  turns on a second listener on FINN_COMPAT_HOST (default 127.0.0.1) and FINN_COMPAT_PORT (default 4096), with
  Basic auth (user `opencode`) and that password; FINN_COMPAT_CORS lists extra allowed origins, comma-separated.
  Without FINN_COMPAT_PASSWORD there is no such listener.
  Web users (for the web UI login; offline, no server needed): `finn user add NAME` and `finn user passwd NAME`
  ask the new password twice, hidden on a terminal and never as an argument (--password-stdin reads the two
  lines from stdin, for scripts); `finn user list` prints the names only, sorted; `finn user remove NAME`
  removes one. The users are kept, with scrypt hashes and mode 0600, in webui-users.json beside the config file
  above.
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
    "user --help", "user -h" -> ok(Command.Help)
    _ -> user_command(args)
  end
end

def output(command: Command) -> String
  case command
    Command.Version -> "Finn Agent core #{version()} (llm #{LLM.VERSION})"
    Command.Help, Command.Serve -> USAGE.strip
    Command.UserAdd(_, _), Command.UserPasswd(_, _), Command.UserList, Command.UserRemove(_) -> USAGE.strip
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
