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

The server can open a second listener that speaks the OpenCode v2 API, for the OpenCode app. To connect the app, read [OpenCode app](opencode-app.md). Its routes, events and limits are in [OpenCode API](opencode-api.md).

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
| `GET /v1/providers` | the providers and their models, and under `images` of each the models known to take images (what the catalog has loaded, the config file and `FINN_IMAGE_MODELS` say) |
| `POST /v1/providers` | refresh the ChatGPT catalog and return the updated provider list |
| `GET /v1/auth` | the logins: each provider, where its key comes from, and what a login asks for (`asks`: `key`, or `url` with the `base_url` of `local`) |
| `PUT /v1/auth` | make an empty key file when there is none, so the first-start login is not offered again |
| `POST /v1/auth/PROVIDER` | log in: `{"key": "..."}`, checked at the provider, then stored; `local` takes `{"base_url": "..."}`, checked with its `GET /models` |
| `DELETE /v1/auth/PROVIDER` | remove the stored key of a provider (the base URL of `local`, the tokens of `chatgpt`, which also ends a login that waits); `DELETE /v1/auth` removes all |
| `POST /v1/auth/chatgpt` | start the device login of a ChatGPT subscription: `{"user_code", "url", "expires_in"}`; the user opens `url` and types the code, and the server waits for that and stores the tokens in `chatgpt.json` of its state folder (0600) |
| `GET /v1/auth/chatgpt` | where that login is: `{"state", "message"}`, `state` being `none`, `waiting`, `done` or `failed` (`message` says why) |
| `POST /v1/sessions` | a new session: `{"cwd": "/path", "model": null}`, plus `provider`, `api`, `profile` and `id`; it answers `201` with its `id` and `profile` ([An id of your own](#an-id-of-your-own)) |
| `GET /v1/sessions` | the sessions, the last changed first, without the [child sessions](extensions.md#child-sessions) of extensions; `empty` marks one with no message, compaction or output of a tool or command yet, and `archived_ms` says when a session was archived (null when it is not): a client leaves both out of its list |
| `GET /v1/sessions/ID` | one session: its settings, its history ([Read a session](#read-a-session)), the `usage` of its last model call, the model's `todos` and its `profile` |
| `PATCH /v1/sessions/ID` | change `provider`, `model`, `effort` (the thinking level), `accept_edits`, `confine` or `profile` (with the model and thinking level it sets, unless the same request gives them; a `profile` change is refused with `409` while a turn, a command or a compaction runs; a `provider`, `model` or `effort` change is made at once and applies from the next turn, while the running turn keeps its own), or name the session with `title` ([Sessions](sessions.md#name-a-session); allowed while a turn runs), or archive it with `"archived": true` and restore it with `false` ([Sessions](sessions.md#archived-sessions); also while a turn runs) |
| `DELETE /v1/sessions/ID` | delete a session and its file, with its child sessions |
| `POST /v1/sessions/ID/messages` | send `{"text": "..."}`, plus an `id` for the message and `images` ([Sessions](sessions.md#images)); it starts a turn, or joins the running one. `"detach": true` marks detached work that no client reads (`finn -p --detach` sends it): the disconnect grace leaves that turn and the subagents it reaches alone ([Tools](tools.md#sub-agents)); without it a message is never detached work, whoever is attached |
| `GET /v1/sessions/ID/events` | the event stream of the session |
| `GET /v1/sessions/ID/status-segments` | the text of the status segments of the extensions and of core, `chatgpt.quota` among them, for the session, as `{"segments":[{"name":"example.provider","text":"provider: local"}]}` |
| `POST /v1/sessions/ID/approvals/AID` | answer an approval: `{"decision": "allow"}`; with a child's approval id it answers the child, and no other session's approval answers through it |
| `POST /v1/sessions/ID/questions/QID` | answer the questions of the model: `{"answers": [["A"], ["B", "C"]]}`, one list for each question (empty for one left unanswered); or `{"dismiss": true}`, which stops the turn, or goes on with a `message` that tells the model why nobody answers |
| `POST /v1/sessions/ID/stop` | stop the running turn or command; `{"turn_id": "..."}` stops only that turn while it runs; answers `{"stopped": true}` or `false`; a stop that stops nothing leaves the wake window as it was |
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

### An id of your own

The `id` of `POST /v1/sessions` names the session and its file: letters, digits, `_` and `-`, up to 64 characters, and no Windows device name. An id that starts with `ses_` may not go on with an id that the server makes (`s3-1a2b3c4d`) or with `x_`, which the OpenCode listener keeps.

An id that is a session already answers `200` with that session and changes nothing: `cwd`, `model` and the other fields are ignored.

It is `409` (`session.exists`) when:

- `profile` names another profile than the session's;
- the id is a child session's;
- the id of another session differs from it only in case;
- a file of that name exists that the server does not know.

### Read a session

The history of `GET /v1/sessions/ID` has the messages, and items with an empty `text` for what the turns did:

| Item | What it holds |
|---|---|
| `thinking` | its text |
| `tool` | a call, with its end in `done`, without its output and diff; `lead` is the text that the round said before its first call |
| `stop` | the end of a turn that did not end as asked, with the `failure` (`kind` and `message`) of one that failed |

While a turn runs, the history stops at its start. The events from `turn_from_event_id` give the rest.

What waits for the user is in `pending_approvals` and `pending_questions`, so a client that connects late can still answer. The start of a `question` call has its `questions`, and the end its `answers`, in the history and in the events.

The `profile` has `name`, `source` (`built-in`, `user`, `project`, or empty when it does not load), `description` and `warnings`.

## The web UI

The server also has a small web page at `/webui`, on its own port. Signed in, you can:

- see the sessions, create one in the server's working folder, and open one with its history;
- send turns, follow them as they run, and stop them;
- answer approval requests with Approve and Deny;
- answer the questions of the model, or dismiss them.

There are no settings, providers, branches, shell or compaction commands in it.

The users are those of `webui-users.json`, managed with `finn user …` ([Configuration](config.md#the-users-file)). The file is read again at each login, so a change needs no restart.

| Route | What it does |
|---|---|
| `GET /webui` | the login form, or the page |
| `POST /webui/login` | checks `{"username", "password"}` and answers `200` with a session cookie; a wrong password and an unknown user get the same `401` |
| `POST /webui/logout` | forgets the cookie |

The cookie is `HttpOnly; Secure; SameSite=Lax`, lasts 7 days, and is kept only in the memory of the server.

### Reach it over HTTPS

The page works only over HTTPS, and Finn does not speak it yet. Put a reverse proxy with TLS on the same machine, in front of the server, and leave the server on `127.0.0.1` (the default of `host`, `FINN_HOST` and `finn serve --host`).

The proxy must:

- keep `Host` as the public name;
- set `X-Forwarded-Proto: https`, and remove any copy of that header that comes from outside.

Anything else gets `403`: plain HTTP, and more than one such header. This covers the page, the login and every call with the cookie.

**Do not bind another address for the page.** On an address that is not loopback, a remote client could forge the header, so the web UI refuses every request. The clients of this machine look for the server at `127.0.0.1`, so they stop working too, unless the address includes loopback (`0.0.0.0`).

### What protects it

- **Host and origin.** Behind the proxy, any `Host` that is not empty may name the server, and `Origin` must be that same host. A page of another site cannot set the header, and still needs the credentials. With another address bound, the allowed hosts also include that name, or any host for a wildcard.
- **Failed logins.** After three failures a username waits, twice as long each time, up to 60 s. Unknown names do the same. So anyone who knows a username can keep it at `429`: behind a proxy every client looks the same, and Finn cannot limit by source. It ends when the wait passes and the user signs in.
- **Programs of this machine.** Any local process can set the header itself. Only the proxy should reach the port, and the credentials are still required.

The API with the Bearer token does not change with any of this.

## Events

`GET /v1/sessions/ID/events` is a stream of Server-Sent Events. Each event has its kind as the SSE `event:`, its id as `id:`, and its JSON as `data:`. The stream has no heartbeat and stays quiet while the model thinks, so read it with no read timeout (with Agentica's `std/http`, `read_timeout_ms: 0`).

| Event | When |
|---|---|
| `turn_started` | a turn starts with a user message, or with a wake from an extension or a child session ([its fields](#fields-of-turn_started)) |
| `text_delta`, `thinking_delta` | a piece of the model's answer or thinking |
| `tool_started`, `tool_finished` | a tool call starts and ends, with its output and the diff of an edit; `session` names the child session whose call it is |
| `approval_requested`, `approval_resolved` | a call waits for an answer, and gets one; `session` on the request names the child session whose call asks |
| `question_asked`, `question_resolved` | the model asks the user and the turn waits, with no time limit; the end has the `answers`, or none when a client dismissed it or the turn stopped |
| `message_queued` | a message sent while the turn runs, or a parked wake that waits for the next user message (an empty `turn_id` past the wake cap or after a stop, durable across a restart and a branch and taken exactly once; a fork starts with none); a wake that waits in the queue of a turn that is stopped parks too, with no event of its own; `source` says who sent it when the user did not (`child:ID` or `extension`); `id` is the id of the user message when it has one |
| `message_delivered` | the turn read a queued message and sent it with the call it is making, after the tool results so far, as a user message; a turn that ended first starts the next one with its queued messages, and each is delivered when it starts (a reload of the session shows them joined as one message); `message_id` is the one of the `202` and `id` the id of the user message it became |
| `shell_started`, `shell_finished` | a command that a client ran in the session folder (`!CMD`) |
| `usage` | the tokens and the cost of a model call ([its fields](#fields-of-usage)) |
| `todos` | the model's whole todo list after a `todo_write` call: `{"todos": [{"content", "status"}]}` |
| `compaction_finished` | a fold of the history finished, by hand (`manual`, a compact a client sent) or past the limit (`auto`): the messages `from` to `to` were replaced by the summary in `text`; on the compat listener this is the app's `session.compaction.ended` |
| `turn_finished` | the turn ended, with its stop reason: `end_turn`, `max_tokens`, `refusal`, `cancelled`, `loop_guard` or `max_rounds` |
| `error` | a failure, as `{"kind", "message"}` |
| `resync` | the stream cannot go on from where you asked: read the session again |

An event id counts from 1 in each session, and stays valid across a restart of the server. To go on after a lost connection, send the last id you read as `Last-Event-ID`: the stream repeats no event and misses none. An id that is unknown or too old gets `resync`; so does one that needs a text or thinking delta from before a restart, since those are not kept.

A reader should ignore a key it does not know: newer servers may add some.

### Fields of `turn_started`

| Field | What it holds |
|---|---|
| `source` | who sent the message when the user did not: `child:ID` or `extension` |
| `messages` | the user messages that the turn starts from, each with its `id` and `text`; a user's turn takes parked wakes before its own |
| `message_id` | the id of the last of `messages`, a wake's included: the idle row of the turn hangs on it |
| `model`, `provider` | the ones that the turn runs; `provider` is the name of the API when the provider has none |

### Fields of `usage`

| Field | What it holds |
|---|---|
| `input`, `cache_read`, `cache_write`, `context` | the tokens of this call |
| `output` | the output of the whole session |
| `call_output` | the output of this call alone |
| `call_reasoning`, `call_answer` | its reasoning tokens and the rest, when the provider reports them apart |
| `output_ms` | the milliseconds from its first output to its end |
| `answer_ms` | from its first answer piece (text or a tool call) to its end |
| `reasoning_ms` | from its first thinking piece to its first answer piece |
| `cost`, `turn_cost`, `session_cost` | when the catalog has prices |
| `window` | the model's window in tokens, when it is known |
| `session` | the child session whose call it prices |
