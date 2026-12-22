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
| `question` | ask the user, with options to pick, and [wait for the answer](cli.md#answer-a-question); not in a subagent, nor with [`questions`](config.md) off |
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
- **HTML** comes as compact text (`processor_used` is `html_compact`): one line for each element that means something, indented by depth. Links keep their targets (`a "Docs" /docs`), forms their action and method, inputs their type and name, tables become rows of pipes, and `pre` keeps its lines. Scripts, styles, SVG, comments, hidden elements, classes and other attributes are dropped.
- **Hidden text** is only what has `hidden`, `aria-hidden="true"`, or `display:none` or `visibility:hidden` in `style`. Text hidden in another way (off-screen, by color, by a class) is read. The compact text is untrusted, like any page, but it cannot add a line of its own through an attribute or a `pre`.
- **A page that is too much** (over 512,000 characters or 5 seconds), fails or gives no text comes as plain text (`plain`), with the markup in it. Plain text has its whitespace normalized, and JSON comes as it is (`none`).
- A header name must be an HTTP token and a value has no control character; `Host`, `Content-Length`, `Transfer-Encoding` and `Connection` are the client's.
- With the approvals on it asks, showing the method, the URL, the headers and the body, and a rule matches its URL whatever the method: `allow web_fetch(https://docs.example.com/*)`. An answer for the session covers that call only. The `plan` profile does not show it. See [Approvals and security](security.md#what-asks).

## Sub-agents

The model can start subagents: child sessions that work on a task of their own, in parallel, and report back.

| Tool | What it does |
|---|---|
| `agent` | starts one subagent per task, and answers at once with their ids |
| `agent_send` | sends a follow-up message to a subagent |
| `agent_stop` | stops its turn (`stopped`, or `idle` when none runs) |
| `agent_list` | lists the [retained](#keep-a-subagent) ones |
| `agent_delete` | deletes one |

In a task, `agent` names the [profile](#profiles) that it runs, from the list in the tool's description; the session's own when empty. A profile whose provider is not set up is left out.

### The answer of a subagent

Every subagent runs in the background. Its answer wakes the session later as a message of its own: `NAME (provider/model): reason`, the text cut at 8000 characters, and the id (`[subagent ID]`).

When its turn failed or was cut, the message says why (a usage limit of its provider, say) and that the subagent is idle, before the last text it wrote.

A subagent stays open for follow-up after its answer, until `agent_delete` removes it, its parent goes, or the server restarts (a retained one stays).

### Send a follow-up

`agent_send` answers with the id at once, and the next answer wakes the session the same way.

- **To an idle subagent**, it starts a turn.
- **To one that works**, it queues into the turn, which reads it at its next step. It cancels nothing and takes no slot of the cap.
- **To a turn that a job's note started**, it takes the turn over: its answer wakes the session, and the timeout counts from the message on.
- **To a turn that is ending** after its timeout or a stop, it is refused. Send it again once that answer wakes the session.

Neither `agent` nor `agent_send` takes a `wait` field: a call that sends one is refused before anything starts.

### What a subagent may use

- It never shows more tools than its parent, and never the subagent tools.
- A user profile may name another provider. A project profile stays on the session's provider.
- The subagent tools are on by default. A profile hides them with `tools_deny: [agent, agent_send, agent_stop, agent_list, agent_delete]`, and `plan` never shows them.
- They are calls of the model itself: a `run_script` script cannot call them.

### Limits of subagents

| Setting | What |
|---|---|
| `FINN_SUBAGENTS_MAX` | how many of one session run at once; `0` for no cap |
| `FINN_SUBAGENT_TIMEOUT_MS` | how long a turn may run; `0` for no timeout |
| `FINN_DISCONNECT_GRACE_MS`, or `disconnect_grace_ms` in the config file | how long they run after the last client left (30 s); `0` turns it off |

**The cap.** A batch that does not fit is refused whole, before any starts. So is an `agent_send` that would start a turn.

**The timeout** is for the turn that a send started. A follow-up queued into a running turn keeps the deadline of that turn, and one that starts the next turn gets a new one. The answer then says `timed out after N ms`, with the part that there is.

### What stops a subagent

A `/stop` of the parent's turn does not: its subagents go on, with their timeouts. A turn of a subagent ends when it finishes, by its timeout, by `agent_stop` or `agent_delete`, when its parent goes away, or with `s` in the `/agents` dialog of `finn`.

**When every client leaves** for longer than the grace, the server stops the running subagents of the session, even when its own turn has finished. The parent's turn goes on, and the subagents stay open. Until a client is back:

- starting a subagent or sending to one is refused;
- an answer that would start a turn waits, and your next message takes it. Connecting alone does not. Notes of jobs and wakes of extensions start their turn as before.

The grace counts only from a client that leaves, so a session that no client has opened since the server loaded it has none. Work sent with `finn -p --detach` is exempt, with the subagents it starts, until their answers and the turns that those start are done.

### Keep a subagent

A task with `retain: true` keeps its subagent: its answers end with `[retained as ID]`. Its conversation stays on disk next to the parent's session file, out of the session list, until `agent_delete` removes it or the parent goes.

- `agent_list` gives the id, the state, the provider and model, the profile and the folder of each. The state is `idle`, `running`, or `interrupted (REASON)` when its last turn did not end as asked.
- `agent_send` resumes one with its context, also after a restart of the server. It is refused when the folder is gone, or when it would escape the confinement or trust of the parent.
- `agent_delete` stops its turn, then removes its file with its artifacts.

Only the session's own subagents can be named: any other id is refused as not found. A subagent keeps the tools that its parent's profile allowed when it started, also after a restart, so a later change never gives it more. A fork of it keeps neither the parent nor that limit.

A restart that cuts a retained child's turn ends it as `cancelled` in its file, with no tool call replayed and no new turn started; `agent_list` then marks it `interrupted (cancelled)`, and the resumed turn reaches the model with the conversation so far but without the unfinished call. A retained child in a worktree or folder of its own keeps working there across a restart, and deleting it never merges or removes unmerged work: its worktree or folder is left in place for cleanup by hand (`git worktree remove PATH`, then `git branch -d BRANCH`).

### Subagents on the screen

Both clients show the tool calls of a subagent as a group with the label `child ID`. When exactly one subagent calls while the `agent` call still runs, they show under that call. An approval prompt names the subagent that asks, and its cost is in the usage line of the turn and the session.

A message that a subagent or an extension sent reads as who answered (`child ID answered`, `extension answered`), never as text you typed. An answer to `agent` may come as an extension's, with the id in its text. After a reload, the calls show in the same groups, but such a message reads as yours, since the file does not say who sent it.

### Where a subagent works

Each task works in the session's folder, unless it names one of these:

- `cwd`: an existing folder; a relative one is from the session's folder.
- `worktree`: a new Git worktree, on a branch `finn/SLUG` under `.finn/worktrees` of the repository. `{}` starts from the session's commit, and `{"base_ref": "REF"}` from a branch, tag or commit. Each task gets its own.

The answer names the place: `worktree: PATH (branch NAME)`, or `cwd: PATH`. A folder or ref that is refused starts nothing and leaves nothing behind.

**Trust.** A checkout can run what the repository carries. So a worktree starts only in a repository that your [trusted folders](config.md#trusted-folders) cover: every folder by default, and those of `FINN_TRUSTED_DIRS` with `require_trust`. A subagent never gains trust that its parent lacks, and that of a confined session is confined too. A worktree isolates the Git changes, not what the commands can reach ([What rules cannot do](security.md#what-rules-cannot-do)).

**Cleaning up.** Finn never merges or deletes the work of a worktree, not even when the subagent is stopped or deleted. Once it is merged or not needed, remove it by hand:

```sh
git worktree remove PATH
git branch -d BRANCH
```

### Save the whole answer

A task or follow-up with `deliverable: true` saves the child's whole answer as a Markdown deliverable in the session: the result carries a `[deliverable: ID]` reference with a bounded preview, and `read_tool_output` reads the whole answer back by that ID, also after the child is gone. The reference comes in the answer's wake, stays after the child's deletion and a server restart, and reads only in its own session. It shares the session's artifact limits (at most 1 MiB and 256 artifacts); a partial answer saves under its timeout head, and a write failure answers with a failure note and no reference.

## Profiles

A profile decides which tools the model of a session sees. Pick one for a new session with `--profile NAME`, or change it with `/profile NAME` between turns (`/profile` alone lists them, and Shift+Tab in `finn` goes to the next one; while a turn runs the change is refused). The session keeps its profile across a restart, a `/tree` move and a fork. There are two built in:

- `build`, the default: every tool;
- `plan`: `read_file`, `read_tool_output`, `glob`, `grep`, `todo_write`, `activate_skill` and `question`, with a note in the system prompt to change nothing. No `bash`, no writes, no MCP tools.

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

To keep the file tools in the session folder, use one of these:

- `"confine_files": true` in your [config file](config.md);
- `FINN_CONFINE_FILES=1` for the server;
- `/confine on` in a session, until the server restarts (`/confine off` undoes it, `/confine` shows it).

Then a path whose real path is outside the folder is refused, also through a `..` or a link. `read_file` still reads the files of a skill that the session can load.

`glob` and `grep` never follow a link, confined or not. One that starts outside the folder (it may be `/`):

- stops after 5 seconds, 10000 files or 32 levels, with a note;
- skips `/proc`, `/sys` and `/dev`;
- leaves out the files that a deny rule of `read_file` hides.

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

The scripts run in Monty 1.6.0. Finn fetches it from PyPI at the first script, never at start, into `~/.cache/finn`, and checks its sha256. `FINN_MONTY` names a Monty 1.6.0 binary of your own instead; you must trust it, since its hash is not checked.

`run_script` is not offered when no Monty is pinned for the machine and `FINN_MONTY` is not set.

- The worker runs with an empty environment, so it never sees your API keys.
- It is tried once (`--version`) before it is kept. One that cannot run here (on a musl system, say) is not installed.
- A failed fetch is not tried again for 10 minutes.
- The cached worker is used only while `~/.cache/finn` and its `monty-1.6.0` folder are yours, no one else can write them, and the worker is a file, not a link.

`finn --no-codemode` (also `finn chat`, `finn serve` and `finn server start` or `restart`) or `FINN_CODE_MODE=0` turns code mode off. It is set when the server starts: when the running server's code mode is not the one you ask for, the client says so in one line, and `finn server restart` (with `--no-codemode` to turn it off) applies it.
