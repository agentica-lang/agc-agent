---
title: Configuration
description: Finn's config files, its environment variables and the folders where it keeps its state, sessions and keys.
weight: 30
---

# Configuration

Finn reads environment variables when the server starts, and a few JSON files. A flag of `finn serve` sets its variable: `--api`, `--provider`, `--model`, `--base-url` and `--approvals`.

## The user's config file

`~/.config/finn/config.json` (`$XDG_CONFIG_HOME/finn/config.json` when that is set; `FINN_CONFIG` names another file):

```json
{
  "approvals": false,
  "permission": ["ask bash(*)", "allow bash(npm test *)", "deny read_file(.env*)", "deny bash(rm *)"],
  "providers": [
    {"name": "together", "base_url": "https://api.together.xyz/v1", "key_env": "TOGETHER_API_KEY"}
  ]
}
```

| Key | What it does |
|---|---|
| `approvals` | `true` makes a [risky call](security.md#what-asks) wait for your answer, unless a rule allows it |
| `host` | the address `finn serve` binds, over `FINN_HOST` (default `127.0.0.1`); a non-loopback bind is an explicit operator choice ([The web UI](server.md#the-web-ui)) |
| `permission` | the rules, in order: the last one that matches a call allows it, asks or denies it; a file rule covers the file tools, and a `read_file` rule also, best effort, the files that `cat`, `grep` and the like name in `bash` ([how they check bash](security.md#how-rules-check-bash)) |
| `providers` | OpenAI-compatible APIs of your own ([Providers](providers.md#your-own-provider)) |
| `require_trust` | `true` lets only the [trusted folders](#trusted-folders) load their own rules, skills, commands, profiles and MCP servers, and start worktrees; by default every folder does (read when the server starts: restart it after a change) |
| `confine_files` | `true` keeps the file tools in the session folder; by default they reach any path ([The session folder](tools.md#the-session-folder)) |
| `questions` | `true` gives the model the tool `question`, which asks the user and waits for the answer. Off by default: only the [OpenCode app](opencode-app.md#answer-a-question) and programs that use the [server API](server.md) can answer for now, and a turn in `finn` or `finn chat` waits until you stop it (read when the server starts: restart it after a change) |
| `mouse` | `false` starts `finn` with the mouse reporting off (the server reads it when it starts: restart it after a change), so the terminal selects text with a plain drag; `/mouse` turns it on ([Copying text](cli.md#copying-text)) |
| `clipboard`, `clipboard_command` | how `finn` copies a selection: `auto` (the default) picks tmux, a tool of the local display or OSC 52; `osc52`, `tmux` or `command` forces one, and `command` runs the program that `clipboard_command` lists, such as `["xclip", "-selection", "clipboard"]` ([Copying text](cli.md#copying-text)) |
| `keys` | change the keys of `finn`: an object from an action to a key, such as `{"thinking_level": "f3", "logs": "f9"}`; case is ignored, a name has no spaces inside, the old key of an action that moved stops working, and Esc is fixed ([Keys of the full screen](cli.md#keys-of-the-full-screen)) |
| `status_line` | the segments of the status row of `finn`, an object with `left` and `right` lists of names ([The status line](#the-status-line)) |
| `skills` | extra user and trusted-project skill paths; other agents' folders are opt-in ([Skills](skills.md#where-finn-finds-them)) |
| `files` | `{"command": ["rg", "--files"]}`: the program that lists the files for the `@` completion, in place of the built-in walk ([The files command](#the-files-command)) |
| `compact_at` | a fixed context in tokens, such as `400000`, past which the history compacts, even when the model's window is not known; past the window itself it does not count and the percent limits instead; `FINN_COMPACT_AT` wins over it ([Compaction](sessions.md#compaction); read when the server starts: restart it after a change) |
| `compact_percent` | the percent of the model's window past which the history compacts, from 1 to 100 (95 by default); `FINN_COMPACT_PERCENT` wins over it ([Compaction](sessions.md#compaction); read when the server starts: restart it after a change) |
| `models` | limits of single models, an object from `provider/model` to `context_window`, `compact_at` and `compact_percent` ([Limits per model](sessions.md#limits-per-model); read when the server starts: restart it after a change) |
| `tries`, `retry_base_ms`, `retry_max_ms`, `retry_after_max_ms` | how often a failed call is tried again while nothing of its answer reached you: `tries` in all (3 by default; 1 turns the retry off), waiting `retry_base_ms` first (500), doubled each time to at most `retry_max_ms` (30000), or what `Retry-After` asks, up to `retry_after_max_ms` (120000); `FINN_TRIES` and the like win over them (read when the server starts: restart it after a change) |

Every key is optional, and so is the file. How the rules work is on [Approvals and security](security.md#rules), and where they fall short in [What rules cannot do](security.md#what-rules-cannot-do).

### The files command

`files.command` names a program and its arguments, such as `["rg", "--files"]`, `["fd", "-t", "f"]` or `["git", "-c", "core.fsmonitor=false", "ls-files"]`. Only your own config file can name it: a project's `.finn/config.json` cannot, since a cloned repository must not choose what runs when you type `@`. The command runs unasked in every session folder, so pick a program that runs nothing from that folder's config: `rg --files` and `fd` run nothing, while a plain `git ls-files` runs the program that the folder's `.git/config` names in `core.fsmonitor`, which a folder that comes with its `.git/` (a tarball, a zip, a shared folder) can set.

The server runs it in the session folder as the `bash` tool runs a command: in its own process group, with a clean environment and no input. It reads one path per line, for 2 seconds at most, up to 20000 lines and 1 MiB. Then it kills whatever the command started.

The command only proposes paths. A path stays when all of this holds:

- it is a regular file inside the folder, reached through no link;
- its name is printable;
- no `deny` rule of `read_file` hides it or a folder above it (an `ask` rule hides nothing).

The command chooses which hidden files and build folders it lists; the built-in walk skips them. If the command fails or takes too long, the built-in walk lists the files, and `finn` shows a note that says why.

### The status line

`status_line` sets which segments the status row of `finn` shows, and in what order: `{"status_line": {"left": ["state", "usage", "rate", "chatgpt.quota", "hints"], "right": ["model"]}}`. A side that is missing is empty. The built-in segments are `state` (`ready`, `YOLO`, `approval waiting`), `usage` (the [counts](cli.md#footer-of-the-full-screen)), `rate`, `hints` and `model`; `chatgpt.quota` is the remaining five-hour and seven-day quota of a ChatGPT session, such as `5h 62% · 7d 80%`, and an [extension](extensions.md#status-line-segments) can add more names. A name that no segment has, or a segment with no text now, is skipped without a word.

Without `status_line` the row is the one above, with `chatgpt.quota` after the rate. When the row is too narrow, a layout of your own loses whole segments from the end of the right side, then from the end of the left; the last one is cut with `…`. List a segment you want to keep longest first on the left.

A `status_line` that is not an object, or whose `left` or `right` is not a list of names, never stops the server: the default row stays, with a warning in the log and in the report of `/reload`.

`/reload` applies a change.

## The users file

The web users for the web UI login live beside this file, in `webui-users.json` (mode 0600), managed with `finn user add|passwd|list|remove` ([CLI and TUI](cli.md#commands)): `{"users": [{"username", "user_id", "password_hash"}]}`, with only scrypt hashes of the passwords, never the passwords themselves. Run one `finn user` command at a time: commands that run at the same time are last-writer-wins (the file is never torn by a half-written save).

## The project file

`.finn/config.json` in the folder of a session holds `permission` rules for that project.

- Its `deny` rules always count, after yours, so they can only refuse more.
- Its `allow` and `ask` rules count only when the folder is trusted. By default every folder is ([Trusted folders](#trusted-folders)).

A project's `allow` and `ask` rules come after the defaults that allow `bash` and the file tools, so `ask bash(npm publish *)` asks. They come before everything else, so they never win over it: the other defaults (the ask for `.env` files and for `rm`, say), Finn's denies of its own key files, your rules, and the project's own `deny` rules.

A project file that does not read is ignored, all of it. So is one with the old `allow` and `deny` keys. The warning is in the server log, in the banner of `finn` when a session opens there, and in the report of `/reload`.

A project file cannot turn the approvals on or off.

## Trusted folders

By default every folder is trusted. A session reads what anyone who can write its repository could plant:

- the `allow` and `ask` rules of its `.finn/config.json`;
- its skills ([Skills](skills.md));
- its slash commands, in `.finn/commands/` ([Slash commands](cli.md#slash-commands));
- its profiles, in `.finn/profiles/`, which choose the tools, the model (on the session's provider) and the thinking level ([Profiles](tools.md#profiles));
- its MCP servers, in `.finn/mcp.json`, which start programs ([MCP](mcp.md#a-project-file)).

A subagent's [managed worktree](tools.md#sub-agents) also starts only in a trusted repository.

So a repository you clone and open runs its own MCP servers and loads its own instructions without asking. To stop that, set `"require_trust": true` in your config file, or `FINN_REQUIRE_TRUST=1` for the server (`0` turns it off over the file), and list the folders you trust in `FINN_TRUSTED_DIRS`, separated by `:`. Then only a session in one of them, or below, reads the list above, and a worktree starts only there. Restart the server after a change. `FINN_TRUSTED_DIRS` alone limits nothing: when trust is not required, the server warns at start that it ignores the list (in its log and the banner of `finn`).

The deny rules of a project count everywhere.

## Folders

| What | Where | Variable |
|---|---|---|
| state: `server.json`, the log, the model catalog, MCP logs | `~/.local/state/finn` | `FINN_STATE_DIR` (else `$XDG_STATE_HOME/finn`) |
| sessions, one file each | `~/.local/share/finn/sessions` | `FINN_DATA_DIR` (else `$XDG_DATA_HOME/finn`) |
| config and stored keys | `~/.config/finn` | `$XDG_CONFIG_HOME/finn` |
| the Monty worker of code mode | `~/.cache/finn` | `$XDG_CACHE_HOME/finn` |

The server makes the state and data folders with mode 0700, and refuses one that others can open or that is a link. Only the folder itself is checked: a link higher up its path is fine.

## The provider and model of a new session

A new session takes its provider and model from the first of these that names them:

1. the request that opens it (`--provider` and `--model` of `finn`, `/new`, or the API);
2. `FINN_PROVIDER` (or `FINN_API` or `FINN_BASE_URL`, which choose the provider too) and `FINN_MODEL`, which win over the choice below, each for what it names;
3. the choice last made: the server keeps the provider and model you picked with `/model`, with `finn --provider P --model M`, or by a login with no choice yet (the provider's first model) in `choice.json` of its state folder (mode 0600);
4. `local`.

A one-shot run (`finn -p`) never changes the choice, so a script does not reset your default. `/new` opens the next session with the options of the start, so `finn --model x` keeps `x` through `/new` and makes it the choice again. A choice whose provider is not offered any more (its key is gone), or whose model is not in the `models` list of its provider, is skipped with one warning at the start. Delete `choice.json` to forget it.

## Reload

`/reload` (`POST /v1/reload`) makes the running server read these again, with no restart and without stopping a turn:

- the user's config file: the permission rules and `approvals`, `files.command`, `mouse`, `status_line`, skill paths and the providers it adds;
- the MCP servers (the user's file, `FINN_MCP_CONFIG`, and the `.finn/mcp.json` of each folder with sessions): when a list changed, its servers stop and the new list starts (a call that runs on a stopped one fails, and the new tools come as the servers list them); only MCP servers reload, not extensions registered in code;
- the skills, `AGENTS.md` and approval rules of each running session. If Finn cannot save the updated prompt for a restart, it reports a warning and applies the changes to the running session.

A session that runs uses them from its next turn; a turn that runs keeps what it started with. The answers that a session gave with "always" are forgotten, the accept-edits mode stays. A new session, or one that loads later, reads everything fresh. The answer says what changed (`skills: 2 added, 1 removed; config reloaded (3 rules, approvals on); restarting 1 MCP server(s)`), and the warnings of the load go to `/logs`. Two reloads never run at once, and a draining server refuses one.

A config file that does not read stays as it was, with the reason as a warning: a reload never leaves the server without a config. Environment variables, the model catalog and `FINN_STATE_DIR` are not read again, and `confine_files` stays per session (`/confine`).

## Environment variables

| Variable | What it does |
|---|---|
| `FINN_API` | the API of `local`: `openai` (chat completions, the default) or `openai_responses`; `anthropic` makes Anthropic the server's provider |
| `FINN_BASE_URL` | where `local` is: `http://127.0.0.1:8080/v1` by default |
| `FINN_API_KEY` | the key of `local` |
| `FINN_PROVIDER` | the provider of a session that names none (wins over the last choice) |
| `FINN_MODEL` | the model of a session that names none (wins over the last choice) |
| `FINN_CONFINE_FILES` | `1` keeps the file tools in the session folder, `0` lets them reach any path, over the config file |
| `FINN_APPROVALS` | `1` turns the approvals on; `0` keeps them off over the config file |
| `FINN_CONFIG` | the user's config file |
| `FINN_THEME` | the HTML file whose `<style>` blocks style the full screen (`theme.html` next to the config file by default) |
| `FINN_REQUIRE_TRUST` | `1` trusts only the folders of `FINN_TRUSTED_DIRS`, `0` trusts every folder, over the config file ([Trusted folders](#trusted-folders)) |
| `FINN_TRUSTED_DIRS` | the [trusted folders](#trusted-folders) when trust is required |
| `FINN_HOME` | the install, the folder with `docs/`: `bin/finn` sets it, for the [skill `finn`](skills.md#the-finn-skill) and `finn docs` |
| `FINN_MCP_CONFIG` | the JSON file of MCP servers, in place of `~/.config/finn/mcp.json` ([MCP](mcp.md)) |
| `FINN_CODE_MODE` | `0` turns off code mode, the `run_script` tool, as `--no-codemode` does; on by default ([Tools](tools.md#code-mode)) |
| `FINN_QUESTIONS` | `1` turns on the tool `question`, `0` turns it off, over `questions` of the config file |
| `FINN_RESTART` | `1` restarts a server of another version without asking, as `--restart` does ([versions](cli.md#versions)) |
| `FINN_MONTY` | a Monty 1.6.0 binary you trust, for code mode |
| `FINN_CONTEXT_WINDOW` | the model's context window in tokens, for compaction; a limit of the model in `models` goes first |
| `FINN_MAX_TOKENS` | the most tokens of one reply, thinking included; by default the model's own limit from the models.dev catalog, else none on the OpenAI APIs (the provider's maximum) and 64000 on Anthropic |
| `FINN_COMPACT_MODEL` | the model that writes the summary of a compaction ([Sessions](sessions.md#compaction)) |
| `FINN_COMPACT_AT` | a fixed context in tokens past which the history compacts, over `compact_at` of the config file; past the model's window the percent limits instead ([Sessions](sessions.md#compaction)); a limit of the model in `models` goes first |
| `FINN_COMPACT_PERCENT` | the percent of the model's window past which the history compacts (95 by default), over `compact_percent` of the config file ([Sessions](sessions.md#compaction)); a limit of the model in `models` goes first |
| `FINN_MODELS_URL` | the models.dev catalog of prices and windows; `off` for none |
| `FINN_MODELS_PROVIDER` | the provider of the model in that catalog |
| `FINN_DRAIN_MS` | how long `finn server stop` waits for the running turns (60000) |
| `FINN_IMAGE_MODELS` | models that take images besides those the catalog says, a comma list of model ids, for every provider ([Sessions](sessions.md#images)) |
| `FINN_MAX_IMAGE_BYTES`, `FINN_MAX_REQUEST_IMAGE_BYTES` | the bytes of one image (3750000) and the bytes of the images of a request, which sends those of the history again (12000000); at most 12582912 ([Sessions](sessions.md#images)) |
| `FINN_WAKES_MAX` | how often an extension may wake a session per user message (100; `0` for no cap): past the cap a wake parks for the next user message; parked wakes are durable across a restart and a branch, while the count and the stop window are per-process; a fork starts with none |
| `FINN_SUBAGENTS_MAX` | how many subagents of one session run at once (`0` for no cap): an `agent` call that does not fit is refused whole before any child starts ([Tools](tools.md#sub-agents)) |
| `FINN_SUBAGENT_TIMEOUT_MS` | how long a subagent's turn runs before it is stopped (`0` for no timeout); its wake keeps the part of the answer there is ([Tools](tools.md#sub-agents)) |
| `FINN_DISCONNECT_GRACE_MS` | how long a session may have no client attached (after having had one) before its running subagent turns stop (30 s by default, else `disconnect_grace_ms` of the config file; `0` disables) ([Tools](tools.md#sub-agents)) |
| `FINN_HTTP2` | `0` or `off` keeps HTTP/1.1 to the model providers; by default an `https://` provider is reached over HTTP/2 (ALPN) and a plain `http://` one over HTTP/1.1 |
| `FINN_TRIES`, `FINN_RETRY_BASE_MS`, `FINN_RETRY_MAX_MS`, `FINN_RETRY_AFTER_MAX_MS` | how often a failed call is tried again while nothing of its answer reached you, and the waits between tries (3, 500, 30000 and 120000 by default; `FINN_TRIES` 1 turns the retry off), over `tries`, `retry_base_ms`, `retry_max_ms` and `retry_after_max_ms` of the config file |
| `FINN_STATE_DIR`, `FINN_DATA_DIR` | the folders above |
| `FINN_HOST` | the address the server binds, over `host` of the config file (default `127.0.0.1`); see [The web UI](server.md#the-web-ui) |
| `FINN_SERVER_COMMAND` | the program a client runs to start a server |

The key variables of the providers are on [Providers](providers.md).

### The theme file

`FINN_THEME` names the HTML file whose `<style>` blocks style the full screen (`theme.html` next to the config file by default; with no known config folder there is none).
- selectors name a region: `.transcript-user`, `.transcript-assistant`, `.transcript-bold`, `.transcript-heading`, `.transcript-code`, `.transcript-thinking`, `.transcript-notice`, `.transcript-tool`, `.transcript-arg-running`, `.transcript-arg-done`, `.transcript-arg-failed`, `.transcript-output`, `.transcript-removed`, `.transcript-added`, `.panel-head`, `.panel-text`, `.panel-selected`, `.panel-removed`, `.panel-added`, `.banner-text`, `.footer-status`, `.footer-status-<segment>`, `.editor-text`, `.editor-cursor`, `.rules-default`, `.rules-low`, `.rules-medium`, `.rules-high` (`.sidebar`, `.modal`, `.panel` and `.popover` style the panel text, `.notice` the notice, `.input` the prompt, `.tooltip` the banner).
- `.footer-status` is the base of the status row: its filler, separators and any segment no rule names. `.footer-status-<segment>` styles one named segment: `state`, `usage`, `rate`, `hints`, `model`, `chatgpt.quota` or an extension's name, lowercased with its dots kept (`.footer-status-chatgpt.quota` styles `chatgpt.quota`). Names that differ only in case share one entry; with no rule for it a segment draws in `.footer-status`, so a file that only sets `.footer-status` looks as before.
- shared screen parts draw with that mapping: `modal` (title `panel.head`, frame `panel.text`), `sidebar` (edge `panel.text`), `notice` (`banner.text`), `input_row` (text `editor.text`, cursor `editor.cursor`), `tooltip` and `popover` (frame `panel.text`).
- selectors are `.class`, `#id` or element names, matched case-insensitively; anything else is ignored.
- properties are `color` and `background-color` (a named color, `#rgb`/`#rrggbb` or `ansi(0)`–`ansi(255)`), `font-weight: bold`, `font-style: italic`, `text-decoration: underline` and `dim: true`; unknown properties and values are ignored.
- later rules win over earlier ones, declarations of one rule merge in order, and every change adds to the built-in theme instead of clearing it (even on eight-color terminals).
- a file that does not parse, or is over 1 MiB, keeps the built-in theme with a note; a missing file changes nothing.

Copy this to `theme.html` next to the config file and tweak it:

```html
<!DOCTYPE html>
<html>
<head>
<style>
.transcript-user { color: red; font-weight: bold; }
.transcript-code { color: magenta; }
.panel-selected { background-color: ansi(24); }
.banner-text { color: black; background-color: #ffcc00; }
.editor-text { color: white; }
.footer-status { color: ansi(245); font-style: italic; }
.footer-status-model { color: white; }
.footer-status-usage { color: ansi(250); }
.footer-status-chatgpt.quota { color: cyan; }
.rules-high { color: red; font-weight: bold; }
</style>
</head>
<body></body>
</html>
```

## Coming from agc-agent

Finn was called agc-agent before. Some old names still work:

- Most `AGC_AGENT_` variables still work in place of their `FINN_` names, but not `AGC_AGENT_CONFIG` or `AGC_AGENT_MCP_CONFIG`: while one is set without its `FINN_` name, `finn serve` does not start and says to set `FINN_CONFIG` or `FINN_MCP_CONFIG`.
- The state and data folders fall back to an `agc-agent` folder while there is no `finn` one.
- The config folder does not. While `config.json` is in `$XDG_CONFIG_HOME/agc-agent/` or `~/.config/agc-agent/` and not in the `finn` folder, `finn serve` does not start, so its deny rules are not lost: move it to the `finn` folder it names. An old `auth.json` only gets a warning at start: move it there too to keep its stored keys.
