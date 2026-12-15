---
title: Server API and events
description: The HTTP API of Finn's server on localhost, its event stream over Server-Sent Events, and how a client finds the server.
weight: 110
---

# Server API and events

The clients of Finn talk to its server over HTTP on `127.0.0.1`. A program of your own can too: start a session, send it messages, read its events and answer its approvals. The `protocol` package of the repository has every record below with its JSON codec.

## Find the server

A running server writes `server.json` to its state folder (`~/.local/state/finn` by default), readable by you alone:

```json
{"port": 41234, "token": "...", "pid": 12345}
```

Every request sends `Authorization: Bearer TOKEN`. The server also refuses a `Host` that is not this machine, and an `Origin` other than its own, so a web page cannot call it.

```sh
state=~/.local/state/finn/server.json
port=$(jq .port "$state"); token=$(jq -r .token "$state")
curl -s -H "Authorization: Bearer $token" "http://127.0.0.1:$port/v1/sessions"
```

## OpenCode app compatibility

With `FINN_COMPAT_PASSWORD` set, the server also opens a second listener speaking the OpenCode v2 API, so the OpenCode app can add this server by URL and password: user `opencode`, the password of that variable; `FINN_COMPAT_HOST` (default `127.0.0.1`) and `FINN_COMPAT_PORT` (default `4096`) choose where it listens, `FINN_COMPAT_CORS` lists extra browser origins allowed to call it, comma-separated, and without `FINN_COMPAT_PASSWORD` there is no such listener and the `/v1` API above is unchanged.

For now the compat listener answers `GET /api/info` (with CORS preflight, which reflects the headers the browser asks for), the session reads (list, one, active, its messages, one message by id and its inbox) and the model, provider, agent, location, project and config reads, with OpenCode-shaped errors for the rest of `/api/*`; events arrive in a later phase. A read that names a location (`location[directory]` or the `x-opencode-directory` header) only answers the sessions of that folder; a read that names none is global.

The writes the app makes to chat are served: `POST /api/session` creates a session under the app's own id (a `ses_` id; an id that exists answers that session, unchanged), with `title` and `location.directory` (the checks of `POST /v1/sessions` apply); `POST /api/session/ID/prompt` sends a message under the app's `msg_` id (the same id again returns the first answer and starts no turn; an id that another session used is `409` `ConflictError`) and the turn is detached, so closing the app does not stop it; `delivery: "queue"` is handled as `steer`; `POST /api/session/ID/interrupt` stops the turn and answers `{"interrupted": true}`, or `false` when nothing runs; `PATCH /api/session/ID` renames it (`204`); `DELETE /api/session/ID` stops its turn and deletes it (`204`); `POST /api/session/ID/agent` and `/model` accept only the `build` agent and a model that the server offers. `view`, `background` and the inbox cancel answer `204` and do nothing. Files, agents and skills in a prompt, `resume: false`, `parentID`, permissions, archiving, a model `variant`, compaction and forking are refused or not served: the first ones with a typed `400`. Every write needs the password, `Content-Type: application/json` and, when it carries an `Origin`, an allowed one, so a page cannot post a form to it; a body over 1 MiB is refused. The write routes of a session take its folder from the session, as OpenCode does: a directory that the request names is ignored (the reads of one session answer `404` for a session of another directory, and the app sends no directory with a write). An empty `permissions` list in a create is the same as none. A prompt whose text is only blanks is refused with a `400` (OpenCode takes it; Finn never sends an empty user message to a model), and so is a relative `location.directory`. A server that is stopping answers `503` `ServiceUnavailableError` to a create and a prompt, as `/v1` does to what starts work, while interrupt, delete and the reads stay open. The ids that a message used are remembered by the running server for the `409`, up to 10,000 of them (past that the table starts again): the id of a session that is gone is free for another, and after a restart, or past the bound, a repeat in its own session is still recognized, but an id of another session is not.

Any page on `localhost` that knows the password can start work through this listener: localhost origins are allowed, as in OpenCode, and the password is the only protection against a page the browser opens there.

A turn that is stopped keeps the text it had already streamed in its history, as an assistant message followed by the stop.

Known limits at this stage: the `parentID` and `subpath` session filters are not honored (an explicit parent id answers empty because child sessions are not listed; `parentID=null` lists the top-level sessions, which is all Finn lists), search is a plain substring match without `%`/`_` wildcards, message times are the session's last-update time because Finn's history carries none, the message `type` filter only ever matches user, assistant and idle messages, a turn is one assistant message (the app shows one per model step) and a message sent during a turn also ends one in an idle row, the inbox is always empty (a message sent during a turn shows once the turn reads it), an assistant message has no token counts, cost, timings or snapshot, `GET /api/config` answers no entries, and list cursors are offsets, so a session updated between pages can shift a page, models are synthesized with default capabilities, context limits and zero costs, a session's `created` in the list is its last update (the detail read uses the real creation time), the agent permissions shown are upstream defaults rather than Finn's effective rules, a tool's input holds only what Finn's call summary names (the command, path or URL) and is otherwise empty, with the summary in the part metadata, token counts mix the last call's input with cumulative output, only the `build` agent is offered, providers are synthesized (`activation` is `auto`, `package` is empty, and there is no `integrationID` or settings), the session list shows zero cost and tokens because its summaries carry no usage (the detail read prices the session), project and location ids are synthesized per directory (a `prj_…` id of its path, with the directory as its own canonical path, `git` as its VCS and zero times), and a message whose session's provider offers no model names no model.

If the compat port is already taken the server does not start at all, and outside loopback this listener is plain HTTP, so anyone on the path can read the password: reach it from another device through a tunnel, not in cleartext, keep the password long, leave the listener on loopback unless you mean to reach it from another device, and turn approvals on (`--approvals`) when it leaves this machine.

## Routes

| Method and path | What it does |
|---|---|
| `GET /v1/health` | the server answers, with its version (the UTC time of its commit, `YYYYMMDDhhmmss`, or `unknown`) and the digest of its protocol (`wire`) |
| `GET /v1/server` | the server's status: its pid, version and start time, how many sessions it has and how many turns run, whether it is stopping, and whether the approvals are on |
| `GET /v1/mcp[?session=ID]` | the MCP servers: `{"servers": [{"name", "scope", "transport", "target", "state", "error", "tools": [{"name", "description"}]}]}`; `scope` is `user` or, with `session`, `project` (the servers of that session's folder), `state` is `connecting`, `connected` or `failed`, and `target` is the program of a stdio server or the origin of an HTTP one, never its environment or headers |
| `POST /v1/mcp/NAME/reconnect[?session=ID]` | start that server again (its client stops, a new one starts and lists its tools); gives the same list with the one server; `404` (`mcp.not_found`) for a name that no server has, `409` (`mcp.starting`) while that server is still on its first start or a reconnect, or the servers are restarting after a reload or ending |
| `GET /v1/mcp/NAME/log[?lines=N][&session=ID]` | the last lines (default 50, at most 1000) of the log that the MCP server writes, `{"lines": [...]}`; the server reads the file its configuration names, a client gives no path, and the log holds what the server writes, which may include secrets it prints; `404` for a name that no server has |
| `POST /v1/reload` | read the config file, the MCP servers, the skills and the project instructions again ([`/reload`](config.md#reload)); gives `{"skills_added", "skills_removed", "config", "extensions", "sessions", "warnings", "rules", "approvals"}`; one reload runs at a time, and one that waits 150 s for another is refused with `409` `reload.busy` |
| `POST /v1/server/stop` | stop the server, as `finn server stop` does |
| `GET /v1/logs?lines=N` | the last N lines of the server log (default 50), the last 3 distinct warnings it logged since it started (a text that came again once, with `(×N)` after it), and how many distinct |
| `GET /v1/providers` | the providers and their models |
| `POST /v1/providers` | refresh the ChatGPT catalog and return the updated provider list |
| `GET /v1/auth` | the logins: each provider, where its key comes from, and what a login asks for (`asks`: `key`, or `url` with the `base_url` of `local`) |
| `PUT /v1/auth` | make an empty key file when there is none, so the first-start login is not offered again |
| `POST /v1/auth/PROVIDER` | log in: `{"key": "..."}`, checked at the provider, then stored; `local` takes `{"base_url": "..."}`, checked with its `GET /models` |
| `DELETE /v1/auth/PROVIDER` | remove the stored key of a provider (the base URL of `local`, the tokens of `chatgpt`, which also ends a login that waits); `DELETE /v1/auth` removes all |
| `POST /v1/auth/chatgpt` | start the device login of a ChatGPT subscription: `{"user_code", "url", "expires_in"}`; the user opens `url` and types the code, and the server waits for that and stores the tokens in `chatgpt.json` of its state folder (0600) |
| `GET /v1/auth/chatgpt` | where that login is: `{"state", "message"}`, `state` being `none`, `waiting`, `done` or `failed` (`message` says why) |
| `POST /v1/sessions` | a new session: `{"cwd": "/path", "model": null}`, plus `provider`, `api`, `profile` and `id` (the id for the session, which names its file: letters, digits, `_` and `-`, up to 64 characters, no Windows device name; an id that starts with `ses_` may not go on with an id the server makes (`s3-1a2b3c4d`) or with `x_`, which the OpenCode listener keeps for its own ids); it answers `201` with its `id` and `profile`. An `id` that is a session already answers `200` with that session and changes nothing, `cwd`, `model` and the other fields being ignored; `409` (`session.exists`) when `profile` names another profile than the session's, when the id is a child session's, when another session's id differs from it only in case, or when a file of that name exists that the server does not know |
| `GET /v1/sessions` | the sessions, the last changed first, without the [child sessions](extensions.md#child-sessions) of extensions; `empty` marks one with no message, compaction or output of a tool or command yet |
| `GET /v1/sessions/ID` | one session: its settings, history (the messages, and items with an empty `text` for what the turns did: `thinking` with its text, a `tool` call with its end in `done` (without its output and diff), or the `stop` of a turn that did not end as asked; while a turn runs, the history stops at its start, and the events from `turn_from_event_id` give the rest), the `usage` of its last model call, the model's `todos` and its `profile` (`name`, `source`: `built-in`, `user`, `project` or empty when it does not load, `description`, `warnings`) |
| `PATCH /v1/sessions/ID` | change `provider`, `model`, `effort` (the thinking level), `accept_edits`, `confine` or `profile` (with the model and thinking level it sets, unless the same request gives them; `409` while a turn, a command or a compaction runs), or name the session with `title` ([Sessions](sessions.md#name-a-session); allowed while a turn runs) |
| `DELETE /v1/sessions/ID` | delete a session and its file, with its child sessions |
| `POST /v1/sessions/ID/messages` | send `{"text": "..."}`, plus an `id` for the message ([Sessions](sessions.md#send-while-a-turn-runs)); it starts a turn, or joins the running one. `"detach": true` marks detached work that no client reads (`finn -p --detach` sends it): the disconnect grace leaves that turn and the subagents it reaches alone ([Tools](tools.md#sub-agents)); without it a message is never detached work, whoever is attached |
| `GET /v1/sessions/ID/events` | the event stream of the session |
| `GET /v1/sessions/ID/status-segments` | the text of the status segments of the extensions and of core, `chatgpt.quota` among them, for the session, as `{"segments":[{"name":"example.provider","text":"provider: local"}]}` |
| `POST /v1/sessions/ID/approvals/AID` | answer an approval: `{"decision": "allow"}`; with a child's approval id it answers the child, and no other session's approval answers through it |
| `POST /v1/sessions/ID/stop` | stop the running turn or command, and the turns of its child sessions when it stops the parent's turn; `{"turn_id": "..."}` stops only that turn while it runs; answers `{"stopped": true}` or `false`; a stop that stops nothing leaves the wake window as it was |
| `POST /v1/sessions/ID/compact` | fold the history now |
| `GET /v1/sessions/ID/tree` | the user messages of every branch |
| `POST /v1/sessions/ID/branch` | go on from an earlier message |
| `POST /v1/sessions/ID/fork` | a new session from an earlier message |
| `GET /v1/sessions/ID/commands` | the session's slash commands: `{"commands": [{"name", "source", "description", "warnings"}]}`; one that does not load has an empty `source` |
| `GET /v1/sessions/ID/profiles` | the profiles the session may take: `{"profiles": [{"name", "source", "description", "warnings"}]}`; one that does not load has an empty `source` |
| `GET /v1/sessions/ID/files` | the files of the session folder that the deny rules do not hide, for the `@` completion: `{"files": [...], "truncated": false}`; `truncated` is true when the walk stopped at 5000 files, 2000 folders or about 2 s; with a [files command](config.md#the-files-command) they are the files of its output that the same rules let through, and `note` says why the walk listed them instead when it failed |
| `POST /v1/sessions/ID/shell` | run `{"command": "...", "context": true}` in the session folder |
| `GET /webui` | the web UI page: the login form, or (with a session cookie) the app; over HTTPS only (see [The web UI](#the-web-ui)) |
| `POST /webui/login` | sign in with `{"username", "password"}` against `webui-users.json`: `200` and a session cookie, or the same `401` for a wrong password and an unknown user; over HTTPS only |
| `POST /webui/logout` | forget the cookie's session and clear the cookie; over HTTPS only |

A decision is `allow`, `deny`, `allow_session`, `allow_prefix` or `allow_tool` ([Answer](security.md#answer)).

A failed request answers with `{"kind": "...", "message": "..."}`. Branch on `kind`, a dotted name such as `session.busy`; the message is for people.

## The web UI

The server also serves a minimal web UI at `/webui` on its own port, signed in with a user of `webui-users.json` (managed with `finn user …`, beside the config file; [Configuration](config.md#the-users-file)): `GET /webui` is the login form, `POST /webui/login` checks `{"username", "password"}` and answers `200` with a session cookie (`HttpOnly; Secure; SameSite=Lax`, 7 days, kept only in the server's memory), and `POST /webui/logout` forgets it; a wrong password and an unknown user get the same `401`, and the users file is re-read at every login, so a `finn user` change needs no restart. Signed in, the page lists the sessions, creates one (in the server's working folder), opens one with its history, sends turns from its composer, streams the turn live (text, thinking, tool calls, errors, usage and the stop reason), stops a running turn, and answers approval requests with Approve and Deny over the same approval route the clients use; that is the whole page for now — no settings or provider management, no branch/tree/fork, no shell or compaction commands, and no theming beyond plain readable CSS.

The page and the cookie exist only over HTTPS, and Bond has no TLS listener yet, so the intended shape is a TLS terminator (a reverse proxy) in front of a loopback bind (`host`/`FINN_HOST`/`finn serve --host`, default `127.0.0.1`): the server trusts exactly one `X-Forwarded-Proto: https` header only while it is bound to loopback, and refuses the page, the login and every cookie-authenticated call with `403` otherwise — plain HTTP included, with no fallback. A public hostname works through such a terminator: the proxy preserves `Host` as the public name and sets `X-Forwarded-Proto: https` (and strips any inbound copy of that header), and under that trusted gate any non-empty `Host` may name the server — a browser cannot forge the header (`fetch` forbids it and forms cannot set it), a rebinding page is http-only and fails the gate, the credentials are still required, and `Origin` must still be that same `Host` over http or https. A non-loopback bind is an explicit operator choice (the `Host` allowlist then also allows the bind name, or any `Host` on a wildcard bind, with `Origin` and the credentials still guarding), and it leaves the web UI refusing until Bond grows a TLS listener, because there the forwarded header would be forgeable by any remote client. The Bearer-token API is unchanged by all of this, but the local clients find the server at `127.0.0.1`, so they only work while loopback is bound. Logins are throttled per username (three failures, then a wait doubling to 60 s; unknown names identically), which has an accepted tradeoff: anyone who knows a username can keep that account at `429` by failing logins as it, because behind a terminator every peer is the proxy, so per-source limiting is not available in v1; the throttle resets when the wait passes or the user signs in from elsewhere with the right password after it. The loopback port itself must still be reachable only by that terminator: any local process can set `X-Forwarded-Proto: https` itself, so the gate trusts the port's neighbourhood, with the credentials still required of every caller.

## Events

`GET /v1/sessions/ID/events` is a stream of Server-Sent Events. Each event has its kind as the SSE `event:`, its id as `id:`, and its JSON as `data:`. The stream has no heartbeat and stays quiet while the model thinks, so read it with no read timeout (with Agentica's `std/http`, `read_timeout_ms: 0`).

| Event | When |
|---|---|
| `turn_started` | a turn starts with a user message, or with a wake from an extension or a child session; `source` says who sent it when the user did not (`child:ID` or `extension`), and a user's turn takes parked wakes before its own |
| `text_delta`, `thinking_delta` | a piece of the model's answer or thinking |
| `tool_started`, `tool_finished` | a tool call starts and ends, with its output and the diff of an edit; `session` names the child session whose call it is |
| `approval_requested`, `approval_resolved` | a call waits for an answer, and gets one; `session` on the request names the child session whose call asks |
| `message_queued` | a message sent while the turn runs, or a parked wake that waits for the next user message (an empty `turn_id` past the wake cap or after a stop, durable across a restart and a branch and taken exactly once; a fork starts with none); `source` says who sent it when the user did not (`child:ID` or `extension`) |
| `message_delivered` | the turn read a queued message and sent it with the call it is making, after the tool results so far, as a user message; a turn that ended first starts the next one with its queued messages, and each is delivered when it starts (a reload of the session shows them joined as one message) |
| `shell_started`, `shell_finished` | a command that a client ran in the session folder (`!CMD`) |
| `usage` | the tokens of a model call: `input`, `cache_read`, `cache_write` and `context` of that call, `output` summed over the session, `cost`, `turn_cost` and `session_cost` when the catalog has prices, `window`, the model's window in tokens, when it is known, `call_output`, the output of that call alone, `call_reasoning` and `call_answer`, its reasoning tokens and its output without them when the provider reports them apart, `output_ms`, the milliseconds from its first output to its end, `answer_ms` and `reasoning_ms`, from its first answer piece (text or a tool call) and from its first thinking piece to its first answer piece, and `session`, the child session whose call it prices |
| `todos` | the model's whole todo list after a `todo_write` call: `{"todos": [{"content", "status"}]}` |
| `turn_finished` | the turn ended, with its stop reason: `end_turn`, `max_tokens`, `refusal`, `cancelled`, `loop_guard` or `max_rounds` |
| `error` | a failure, as `{"kind", "message"}` |
| `resync` | the stream cannot go on from where you asked: read the session again |

An event id counts from 1 in each session, and stays valid across a restart of the server. To go on after a lost connection, send the last id you read as `Last-Event-ID`: the stream repeats no event and misses none. An id that is unknown or too old gets `resync`; so does one that needs a text or thinking delta from before a restart, since those are not kept.

A reader should ignore a key it does not know: newer servers may add some.
