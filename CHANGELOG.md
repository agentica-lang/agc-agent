# Changelog

## [Unreleased]

- The stop of the server waits (up to a second) for the handlers of the sessions' watchers (`host.watch`), and cancels one that takes longer, so no handler outlives it.
- On the compat listener, `GET /api/event` tells each turn as it happens, as the OpenCode app's reducer builds it: a message per user message with its text, reasoning and tool calls as parts (`session.step.*`, `session.text.*`, `session.reasoning.*`, `session.tool.*`), `session.inbox.enqueued`, `delivered` and `cancelled` for the user messages of a turn (also the prompts of other clients, which the app shows with their text), a turn's cost as the sum of its calls, and a stopped or failed turn ends its open parts, so the stream and a read of the finished turn give the app the same message. A client that connects or reads in the middle of a turn gets the rest of it from the frames and the whole of it from the next read.
- On the compat listener, reasoning next to reasoning in a round is one part, and a call whose id an earlier call of the message already has (providers that send no call id give `call_0` to every round) is `call_0.1`, `call_0.2`, in the reads and in the events, since the app finds a tool part by its id.
- Extensions: `turn_started` carries `model`, `provider` and `messages` (the id and text of each user message the turn starts from), and `message_queued` carries `id`, the id of the user message.
- On the compat listener, the messages read what a round said before its calls before them (reasoning, text, call, text), as the app's events tell it, and not after the calls with the turn's answer. A history message of a call (`GET /v1/sessions/ID`) has `lead`, the text its round said before it, and a text that is only blank is no part of the answer and no lead.
- On the compat listener, the messages read while a turn runs (the list and one by id) give what the event stream has told of it, with the text, reasoning and calls so far in the order they came, so an app that connects or reads again in the middle of a turn ends with the same messages as one that watched it from the start; `GET /api/session/ID/inbox` lists the messages that wait, with their text.
- A turn that fails after the model streamed text keeps that text in the history and the session file, as a stopped turn does, and the next request to the model carries it as an assistant message.
- A round that a stop or a failure cut is read in the same order after a restart: the session file keeps, with its kept text, how many lines the round added and its thinking (`cut` of the `messages` record; an older Finn ignores it and shows the text after the call), also when a provider gives the first call of every round the same id or a subagent's lines come between them.
- On the compat listener, a message does not show the calls of a child session (a subagent), as in OpenCode, which shows them in the child's session: the parent's message has only the call that started the child.
- `session_renamed` reaches the session's watchers (`host.watch`) as well as the observers.
- The event stream of the compat listener ends a connection after the frames queued for it when the server stops.
- **Breaking:** Finn needs Agentica 0.45.2 or later, and CI and the bash library build use that release. Agentica 0.45 reserves the names `Derive` and `comptime`, which Finn does not use. Nothing changes for the user otherwise.
- On the compat listener, `GET /api/event` streams what happens to the sessions, so a chat opened in the OpenCode app follows another client's: `server.connected` first, a `: heartbeat` comment every 15 s, the `types` filter (a repeated key; a name that OpenCode 2.5.1 does not know, a comma list or a query that does not decode is its `400`; a `HEAD` gets the headers and no stream), `session.created`, `session.renamed` and `session.deleted` whichever client made the change (a fork made through `/v1` is not told), and for each turn `session.execution.started`, `session.usage.updated` and the end as `session.execution.succeeded`, `failed` or `interrupted`. The app makes the idle row of a turn's end from its event id by replacing `evt_` with `msg_`, so that event is `evt_` and the id of the last user message that the turn read (the one that began it, a message steered into it, or the last of those it started from together) without `msg_`, then `.idle`: the id of the idle row that a read gives; a message id that does not start with `msg_` is `msg_~` and the id for the app, in the reads and the events. The text of the turn comes in the next change. At most 64 streams are open (past that a `503` `ServiceUnavailableError`); a stream that falls 4096 events behind, that does not take a piece in 10 s, or that follows an observer that lost events, is closed and the app reads again, and the stop of the server ends every stream. Session events of subagents are not sent.
- Extensions: `turn_started` carries `message_id`, the id of the user message that began the turn (a wake's too, or the last of those it started from together), `message_delivered` carries `id`, the id of the user message it became, and observers get `session_renamed` (`{"id", "title"}`) when a session's title changes.
- On the compat listener the app can chat: `POST /api/session` (the app's own `ses_` id, idempotent, with `title` and `location`), `POST /api/session/ID/prompt` (the app's `msg_` id, idempotent; the same id in another session is OpenCode's `409`; the turn is detached, so closing the phone does not stop it), `POST /api/session/ID/interrupt` (`{"interrupted": false}` when nothing runs), `PATCH` (the title) and `DELETE` of a session (a running turn is stopped first), and `POST` of `agent` and `model` for the models Finn offers. Every write needs the password, `Content-Type: application/json` and an allowed `Origin` (a form or `text/plain` post from a web page is refused), and what Finn cannot do (files, agents and skills in a prompt, `resume: false`, `parentID`, permissions, archiving, another agent or model) answers a typed `400`. Compaction and forking are not served. A text that is only blanks, a relative `location.directory` and a title that `PATCH` would refuse are refused before the session exists, and a stopping server answers `503` to a create and a prompt, as `/v1` does. The ids of a prompt belong to the live session that sent it, 10,000 at most.
- A turn that is stopped keeps the text it had streamed: it stays in the history and the session file, so `/v1`, the TUI, the CLI, the web UI and the compat reads show it, also after a restart, and the next request to the model carries it as an assistant message (a tool call or thinking of the cut round is not kept).
- Every user message has an id kept in the session file (the client's `id` in `POST /v1/sessions/ID/messages`, else one the server makes), and the same id sent twice to a session starts one turn; `POST /v1/sessions` takes an `id` for the session (letters of any case, digits, `_`, `-`), and an id that exists answers `200` with that session, or `409` when the profile differs, when only the case differs from another session's id, or when it is a child's. On the compat listener an id that starts with `ses_` is its own and every other id has a distinct one. `PATCH /v1/sessions/ID` takes a `title`, and `/rename TITLE` in `finn` and `finn chat` sets it: the lists show it in place of the first message, and a restart, a fork and a compaction keep it. On the compat listener, a user message has its own id, a reply's and an idle row's are made from it, and a message sent into a running turn no longer ends the execution before it with an `idle` row.
- On the compat listener, messages read as OpenCode 2.5.1 writes them: a turn's assistant message ends with its `finish` and carries `time.completed` once the turn is over, a tool part has the id of its call, the app's tool name (`shell`, `read`, `write`, `edit`, `glob`, `grep`, `patch`, `webfetch`) and its command, path or URL as input where Finn's summary names it, a failed tool has the error type `tool.execution`, a stopped turn is `finish: error` with an `aborted` error, each finished turn is followed by an `idle` row (`succeeded`, `failed` or `interrupted`), and the session detail carries the `outcome` of its last turn; the user message, text and reasoning parts no longer carry the extra `sessionID` and part ids. `GET /api/session/ID/message/ID` (a missing message answers `MessageNotFoundError`) and `GET /api/session/ID/inbox` (always empty) are new, and a CORS preflight from an allowed origin reflects the `Access-Control-Request-Headers` it asks for (a plain list of header names only) with `Vary` set.
- A transport timeout that cuts a streamed call's body is a network failure, retried with backoff only while nothing reached the client, so a partial reply is never duplicated.
- The exact TUI output rate is shown only for calls with at least one second of measured output, avoiding extreme readings from very short calls.
- When a provider reports reasoning tokens apart, the TUI rate is the answer's alone if the answer lasted at least a second, and the whole output rate otherwise (new `call_answer`, `call_reasoning`, `answer_ms` and `reasoning_ms` in `usage`); the live estimate now takes the last second streamed, or since the first piece when nothing falls outside it, instead of the whole call so far.

- `agent_send` to a subagent whose turn runs is no longer refused for retained children: the message queues into the child's turn like a user message landing mid-turn, is delivered at its next step boundary steering the running turn without cancelling it, and takes no cap slot (`agent_stop` remains the interrupt). It runs under that turn's timeout deadline; a turn the parent did not start (a job note's), or the next turn the message starts when it lands as the turn ends, gets a full timeout of its own.
- A session that had a client attached and then has none for at least `FINN_DISCONNECT_GRACE_MS` (default 30 s, `disconnect_grace_ms` in the config file; 0 disables) now has its running subagent turns stopped by the server: the parent turn itself continues, the children stay open (retained history preserved), and starting a subagent or sending to one is refused until a client reconnects. A subagent's answer that would start a turn past the grace parks until the next user message (a reconnect alone does not resume it); detached work (`finn -p --detach`) is exempt while its turn runs, and so are the subagents it reaches and their answers. The grace counts only from a client leaving: a session no client has attached to since the server loaded it is not subject to it.
- `POST /v1/sessions/ID/messages` takes `"detach": true` for detached work, which `finn -p --detach` sends; a message without it is never detached work.
- A subagent's answer now wakes its parent with the source `child:ID` instead of `extension`, so clients show which subagent answered.
- The TUI shows running jobs above the prompt with command previews instead of a footer count, and shows each running subagent's model alongside its profile.

- `/login chatgpt` and `finn login chatgpt` now show a dialog. Press `c` to copy the device code with your configured clipboard, or `Esc` to stop waiting locally.

- In `finn`, `/jobs` lists background jobs in the side panel. Read their output with Enter or kill a running job with Delete then `y`.

- Finn refreshes the ChatGPT model list at server startup and every six hours. Use `/model refresh` to check for new models immediately without signing in again.

- Background jobs: `bash` with `background: true` returns a job id at once and runs with no time limit (unless `timeout_ms` is given) in its own process group, its output in a file in the state folder; the new `job` tool lists the session's jobs, reads their output (from an offset, only the new part), waits for one (timing out leaves it running) and kills its whole process group. Completion notes survive a restart and are delivered once, including after a turn stops. Ephemeral subagents cannot start background jobs. Stopping the server stops its jobs; a restart lists unfinished jobs as lost with their output kept, and deleting a session removes its files. The `bash` description now gives the default timeout (2 minutes) beside the maximum (10).

- The ChatGPT provider now requests the Codex 0.177.4 model catalog.

- The signed-in `/webui` page is now the minimal app: session list and creation, a session's history, a composer that sends turns and disables while one runs, the live event stream (text and thinking deltas, tool blocks, errors, usage, stop reason), Stop for a running turn, and approval requests answered Approve/Deny over the existing approval route — all with the web cookie, all text rendered escaped. No settings, branch/tree, shell or compaction controls yet.

- The server binds `host` (`FINN_HOST`, `finn serve --host`, else `127.0.0.1`) and serves the web UI at `/webui` behind an HTTPS-only gate: password login against `webui-users.json` (re-read at every attempt; unknown user and wrong password get the same `401`) sets an `HttpOnly; Secure; SameSite=Lax` session cookie (7 days, in memory only) that the protocol routes also accept, `POST /webui/logout` forgets it, and `GET /webui` is the login form (the app itself follows in a later phase). The page, login and cookie auth refuse `403` without HTTPS — with a loopback bind, exactly one `X-Forwarded-Proto: https` from a TLS terminator counts; a non-loopback bind is an explicit operator choice and leaves the web UI refusing until Bond has a TLS listener. Bearer-token clients are unchanged.

- `finn user add|passwd|list|remove NAME` manages the users of the web UI login in `webui-users.json` beside the config file (mode 0600, written whole in one step; a broken file is refused, never overwritten): passwords are asked twice, hidden, and never an argument (`--password-stdin` reads the two lines from stdin, for scripts), kept only as scrypt hashes from the `password` package, with a random UUIDv4 `user_id` minted at creation; `list` prints the names only, sorted. The commands are offline: no server needs to run.

- A call the provider fails inside its stream (`server_error`, `overloaded_error` and the like, on every wire) is tried again with the waits of a failed request, but only while nothing of its answer reached you: no text, thinking or tool call delta; a failure after output has streamed still ends the turn. The retry is configurable in the user's config file (`tries`, `retry_base_ms`, `retry_max_ms`, `retry_after_max_ms`) and by the variables `FINN_TRIES`, `FINN_RETRY_BASE_MS`, `FINN_RETRY_MAX_MS` and `FINN_RETRY_AFTER_MAX_MS` over it; `tries` 1 turns it off.

- With `FINN_COMPAT_PASSWORD` set, the server also opens an opt-in listener compatible with the OpenCode app (`FINN_COMPAT_PORT`, default 4096; `FINN_COMPAT_HOST`): Basic auth with user `opencode` answers `GET /api/info`, the session, message, model, provider, agent, location, project and config reads, and OpenCode-shaped errors for the rest of `/api/*` for now; `FINN_COMPAT_CORS` adds allowed origins. Without the password nothing changes.
- On the compat listener, `GET /api/model/default` now resolves against the provider and model last picked, a read that names a location only answers that folder's sessions, messages carry `sessionID` and their text and reasoning parts carry ids, list cursors carry explicit nulls, and with no model offered the default-model read answers a not-found error instead of a location without data.
- When no model is named for the server's provider, a new session (and its turns) now takes the first model that provider lists right away, instead of keeping Finn's `default` sentinel as the session's model; the sentinel is still never offered to a client as a model.
- On the compat listener, a session's detail and message times now carry its real last-update time instead of 0, a forged list cursor answers `InvalidCursorError` instead of a server error, a named location is matched canonically (a trailing slash or symlinked spelling finds that folder's sessions, and a repeated `x-opencode-directory` header takes its first value), and the session list and detail name the same resolved model as its messages.
- The automatic compaction is fully configurable, and its default percent is now 95 % of the model's window instead of 80 %: `FINN_COMPACT_PERCENT` (or `"compact_percent"` in the user's config file, with the variable over it) sets the percent, from 1 to 100, and `FINN_COMPACT_AT=400000` (or `"compact_at"`, likewise) folds the history past that fixed context, even when the provider does not give the window; a fixed context past the window itself does not count, and the percent limits instead.

- When the provider refuses a request as too long (HTTP 413, or its context-overflow error), Finn folds the history into a summary and asks again, once per turn, so a long session goes on without `/compact`; if the second request is refused too, or there is nothing to fold, the turn ends with an error that suggests `/compact` or `/tree`. A refusal after text was streamed is not retried.
- **Breaking:** Finn needs Agentica 0.42.1 or later: 0.42 gives an actor message an `Actor.Reply` in place of a `Channel`, and Finn moves to `http-client` 0.9.0, `mcp` 0.5.0 and `web-fetch` 0.5.0, which follow it. Nothing else changes for the user.
- In `finn` (TUI), the transcript no longer jumps to the end while the answer streams if you scrolled up: the view stays on its rows and follows the stream only at the end. A `↓ new messages` button shows over the last row while the view is above the end, and a click on it, or End on an empty prompt, goes back to the end and follows again; Home goes to the first row. The wheel and PgUp no longer scroll past the first row.
- In `finn`, the `/mcp` tools view lists tool names only, one row each with a cursor (the title counts them), and Enter on a tool shows its description; `?` in `/mcp` opens a popup with the panel's keys, and the title and footer show only `? keys`. The popup is centered, holds every key and closes with Esc or `q`; a tool's description and the popup are drawn as Markdown, as the transcript draws it.
- The MCP client is the `mcp` package of agentica-lang/packages (`mcp-0.4.1`) and the `mcp/` folder is gone. It speaks MCP 2025-11-25, 2025-06-18 and 2025-03-26, and also accepts 2024-11-05, on stdio and over streamable HTTP (HTTP used to take only 2025-06-18); a server on another version is left out with a warning. The old HTTP+SSE transport is not spoken, as before. Finn still names itself `finn` to the servers.
- The packages pin `sse` and each other at a tag with the Agentica 0.40 layout (`src/`), so a program that depends on `llm` imports `sse` with no override.
- `finn -p TASK --json` writes JSON lines on stdout: the session id as soon as the session opens, then a result with the final answer, the stop reason, the turn's usage and the exit status, so another program can drive Finn; the text goes to stderr.
- `finn -p TASK --detach` exits once the server took the task: with `--session ID` on a running turn, it queues the message into that turn (read after its running tool call), so another program can steer a session while a `finn -p` follows it.
- **Breaking:** subagents always run in the background: `agent` and `agent_send` take no `wait` (a call that sends it, true or false, is refused before any child starts or resumes), answer at once with the ids, and each answer wakes the session as a message of its own that ends with the child's id (`[subagent ID]`, or `[retained as ID]` for a retained child). A child is no longer deleted after its answer: it stays open for `agent_send` until `agent_delete`, its parent or a restart removes it. Since every child now runs in the background, `/stop` no longer reaches the children the parent started once its turn is over: a `/stop` of the parent reaches them only while its turn runs, so stop a child of an idle parent with `agent_stop` (or `s` in `/agents`). `FINN_SUBAGENTS_MAX` now also counts an `agent_send` that starts a turn on an idle child that is not retained.
- `FINN_SUBAGENT_TIMEOUT_MS` also stops a background subagent's turn: only the turn its send started (a follow-up queued into a running turn keeps that turn's deadline), which wakes the session once with `timed out after N ms` and the part of the answer there is. The system prompt teaches the model to delegate with `agent` and `agent_send` in the background, never through an external agent program, and to ask before it switches to a different model.
- **Breaking:** every folder is trusted by default: a session loads its repository's own `.finn/` rules, commands, profiles and MCP servers and its skills, and a subagent's worktree starts there, without `FINN_TRUSTED_DIRS`. A `FINN_TRUSTED_DIRS` alone no longer limits anything (the server warns that it ignores it): `"require_trust": true` in the config file, or `FINN_REQUIRE_TRUST=1`, brings back the old behavior with your list. A project's `.finn/config.json` rules no longer win over yours: its `allow` and `ask` rules come before the defaults, Finn's denies of its key files and your rules, and its deny rules after them (so its own `allow` no longer lifts its own `deny`); a broken one is ignored with a warning, even in a trusted folder.
- The prompt of `finn` shows the terminal's own cursor on its cell (it blinks when the terminal is set to), and a dialog or the approval panel that takes the keyboard hides it.
- **Breaking:** Finn needs Agentica 0.40.0 or later: the public module of each package (`sse`, `llm`, `mcp`, `protocol`, `monty`, `bash`, `client`, `core`) moved into its `src/` folder, as Agentica 0.40 resolves `pkg/NAME/x` only to `src/x.agc` when a package has a `src/`; the imports `pkg/NAME/NAME` are the same. Agentica 0.40 has no pool of connections, so the HTTP calls with a method and headers read their answer whole through `HTTP.open`. Dependencies: bond 0.16.0, agentica-tui 0.2.0, grammy 0.2.0, http-client 0.7.0 and web-fetch 0.2.0.
- The `web_fetch` tool now runs on the `web-fetch` package, on `http-client`, with the same limits, compaction and error codes.
- First start on macOS (and other systems without `/proc/self/cmdline`) no longer fails with `filesystem: path does not refer to a regular file`: the default server command falls back to `System.program_name()` and `AGENTICA` (or `agentica` on `PATH`).
- `finn status`, `finn start`, `finn stop`, `finn restart`, and `finn logs` now dispatch to `finn server ...`, and passing a server action directly to `finn chat` or `tui_client` suggests `finn server ACTION`.

- In `finn` (TUI), child subagent tool calls no longer clutter the main transcript (child approval prompts still appear on the parent's screen, labelled by child), a fixed line directly above the prompt lists running subagents while any are running, and `/agents` (or `F4`) opens a modal roster with each child's state, model, profile, place and retention, `Enter` for a read-only child transcript view, and `s` (with confirmation) to stop a running child.

- An `agent` task with `retain: true` keeps its child as a retained subagent: the child's conversation stays on disk next to the parent's session file, out of the session list, until `agent_delete` removes it or the parent goes. `agent_list` names each retained child with its id, state (`idle`, `running`, or `interrupted (REASON)`), provider/model, profile and folder; `agent_send` resumes one with its prior context, also after a server restart; `agent_delete` stops its turn first and removes its file with its artifacts, and only the session's own children list, resume and delete. A restart that cuts a retained child's turn ends it as `cancelled` with no tool call replayed and no new turn started, and the resumed turn reaches the model with the conversation so far but without the unfinished call. A child keeps the parent's effective profile as its tool ceiling when it starts, so a later change of the parent's profile never widens it, also across a restart; a fork keeps neither the parent nor the ceiling. The subagent tools stay calls of the model itself: `agent_list` and `agent_delete` join `agent`, `agent_send` and `agent_stop` in what profiles, children, `plan` and `run_script` never show.

- An `agent` task or `agent_send` follow-up with `deliverable: true` saves the child's whole answer as a Markdown deliverable in the parent session: the result carries a stable `[deliverable: ID]` reference with a bounded preview instead of the whole text, and `read_tool_output` reads the whole answer back by that ID. The reference is only answered after the save, so the wake's reference always reads back; a partial answer saves under its timeout head, and a write failure answers with a failure note and no reference. The deliverable stays after the child is deleted and after a server restart, under the session's own artifact size limit, quota and cleanup, and no sibling or stranger can read it.

- A managed worktree also refuses to start when its repository's Git configuration cannot be inspected (fail closed, with the reason named), and a verified worktree must sit strictly under `.finn/worktrees`; a child whose confinement update fails is now removed with its cleanup result reported instead of silently left behind.
- `agent` tasks take an optional `cwd` (an existing folder; a relative one resolves against the session's folder) or `worktree` (`{}` on the session's own commit, or `{"base_ref": "REF"}` on a branch, tag or commit): a managed Git worktree with a distinct branch and directory per writer under `.finn/worktrees`, whose path and branch the answer names. The default stays the session's folder; a rejected folder or ref starts nothing and leaves nothing behind, a confined parent keeps a confined child and an untrusted session never moves under a trusted folder, and nothing merges or deletes unmerged work on stop, failure, restart or delete. A worktree starts only in an explicitly trusted repository (a checkout can run what the repository carries), its Git calls ignore the ambient configuration with hooks and the filesystem monitor disabled, and a repository with a checkout filter allocates nothing. Removing a worktree is explicit and by hand (`git worktree remove PATH`, then `git branch -d BRANCH`); a worktree isolates the Git changes, not the operating system access.

- Both clients show a child's tool calls under the open `agent` call, or as a labelled `child ID` group when concurrent or async children cannot be tied to one call; overlapping call ids of two children stay apart, and a child's approval prompt names its child while the routed id stays the approval's own. A queued, delivered, parked or woken message reads as who answered, never as typed input; an async child's answer arrives as an `extension` wake and is labelled so, never attributed from its text. The footer cost already covers the children's calls, summed by the server; a replay from the history shows the same call groups, but a wake's text there still reads as a user message, since the file keeps no provenance for it.
- `agent`, `agent_send` and `agent_stop` start and drive subagents over the session's handle: one child session per task with its own provider, model and profile, ids at once and each answer as a wake of its own (cut at 8000 characters), a roster of the set-up profiles, user profiles that may cross providers and project profiles that stay, on by default and hidden by `tools_deny` (never in `plan`, `run_script`, or on a child), with `FINN_SUBAGENTS_MAX` (0 for no cap; a batch that does not fit starts nothing) and `FINN_SUBAGENT_TIMEOUT_MS` (0 for no timeout); a stop of the parent's running turn stops the children's turns too, and they stay open for follow-up until they are deleted or the parent goes.
- A child's approval id names its owner (`SESSION:aN`), so concurrent siblings and their parent never share an id: the parent's route answers a child's ask directly by its owner, never by first match, and a bare id only ever answers its own session. The parent's snapshot lists the children's pending asks with their owners, and a child's cost adds to the parent's turn sum only while the parent has a running turn (the session sums stay exact).
- A child's tool calls, approvals and usage reach its parent's stream with the child's id (`session`), saved in the parent's file and replayed with it; the child's text and thinking never do. A child's approval is answered on the parent's route, which reaches only the parent's own approvals and its children's. The parent's session allows count for the child, but its accept-edits mode does not, a child's asks wait while a client watches the parent, and the child's cost adds to the parent's turn and session sums while the parent keeps its own context.
- `turn_started` and `message_queued` carry who sent the message when the user did not (`source`: a child session's answer or an extension), and `tool_started`, `tool_finished`, `approval_requested` and `usage` carry the child session whose call it is (`session`).
- Extension tools can start child sessions on any configured provider, send to them, and watch, stop and delete them (`Core.Host`); a child takes its parent's provider, model and profile unless told otherwise, never shows more tools than its parent, and stays in memory and out of the session list.
- `Core.Host.send` to the session itself wakes it, and a child wakes its parent the same way (`child:ID` for a child's answer, `extension` otherwise); only a wake that starts a turn counts toward `FINN_WAKES_MAX` (100 per user message, 0 for no cap), past the cap or after a user stop a wake parks for the next user message (an empty `turn_id`), which takes parked wakes before its own and resets the count, so no watcher restarts a stopped parent. A stop that stops nothing leaves the wake window as it was. Parked wakes survive a restart and are taken exactly once, in order with the next user message (after a shell's output, if any); they stay with the session across a branch (a crash before the next user message no longer loses them, and moving back never brings back a consumed one) and stay out of forks and copies; the wake count and the stop window restart with the server, a wake during a shell or compaction is refused as `session.busy`, and a child may wake itself.
- A session can switch from OpenAI Responses to Chat Completions or Anthropic after `apply_patch`: Finn replays the old call and result in a compatible format, without offering or rerunning the patch.
- Large tool results, including errors, are saved as private session artifacts with a preview and paginated readback. Finn sets no limit of its own on the size of a model request, so a long session no longer stops at 1 MiB: when the provider refuses a request as too large (HTTP 413), Finn shortens tool results from both new and resumed sessions and tries again without rerunning the tools.
- OpenAI-format providers no longer fail with HTTP 400 on a tool with an `Int` or `UInt64` field: its 64-bit bounds are left out of the schema they get.
- `web_fetch` fetches an `http://` or `https://` URL for the model, as minibot's `http_request` does, but for public addresses only: the host is resolved, every address that is not public is refused (`web_fetch_private_address`), and the connection goes to the address that was checked. It asks for approval, follows no redirect, cuts the body at 16384 bytes, and gives HTML as compact text that keeps links, forms and tables (read in a task with a time limit and an input cap; a page that exceeds them comes as plain text).
- The cap (`FINN_SUBAGENTS_MAX`) counts children with a running turn, so a stopped child frees its slot at once; a follow-up keeps the profile's display name instead of showing the child id. An async answer that finishes before the call registers it still wakes the session exactly once with the headed answer, instead of failing the call (`the subagent ended before its turn started`) or losing the answer: the send records the turn it accepted and reconciles the finish from its snapshot, so a finish that lands early wakes nothing on its own, a late or duplicate turn never wakes and never hides the live turn from the cap, with no turn or wake left behind. A finish racing the reconciling send wakes exactly once through a per-child claim.

## [finn-20261126095207] - 2026-11-26

- A turn stops after 500 tool rounds (stop reason `max_rounds`, 50 before), and the loop guard also catches a cycle of two or three tool rounds that repeats three times in a row, not only three identical rounds.
- Finn needs Agentica 0.39.0: the pinned release, the `agentica` versions of the packages and the CI are updated, `monty` reads and writes frames and floats with the sized types of 0.38, `tui_client` builds on agentica-tui at the commit that renames its `Term`, and the `Terminal` import alias is `Tty`.
- `/mcp` opens a centered dialog that keeps the session visible around it and owns the keyboard until dismissed.
- The full-screen transcript renders Markdown pipe tables with aligned columns, styled headers and wrapping within each cell.
- Finn reuses HTTP connections for model provider requests and accepts gzip and deflate model lists.
- `FINN_THEME` (or `theme.html` next to the config file) styles the full screen: its `<style>` blocks name the theme regions (`.transcript-user`, `.panel-selected`, ...).
- User messages in the transcript draw on a subtle tinted background, so they read apart from the assistant's; CSS `.transcript-user` tunes it.
- The `/mcp` tools view, `/help` and `/shortcuts` list one entry per line with air between them and the names in bold (CSS `.panel-text` and `.panel-head` style them).
- Model provider calls to an `https://` API use HTTP/2 (negotiated with ALPN) on http-client 0.5.0, whose streams a session reads piece by piece; one whose peer does not negotiate `h2` falls back to HTTP/1.1 and stays there, a plain `http://` provider keeps HTTP/1.1, and `FINN_HTTP2=0` keeps HTTP/1.1 to every provider.
- `/reload` applies updated approval rules even if saving the updated session prompt fails.
- An MCP server that a request starts (a call, or a `/mcp` listing) is charged to `start_ms`, so the request still gets its whole `timeout_ms`; before, the start ate the request's budget and a slow server failed every call (and made the restart of a hung server flaky).
- Reopening an expired MCP HTTP session no longer waits past the original request deadline.
- Skills now default to `.finn/skills` only. Configure extra user and trusted-project paths with `skills` in `config.json`. Existing sessions pick up path changes on reload or resume.
- The full-screen status row shows the remaining ChatGPT five-hour and seven-day quota (`5h 62% · 7d 80%`) in ChatGPT sessions, and drops it first on a narrow row.
- `status_line` in the config file chooses and orders the segments of the full-screen status row; `/reload` applies it.
- Agentica extensions can add named status line segments with `Core.add_status_segment`.
- The full screen draws its banner through the shared notice component and the prompt's cursor row through the shared input-row component, with no visual change.
- The full screen draws its side panel edge through the shared sidebar segments, with no visual change.
- `.footer-status-<segment>` in the theme file styles one named segment of the full-screen status row (`state`, `usage`, `rate`, `hints`, `model`, `chatgpt.quota` or an extension's name, lowercased with its dots kept); `.footer-status` stays the base for the filler, the separators and any segment no rule names, so a file without segment rules looks as before.
- The full screen runs on agentica-tui 0.1.0, written in Agentica alone: no native termbox library is loaded, so there is no C code under the TUI. It draws on standard input and output, which must both be terminals, and reads SGR mouse reports only; a terminal that does not answer the status request of `ESC [ 5 n` delays the exit or the editor by half a second.
- `opencode-go` sends each model to the API that models.dev gives it (chat completions, OpenAI Responses or Anthropic Messages), so `/model` lists the Claude and GPT models of OpenCode Go too; models with another API (Google) stay hidden.
- A message sent while a turn runs shows above the prompt until the turn reads it, then moves into the transcript as a user message; the server sends a new `message_delivered` event when it does, and `finn chat` prints `[delivered]`.
### Changed

- The ChatGPT provider asks for the model catalog of Codex 0.171.0, which lists GPT-6.2 Sol and the other new models of your plan.

## [finn-20261119135800] - 2026-11-19

### Fixed

- `POST /v1/mcp/NAME/reconnect` answers `409` (`mcp.starting`) when the servers end while the new client starts, and not a connected server.

### Added

- `finn` and `finn chat` on a terminal ask `Restart it and go on? [Y/n]` when the server runs another version of Finn, instead of stopping (`[y/N]` and the running turns named while turns run); `--restart` or `FINN_RESTART=1` answers yes without asking.
- In `finn`, `/shortcuts` opens the side panel with every key in effect, one row each, with the ones your `keys` map sets and the keys of the `/mcp` panel; `/help` no longer ends with the keys.
- In `finn`, `/mcp` is a panel with a cursor: Up and Down (or `j` and `k`) move it, `r` reconnects the server under it, `t` or Enter lists its tools, `l` shows the end of its log, Esc goes back. The keys work only while the panel has the focus (F6). The server has `GET /v1/mcp/NAME/log`. The panel scrolls with the cursor and gives its keys up while the prompt has text.

### Changed

- Finn needs Agentica 0.35.0: the pinned release, the `agentica` versions of the packages and the Monty download are updated, the date of `finn export` comes from the builtin `Time`, and `core` can be used from outside the repository (`workspace = true`).

## [finn-20261119111956] - 2026-11-19

### Added

- `/mcp` shows the MCP servers and their states (`connecting`, `connected`, `failed` with the reason) in the side panel of `finn` (`finn chat` prints them), `/mcp NAME` lists the tools of one, and `/mcp reconnect NAME` starts one again (Tab completes the name); a server that failed at the start is in the banner. The server has `GET /v1/mcp` and `POST /v1/mcp/NAME/reconnect`.
- MCP servers come from `~/.config/finn/mcp.json` by default (`FINN_MCP_CONFIG` replaces it) and from `.finn/mcp.json` of a session folder under `FINN_TRUSTED_DIRS`: the servers of a project start with the first session in its folder and stop with the last one, a project server named like a user server is left out, and a project file cannot read `${NAME}` of the environment. `/reload` reads both files again.
- `keys` in the user's config file changes the keys of `finn` (`cycle_profile`, `thinking_level`, `show_thinking`, `show_tools`, `logs`, `side_focus`, `edit_prompt`, `page_up`, `page_down`): `{"keys": {"thinking_level": "f3"}}` (case is ignored, no spaces inside a name; the old key of a moved action stops working; Esc is fixed). A bad entry is a warning and keeps the default; `/reload` applies it, and the hints and `/help` show the keys in effect.
- In `finn`, Shift+Tab goes through the profiles (`build`, `plan`, then yours by name), from the next turn; a turn that runs refuses it with a note.

### Fixed

- In `finn`, `/prof` and Enter, then Enter or an arrow key before the profiles are listed, no longer runs the bare `/profile` and opens the side panel: keys typed before the list shows are dropped (Esc ends the wait), so press Enter again once it shows, and Enter on `/profile ` runs the profile of its row.

### Changed

- **Breaking:** the thinking level moves from Shift+Tab to F2 (`/thinking` stays), since Shift+Tab now cycles the profiles. F2 is free in tmux, readline and terminals, unlike Alt+T, which window managers take.
- **Breaking:** with the side panel open, Esc closes it whatever has the focus (a selection is cleared first); the next Esc does what it did before.
- `/help` ends with the keys, the panel's title names F6, and the footer says `^P logs` while the panel is closed.
- A merge to main that changes only `docs/`, Markdown files or `.github/` makes no `finn-<ts>` tag any more.

## [finn-20261119085524] - 2026-11-19

### Changed

- **Breaking:** the file tools (`read_file`, `write_file`, `edit_file`, `apply_patch`, `glob`, `grep`) reach any path by default, not only the session folder; deny and ask rules still apply everywhere. `/confine on`, `"confine_files": true` or `FINN_CONFINE_FILES=1` keeps them in the folder.
- With approvals on, a file tool outside the session folder asks like `bash` does, not refused; `external_directory(FOLDER/*)` rules cover it, and accept-edits mode runs only writes inside the folder. Finn's own `auth.json`, `server.json`, `config.json` and `chatgpt.json` are denied to the file tools unless an `allow read_file(...)` rule lifts it.
- `finn` shows the server's warnings in a yellow banner when it opens, a repeated warning counted once (`(×N)`), instead of notes in the transcript.
- In the `/model`, `/resume`, `/tree` and `/fork` lists, Enter runs the command with that row in one step; Tab still only completes.

### Added

- `finn` has a side panel for local output (`/logs`, followed live, `/help`, `/reload`, `/profile`), so the transcript holds only the conversation.
- `finn` selects text with the mouse (drag, double click for a word, Esc to clear) and copies it to the clipboard: a local tool, `tmux load-buffer` over SSH in tmux, else OSC 52; `clipboard` in the config file forces one way, `/mouse` turns the mouse off and on, and `"mouse": false` starts with it off.
- `/reload` (`POST /v1/reload`) reads the config file, the MCP servers, the skills and `AGENTS.md` again without a restart.
- `/confine [on|off]` keeps the file tools in the session folder for one session; `confine_files` in the config file does it for every session.
- A new session uses the provider and model last picked (`/model`, `--provider`, `--model` or a login), kept in `choice.json`.
- Every server log line starts with its UTC time and level; `GET /v1/logs` and `/logs [N]` show its end, and leaving `finn` prints the warnings.
- `finn login` ends with one line on how to use the provider; Esc ends it with `finn: login cancelled` and status 0.
- In `finn`, the warnings of the server show in a yellow banner at the top of the screen when it opens (a click or Esc with an empty prompt closes it), not as notes in the transcript. The server counts a warning with the same text once and shows it with `(×N)`, so a skill that is shadowed in three sessions is one warning.
- In `finn`, Enter on a row of the list under `/model `, `/resume `, `/tree ` or `/fork ` runs the command with that row (the first or the one you moved to) in one step, with no second picker; Tab still only completes.
- With approvals on, a file tool that reaches outside the session folder asks like `bash` does, unlike before when it was refused: `external_directory(FOLDER/*)` rules now cover file tools too (an allow rule lets a folder run, a deny rule refuses it). The accept-edits mode runs only writes inside the folder. Finn's own `auth.json`, `server.json`, `config.json` and `chatgpt.json` (in the config, state and data folders, and the file of `FINN_CONFIG`) are denied to the file tools by default, whatever the session folder; an `allow read_file(...)` rule of your config lifts it.
- **Breaking:** the file tools (`read_file`, `write_file`, `edit_file`, `apply_patch`, `glob`, `grep`) reach any path by default, not only the session folder, so the model can read `~/.bashrc` when asked; deny and ask rules still apply everywhere. Set `"confine_files": true` (config) or `FINN_CONFINE_FILES=1` to keep them in the folder.

### Fixed

- `finn` no longer exits with `tui: set_cell failed: Out of bounds (-9)` when a terminal resize lands while it draws.
- A copy that only went to the terminal (OSC 52) says `sent N characters to the terminal`, not `copied`, since tmux can drop it (#319).
- `finn login chatgpt` works again, and after it `finn` no longer opens a session on `local` that fails with HTTP 401; a `local` provider that is down says to use `/model` or `/login`.
- A new session waits up to 1.5 s for the model catalog before taking its first model, not `default`.
- A `finn` that ends with an error prints why after the screen closes.
- A session file with no `created_ms` is listed, as the oldest, with no warning at each start.

## [finn-20261118140503] - 2026-11-18

### Fixed

- Skills folders that are links to one folder (such as `~/.agents/skills` and `~/.claude/skills`) are read once, with no "shadowed by a skill of the same name" warning for each skill.

## [finn-20261118122340] - 2026-11-18

### Changed

- **Breaking:** the command is `finn` and variables are `FINN_*` (most `AGC_AGENT_*` names still work); an old `agc-agent` `config.json`, `AGC_AGENT_CONFIG` or `AGC_AGENT_MCP_CONFIG` stops `finn serve` and says where to move it, and an old `auth.json` warns.
- **Breaking:** Finn needs Agentica 0.34.0. A model stream that is silent for 2 minutes now fails, rather than hanging; the event stream of a session has no read limit.
- **Breaking:** `finn` opens the full screen, as `finn tui` does; `finn chat` is the line chat.
- **Breaking:** tools run without asking by default; turn approvals on with `finn serve --approvals`. `finn --yolo` allows only the tool calls of the turns it starts.
- **Breaking:** rules are OpenCode's: one `permission` list (`"allow bash(git *)"`, `"ask read_file(*.env)"`), the last match wins; `allow` and `deny` keys stop the start.
- **Breaking:** with approvals on, a `bash` command that only reads asks too, and so do reads of `.env` files; only an allow rule or an answer runs them.
- **Breaking:** the state and data folders cannot be links; give the folder the link points to.
- **Breaking:** code mode (`run_script`) is on by default; `--no-codemode` or `FINN_CODE_MODE=0` turns it off, and a client says when the running server's differs.
- `bash` rules check each command of the line (tree-sitter-bash); a line it cannot read clearly asks. `external_directory` rules check the paths outside the session folder that `cd`, `rm`, `cp` and the like name, and `read_file` rules check, best effort, the files `cat`, `head`, `tail`, `grep`, `wc`, `diff` and `cp` name.
- "Always" (`allow_prefix`) allows `NAME *` for a short list of plain programs (`ls *`), and the exact command for any other program, a redirection or a substitution.
- The version of Finn is the UTC time of its commit (`20261118123456`), with a `finn-` tag per merge to main; a client says when its server is older or newer and names `finn server restart`, and `finn chat` and `finn tui` refuse a server of another version. `finn server stop` ends a server that does not take the request by its pid (`--now` forces it).
- The `bash` package, and so `core`, holds no file over 1 MiB and downloads a prebuilt native library (release `bash-native-d63bc6fb66ee45a8`) for linux, macos and windows, so a fetched package needs no C compiler; the bash parser comes from a git submodule, so run `make install` once after updating a clone.
- The packages of the repository have no tags of their own, only `finn-<ts>`; using `core` from outside the repository waits for agentica#1850.
- The first start builds the bash parser; clients wait up to a minute and say so.
- A resumed session shows the thinking, tool calls and stop notes of its turns, and leaving `finn` or `finn chat` prints how to come back to it (`finn --session ID`).
- The footer shows the model's output speed (`42 tok/s`); `usage` events carry `output_ms`.
- `/resume` leaves out the session itself and the sessions with no message yet; `GET /v1/sessions` marks those `empty`.

### Added

- Finn reads its own documentation: a built-in skill `finn` (lowest precedence) lists the pages of `docs/content` of the install for the model to read in place, and `finn docs [PAGE]` prints them.
- Provider `opencode-go` (OpenCode Go): `finn login opencode-go` or `OPENCODE_API_KEY`, then `--provider opencode-go`; its default model is `deepseek-v4.1-flash`.
- A model that models.dev gives its own API (Anthropic, Responses, Google) on an OpenAI-compatible provider is not listed by `/model`.
- An extension tool's `Core.Call` names its session (`session`).
- Extensions can change or stop a tool call before its approval: `Core.Event.ToolBefore(fn)` gives `Core.Check.Go`, `Input(json)` or `Stop(reason)`.
- Extensions can observe the sessions: `Core.Event.Seen(names, fn)` gets the events it names, with `session_started` and `session_ended`, and never slows a turn.
- `finn login chatgpt` (`/login chatgpt`) signs in with a ChatGPT Plus or Pro plan: Finn shows a URL and a code, then runs the Codex models of the plan.
- Code mode checks its cached Monty worker before each use, runs it once after the fetch, does not fetch again for 10 minutes after a failure, and starts it with an empty environment; `finn server status` shows code mode.
- A reply may be as long as the model allows (its output limit from models.dev, else the provider's), not 4096 tokens; `FINN_MAX_TOKENS` sets a limit, and a cut reply says which.
- `files.command` in the user's config names the program that lists the files for `@`, such as `rg --files`.
- Slash commands: `/NAME` sends the prompt of `NAME.md` in `~/.config/finn/commands/` or a trusted `.finn/commands/`, with `$ARGUMENTS`.
- With approvals on, a file change under `.finn/` always asks, as one under `.git/` does.
- Profiles: `--profile NAME` or `/profile NAME` picks the tools the model sees, and may set its model and thinking level; `build` (every tool) and `plan` (reads only) are built in, `NAME.md` files add more, and the footer names the profile.
- `finn`: Ctrl+G edits the prompt in `$VISUAL` or `$EDITOR`.
- `/export [PATH]` and `finn export SESSION [PATH]` write the branch a session is on to a Markdown file (0600).
- Finn Agent, a coding agent: `finn` (full screen) and `finn chat` (lines) talk to a local server.
- Tools: read, write and edit files, `glob`, `grep`, `bash`, and `apply_patch` for models that use it.
- `todo_write`: the model keeps a todo list that `finn` and `finn chat` show and the session keeps.
- **Breaking:** an extension tool named `todo_write` stops the start, as the name is now taken.
- `finn -p TASK` runs one task and prints the answer.
- Sessions are kept on disk and resume after a restart; `finn --delete ID` removes one.
- Long histories are compacted into a summary before the context window fills.
- Session commands: `/new`, `/resume`, `/model`, `/thinking`, `/compact`, `/stop`, `/help` and `/quit`; `/tree`, `/fork` and `/clone` go back in a session, branch it into a new one, or copy it. `finn` completes their arguments with Tab.
- A message sent while a turn runs is queued and read before the next model call.
- `!CMD` runs a shell command in the session folder; `!!CMD` keeps its output from the model.
- `finn` keys: `@` completes files, `/` lists commands, Alt+Enter queues a follow-up, Up recalls prompts, and pi's editing keys (Ctrl+A/E, Ctrl+W, Ctrl+U/K, word moves, Ctrl+D on an empty prompt).
- `finn` shows a footer: the folder, git branch and first message, the last call's tokens and context, the session's cost, and the model.
- `finn` shows tool output and diffs, takes the mouse, and keeps a large paste as one token.
- Providers: local, anthropic, openai, fireworks, openrouter, groq, deepseek and custom; `/model provider/model` switches.
- `finn login` and `finn logout` store and remove a provider key; `finn login local` stores the base URL of a local server.
- The `openai_responses` and `anthropic` APIs, with thinking and prompt cache.
- Cost in USD from the models.dev catalog.
- Approval rules in config files; allow a `bash` prefix, a tool or edits for the session.
- MCP servers on stdio and streamable HTTP.
- Agent Skills from `.finn/skills`, `.agents/skills` and `.claude/skills`.
- Code mode (`FINN_CODE_MODE=1`): the model calls tools from a sandboxed Python script.
- Extensions: your own program serves Finn's core with its tools, wrappers and prompts.
- `finn server status|start|stop|restart|logs` manages the server.

### Fixed

- `finn`: Enter on the list after `/model `, `/resume `, `/tree `, `/fork `, `/profile ` or `/thinking ` runs the command with the row moved to, instead of opening a second list whose pick won; the list starts on the session's model or level.
- A login offers a session on `local` the models of the provider it set up, so a first start no longer stays on a local server that does not answer; Esc keeps `local`.
- `/model NAME` with a name only another provider lists names that provider's models instead of keeping the session on its provider with a wrong name.
- A `!` command that a server restart cut ends as failed instead of running forever.
- Esc stops the turn it was pressed for, never the next one.
- `finn` stays fast with long pasted lines and long transcripts.
