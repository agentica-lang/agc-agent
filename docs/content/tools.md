---
title: Tools
description: The tools Finn gives the model, the folder they are kept in, what bash can and cannot do, and code mode.
weight: 60
---

# Tools

The model works through tools. Each call shows in the client: the file it reads or edits, the command it runs.

## The built-in tools

| Tool | What it does |
|---|---|
| `read_file` | read a text file, from a line `offset`, `limit` lines (2000 by default, at most 5000) and at most 27000 characters; or see an image (PNG, JPEG, GIF or WebP), with a model that takes images ([Sessions](sessions.md#images)) |
| `read_tool_output` | read saved tool output from this session by artifact `id`, up to 4096 characters from `offset` (0 by default) |
| `write_file` | create or replace a file; missing folders are made |
| `edit_file` | replace `old_string` with `new_string`; it must occur once, unless `replace_all` |
| `glob` | list the files whose path matches a pattern such as `**/*.py` |
| `grep` | find the lines that match a regex, in the files a `glob` picks |
| `bash` | run a command with bash in the session folder (2 minutes by default, 10 at most; longer work goes to a background job, see [Background jobs](#background-jobs)) |
| `job` | list, read, wait for or kill the session's background jobs, see [Background jobs](#background-jobs) |
| `web_fetch` | fetch an `http://` or `https://` URL on the public internet, see [web_fetch](#web_fetch) |
| `todo_write` | keep a todo list for a task of several steps: each call gives the whole list, at most 100 items of at most 500 characters, each `pending`, `in_progress` or `completed` and one in progress at most; the clients show it, the session keeps it, and a compaction gives it back to the model |
| `apply_patch` | add, delete and change files with one patch, in the format of Codex; offered on the OpenAI Responses API only |
| `agent` | start one child session per task, each with its own provider, model and profile, and collect their answers, see [Sub-agents](#sub-agents) |
| `agent_send` | send a follow-up message to a child, waiting for its next answer or not, see [Sub-agents](#sub-agents) |
| `agent_stop` | stop a child's turn, see [Sub-agents](#sub-agents) |

Skills add `activate_skill` ([Skills](skills.md)), MCP servers add their own tools ([MCP](mcp.md)), and an [extension](extensions.md) can add more. Which calls ask before they run is on [Approvals and security](security.md#what-asks).

Tool results over 8192 bytes (65536 for `activate_skill`) go to a private session artifact. The model gets a preview, the byte count and an ID it can give to `read_tool_output`. A tool's own capture limits still apply. Calls inside a `run_script` keep their normal output limits; the script's final result can spill. If the profile hides readback, the result exceeds the 1 MiB artifact limit, or saving fails, Finn gives a bounded preview and says the rest was not saved.

## Background jobs

A `bash` call with `background: true` answers at once with a job id: the command runs in its own process group in the session folder, with no time limit unless the call gives `timeout_ms`, and the same approvals as a normal call.

Its output (stdout and stderr together) goes to a file in the state folder, one per job, and the `job` tool reads it: `output` gives the tail, or only the new part from the byte offset a previous call answered with.

`job` also lists the session's jobs (id, command, state, start and run time; at most the 50 most recent, with the total, and long commands truncated), waits for one to end (at most `timeout_ms`, with the same limits as a normal `bash` call; timing out leaves it running) and kills one's whole process group, children included.

A command that starts its own session (`setsid`) escapes `kill`, a timeout and the cleanup when its leader ends, as it escapes a normal `bash` timeout.

When a job ends, the session gets a note with its exit status, run time and last output lines: it starts a new turn when the agent is idle, and joins the running turn before its next step otherwise.

A job outlives the turn that started it and a client that quits; stopping the server stops its jobs (and says so in its log). A restart does not bring a job back: it shows as lost, with its output file kept. The output files are removed with their session.

Ephemeral subagent sessions cannot start background jobs; their session state exists only in memory.

## web_fetch

`web_fetch` takes a `url` and, optionally, a `method` (`GET` by default, `POST`, `PUT`, `DELETE`, `PATCH`, `HEAD` or `OPTIONS`), `headers`, and a `body` or a `json` (a string that holds JSON), not both. It gives `status`, the first 10 `headers`, `body`, `content_type`, `truncated`, `truncated_chars` and `processor_used`.

- It reaches public addresses only. Finn resolves the host, drops every address that is not public (loopback, private, link-local, carrier-grade NAT, documentation and reserved ranges, multicast, and the IPv4 forms that IPv6 carries), and connects to an address it checked, so a second DNS answer cannot lead elsewhere. A call with no public address fails with `web_fetch_private_address`. There is no setting that allows a private address: use `bash` (`curl`) for a local target, which has its own approval.
- The URL is checked before any lookup. Control characters anywhere in it, a length over 8192 characters, user info (`user@host`), `localhost` and `*.localhost`, and a host that is a number but not four decimal numbers (`127.1`, `2130706433`, `0x7f.0.0.1`, `0177.0.0.1`) are refused. A host name has ASCII letters, digits and `-` only: an internationalized name must be given as punycode (`xn--...`), and a name with `_` is refused.
- Redirects are not followed: the answer is the `3xx` response, with its `location` header.
- A call fails with `ok: false`, an `error_code` and the reason, never an empty one: `web_fetch_invalid_url`, `web_fetch_private_address`, `web_fetch_timeout`, `web_fetch_invalid_request` or `web_fetch_failed`.
- The limits: 10 seconds for the connect and the head (3 times that for the whole call), 16384 bytes of body (`truncated` is true when there was more; a page of HTML is read up to 2 MB, any other type up to 16384 bytes), and 16384 characters of text (`truncated_chars`). The cut part is not kept anywhere.
- HTML comes as compact text (`processor_used` is `html_compact`): one line for each element that means something, indented by depth, with links keeping their targets (`a "Docs" /docs`), forms their action and method (`form POST /login`), inputs their type and name, tables as rows of pipes, and `pre` its lines; scripts, styles, SVG, comments, hidden elements, classes and other attributes are dropped. The compact text is still the page's own text, untrusted like any page, and an attribute or a `pre` line cannot add a line of its own (line breaks and control characters in them are spaces). Hidden elements are the ones minibot drops (`hidden`, `aria-hidden="true"`, `display:none` and `visibility:hidden` in `style`), no more: text a page hides in another way (off-screen, the same color as the background, a class) is read. The compaction reads the first 512,000 characters of a page and runs for at most 5 seconds in a task of its own; a page that is longer, takes longer, fails or gives no text comes as plain text (`plain`), with the markup in it. Plain text has its whitespace normalized (`plain`), and JSON comes as it is (`none`).
- A header name must be an HTTP token and a value has no control character; `Host`, `Content-Length`, `Transfer-Encoding` and `Connection` are the client's.
- With the approvals on it asks, showing the method, the URL, the headers and the body, and a rule matches its URL whatever the method: `allow web_fetch(https://docs.example.com/*)`. An answer for the session covers that call only. The `plan` profile does not show it. See [Approvals and security](security.md#what-asks).

## Sub-agents

`agent` starts one child session per task: a subagent with its own provider, model and profile that works on its prompt and reports back, in parallel. `agent` names the profile each task runs (the session's own when empty), from the roster in the tool's description; a profile whose provider is not set up is left out. Every subagent runs in the background: `agent` answers at once with their ids, one per line, and each answer wakes the session later as a message of its own, under `NAME (provider/model): reason`, cut at 8000 characters and ended by the child's id (`[subagent ID]`), even one that is ready before the call returns. When the child's turn failed or was cut, the message says why (a usage limit of its provider, say) and that the child is idle, before the last text it wrote. `agent_send` sends a follow-up message to a child and answers with its id at once; the child's next answer wakes the session the same way. Sent while the child's turn runs, the message queues into that turn exactly like a user message landing mid-turn (held in the child's queue, written to its history when the turn reads it): it steers the running turn at its next step boundary without cancelling it, and takes no cap slot. A turn the parent did not start (a job's note started it) is taken over: its answer wakes the session, and the subagent timeout counts for it from the message on. A message sent while the child's turn is ending after its timeout or a stop is refused: send it again once that answer wakes the session. Neither takes a `wait` field: a call that sends one is refused before any child starts. `agent_stop` stops a child's turn (`stopped`, or `idle` when no turn runs).

A user profile may name another provider; a project profile stays on the session's provider. A child never shows more tools than its parent and never shows the subagent tools, and the tools are on by default: a profile hides them with `tools_deny: [agent, agent_send, agent_stop, agent_list, agent_delete]`, and `plan` never shows them. They are calls of the model itself, not of code mode: a `run_script` script cannot call them. `FINN_SUBAGENTS_MAX` caps how many subagents of one session run at once (`0` for no cap; a batch that does not fit is refused whole before any child starts, and so is an `agent_send` that would start a turn on an idle child; one that joins a running turn takes no slot), and `FINN_SUBAGENT_TIMEOUT_MS` stops a child's turn past its milliseconds (`0` for no timeout): only the turn that send started (a follow-up queued into a running turn keeps that turn's deadline; the next turn it starts when it lands as the turn ends gets a full timeout of its own), whose wake then says `timed out after N ms` with the part of the answer there is; a stop of the parent's running turn (`/stop`) stops the parent only: its children keep running, and a child's turn ends only by finishing, `agent_stop`, `agent_delete` or its parent going away, or its timeout; a child that runs while the parent is idle is stopped with `agent_stop`, or with `s` in the `/agents` dialog of `finn`. The timeout timer is armed by the watcher as the child's turn starts, so it outlives the parent turn that sent the child and runs on to the child's deadline even after a stop of that turn. A session that had a client attached and then has none for at least `FINN_DISCONNECT_GRACE_MS` (default 30 s; `disconnect_grace_ms` in the config file; 0 disables) has its running subagent turns stopped by the server, even when its own turn already finished: the parent turn itself continues, the children stay open, and starting a subagent or sending to one (running or idle, retained or not) is refused until a client reconnects. A subagent's answer that would start a turn past the grace parks instead, and the next user message takes it: reconnecting alone does not resume it (job notes and extension wakes start their turn as before). Detached work (a message sent with `detach`, as `finn -p --detach` does) is exempt while its turn runs, and so are the subagents its sends reach, also after it ends, until their answer, with the turn that answer starts. The grace counts only from a client leaving: a session no client has attached to since the server loaded it is not subject to it. A child stays open for follow-up after its answer, until `agent_delete` removes it, its parent goes, or a server restart ends it (a retained child stays).

A task with `retain: true` keeps its child as a retained subagent, and its wakes end with `[retained as ID]`: the child's conversation stays on disk next to the parent's session file, out of the session list, until `agent_delete` removes it or the parent goes. `agent_list` names each retained child with its id, state (`idle`, `running`, or `interrupted (REASON)` when its last turn did not end as asked), provider/model, profile and folder; `agent_send` resumes one with its prior context, also after a server restart; `agent_delete` stops its turn first and removes its file with its artifacts. Only the session's own children list, resume and delete: a stranger's id, a deleted child and the session's own are refused as not found, and a resume is refused before anything is sent when its folder is gone or when it would escape the parent's confinement or trust; a send while it runs queues into its turn instead. A child keeps the parent's effective profile as its tool ceiling when it starts, so a later change of the parent's profile never widens it, also across a restart; a fork keeps neither the parent nor the ceiling.

A restart that cuts a retained child's turn ends it as `cancelled` in its file, with no tool call replayed and no new turn started; `agent_list` then marks it `interrupted (cancelled)`, and the resumed turn reaches the model with the conversation so far but without the unfinished call. A retained child in a worktree or folder of its own keeps working there across a restart, and deleting it never merges or removes unmerged work: its worktree or folder is left in place for cleanup by hand (`git worktree remove PATH`, then `git branch -d BRANCH`).

Both clients show a child's tool calls as a labelled `child ID` group, or under the open `agent` call in the rare case that exactly one child's call comes while that call still runs (children are never tied to a call by guesswork, and overlapping call ids of two children stay apart); a child's approval prompt names its child, with the child's cost in the usage line the server sums into the turn and session. A queued, delivered, parked or woken message reads as who answered (`child ID answered`, or `extension answered` for an extension's wake, which is also how a child's answer arrives, its text naming the child's id), never as typed input. A replay from the history shows the same call groups, but a wake's text there still reads as a user message: the file keeps no provenance for it.

Each task works in the session's folder unless it names `cwd` (an existing folder; a relative one resolves against the session's folder) or `worktree` (`{}` for a worktree on the session's own commit, or `{"base_ref": "REF"}` for a branch, tag or commit): a fresh `finn/SLUG` branch under `.finn/worktrees` of the session's repository, one per writer, which the answer names (`worktree: PATH (branch NAME)`, or `cwd: PATH` for an explicit folder). A worktree starts only in a repository your [trusted folders](config.md#trusted-folders) cover (by default every folder; with `require_trust`, those of `FINN_TRUSTED_DIRS`): a checkout can run what the repository carries, so an untrusted repository allocates nothing, and a child never gains trust its parent lacks. A rejected folder or ref starts nothing and leaves nothing behind; a confined session keeps a confined child and never moves under a trusted one. A worktree isolates the Git changes, not the operating system access (see [What rules cannot do](security.md#what-rules-cannot-do)). Nothing merges or deletes a worktree's unmerged work: not a stop, a failure, a restart or a delete of the child. Removing one is explicit and by hand once its work is merged or gone: `git worktree remove PATH`, then `git branch -d BRANCH`.

A task or follow-up with `deliverable: true` saves the child's whole answer as a Markdown deliverable in the session: the result carries a `[deliverable: ID]` reference with a bounded preview, and `read_tool_output` reads the whole answer back by that ID, also after the child is gone. The reference comes in the answer's wake, stays after the child's deletion and a server restart, and reads only in its own session. It shares the session's artifact limits (at most 1 MiB and 256 artifacts); a partial answer saves under its timeout head, and a write failure answers with a failure note and no reference.

## Profiles

A profile decides which tools the model of a session sees. Pick one for a new session with `--profile NAME`, or change it with `/profile NAME` between turns (`/profile` alone lists them, and Shift+Tab in `finn` goes to the next one; while a turn runs the change is refused). The session keeps its profile across a restart, a `/tree` move and a fork. There are two built in:

- `build`, the default: every tool;
- `plan`: `read_file`, `read_tool_output`, `glob`, `grep`, `todo_write` and `activate_skill`, with a note in the system prompt to change nothing. No `bash`, no writes, no MCP tools.

A profile is a file `NAME.md` in `~/.config/finn/profiles/` (`$XDG_CONFIG_HOME/finn/profiles/`), or in `.finn/profiles/` of a [trusted](config.md#trusted-folders) project, which wins over yours. A file named `build.md` or `plan.md` replaces the built-in one, so a trusted project may replace `plan`; a project file that replaces a profile is a warning the clients show. NAME is lowercase letters, digits, `-` and `_`: another `.md` file there (a `README.md`, a link out of the folder) is skipped with a warning.

```markdown
---
description: Reads and plans, changes nothing
tools_allow: [read_file, grep, glob, todo_write, "mcp__github__*"]
model: anthropic/claude-sonnet-4-5
thinking: high
---
Plan the change. Do not edit files.
```

- `description` says what the profile is for.
- `tools_allow` shows only the tools it names, and `tools_deny` all but those; set one of them, or neither for every tool. A `*` matches any text, so `mcp__github__*` covers one MCP server. An empty `tools_allow` shows no tool, with a warning.
- `model` (`[PROVIDER/]NAME`) and `thinking` (`low`, `medium`, `high` or `default`) change the session's model and thinking level when the profile is chosen; a `--model`, `--provider` or `/model` given then wins, and a later profile without them keeps the session's. A project's profile stays on the session's provider: its whole `model` is a model name there.
- The text after the front matter goes after the system prompt.

A file that does not load (an unknown key, both lists) fails only its own name: choosing it is an error with the file and the key, and the server warns about it when it starts. A name in a list that no tool has is a warning the clients show. A saved session whose profile is gone or broken stays closed: it shows no tool and refuses its turns. It opens again with `/profile NAME`, or on a restart once the file is back and loads.

A profile only hides tools from the model: a call to a hidden one is refused, and the [approval rules](security.md) still decide on the calls of the tools it shows. A profile never allows what a rule denies. A `!command` you type is yours: a profile does not limit it.

## The session folder

The file tools reach any path the server can: `read_file`, `write_file`, `edit_file`, `apply_patch`, `glob` and `grep` take a path in any folder, as `bash` does. A relative path starts at the session folder. The [deny and ask rules](security.md#rules) apply to every path. With the approvals on, a path outside the session folder asks, as it does for `bash` ([why and how to allow it](security.md#what-asks)), and the accept-edits mode runs only the writes inside the folder.

To keep the file tools in the session folder, set `confine_files` to `true` in your [config file](config.md), or `FINN_CONFINE_FILES=1` for the server, or type `/confine on` in a session (`/confine off` undoes it, `/confine` shows it; it lasts until the server restarts). Then a path whose real path is outside the folder is refused, also through a `..` or a link, and `read_file` also reads the files of a skill the session can load. `glob` and `grep` never follow a link either way. A `glob` or `grep` that starts outside the folder (it may be `/`) stops after 5 seconds, 10000 files or 32 levels with a note, skips `/proc`, `/sys` and `/dev`, and leaves out the files a deny rule of `read_file` hides.

An `apply_patch` call is checked whole before any file changes. When a step fails, every file goes back as it was.

## bash

`bash` runs the command in its own process group, in the session folder, with no input. It times out after 2 minutes by default (`timeout_ms`, at most 10 minutes), and its output is cut at 1 MiB.

The command gets only a few variables of the server's environment (`PATH`, `HOME`, `USER`, `LANG`, `TERM`, `TMPDIR`, `SHELL` and some more), so the keys of your providers are not in it.

Bash is not a sandbox. The command runs as you, and can do what you can:

- It can still read the server's environment, keys included: `/proc/$PPID/environ` shows it to a process of the same user.
- A timeout or a stop kills the process group; a command that leaves it (`setsid`) outlives them.
- The paths a call names are checked before it runs, not while it runs.

To keep the model in, run Finn in a container or a sandbox ([Approvals and security](security.md)).

## Code mode

Code mode is on by default: the `run_script` tool, where the model writes a short Python script that calls the tools as plain functions (`read_file(path="a.txt")`). The script runs in [Monty](https://github.com/pydantic/monty), pydantic's Python sandbox. Each call from the script goes through the same checks and approvals as a direct call; a denied call raises `PermissionError`. Only what the script prints and its last value go back to the model.

The Monty worker is `FINN_MONTY` (a Monty 1.6.0 binary you trust: its hash is not checked), else the pinned Monty 1.6.0, fetched from PyPI at the first script (never at start) into `~/.cache/finn` with its sha256 checked. Where no Monty is pinned for the machine and `FINN_MONTY` is not set, `run_script` is not offered. The worker runs once (`--version`) before it is kept: one that cannot run here (a musl system, say) is not installed. A failed fetch is not tried again for 10 minutes. The cached worker is used only while `~/.cache/finn` and its `monty-1.6.0` folder are yours, no one else can write them, and the worker is a file, not a link. The worker runs with an empty environment, so it never sees your API keys.

`finn --no-codemode` (also `finn chat`, `finn serve` and `finn server start` or `restart`) or `FINN_CODE_MODE=0` turns code mode off. It is set when the server starts: when the running server's code mode is not the one you ask for, the client says so in one line, and `finn server restart` (with `--no-codemode` to turn it off) applies it.
