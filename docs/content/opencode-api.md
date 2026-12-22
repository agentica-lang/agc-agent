---
title: OpenCode API
description: The part of the OpenCode v2 API that Finn answers on its second listener, for people who build on it or debug the OpenCode app. Routes, events, approvals and known limits.
weight: 115
---

# OpenCode API

With `FINN_COMPAT_PASSWORD` set, Finn opens a second listener that speaks the OpenCode v2 API. The OpenCode app uses it.

This page is for a program that talks to that listener, or for finding out why the app does something. To use the app, read [OpenCode app](opencode-app.md).

The API was compared with OpenCode 2.5.1. Finn's own API, `/v1`, does not change with this listener.

## Connect

Every route needs HTTP Basic auth: user `opencode`, and the password of `FINN_COMPAT_PASSWORD`.

| Variable | Default | What |
|---|---|---|
| `FINN_COMPAT_PASSWORD` | none | the password; without it there is no listener |
| `FINN_COMPAT_HOST` | `127.0.0.1` | the address it listens on |
| `FINN_COMPAT_PORT` | `4096` | its port; when it is taken, the server does not start |
| `FINN_COMPAT_CORS` | none | more browser origins that may call it, separated by commas |

```sh
curl -s -u "opencode:$FINN_COMPAT_PASSWORD" http://127.0.0.1:4096/api/info
```

**It is plain HTTP.** Outside this machine, anyone on the path can read the password. Leave it on loopback and reach it through a tunnel or an HTTPS proxy, use a long password, and turn the approvals on.

**Pages on `localhost` are allowed**, as in OpenCode. A page that the browser opens there can start work if it knows the password, so the password is the only protection.

## Read

A read may name a location, with `location[directory]` or the `x-opencode-directory` header. Then it answers for the sessions of that folder, and for the children whose root session is there. With no location it covers every session, and the reads of a folder use the server's working folder.

| Route | What it answers |
|---|---|
| `GET /api/info` | the server; a CORS preflight reflects the headers that the browser asks for |
| `GET /api/session` | the sessions, children included |
| `GET /api/session/ID` | one session |
| `GET /api/session/active` | the sessions that work now |
| `GET /api/session/ID/inbox` | the user messages that wait, with their text |
| `GET /api/session/ID/context` | the messages from the last compaction on |
| `GET /api/experimental/session/ID/context/usage` | the tokens of the context |
| `GET /api/experimental/session/ID/context/raw` | the raw index of the context |
| `GET /api/skill`, `GET /api/mcp`, `GET /api/command` | the skills, the MCP servers and the slash commands of a location |
| `GET /api/permission/request` | the approvals that wait in a location |
| `GET /api/form` | the [questions](#questions) that wait in a location |
| `GET /api/experimental/job`, `GET /api/shell` | the background jobs and the running shells |

The messages of a session, one message by its id, the models, providers, agents, locations, projects and the config can be read too. Any other route of `/api/*` answers an error in the shape of OpenCode.

The totals of the context usage are the prompt of the last model call when Finn measured one, and an estimate from the messages otherwise. Its steps hold that one call.

These answer empty, since Finn has nothing to put there:

- `GET /api/experimental/usage/limits`: there is no login of the OpenCode Console.
- `POST /api/rpc/opencode.goal/get`: Finn has no goals.
- `GET /api/experimental/push`: no device is registered.

### Child sessions

- `GET /api/session` gives children with their `parentID`. Filter by that id for the children of a session, or `parentID=null` for the roots.
- A child keeps its own working folder and shares the `projectID` of its root session.
- The `directory` and `project` filters of the list match either folder, the child's or its root's.
- `GET /api/session/active` matches either folder only by location. It ignores bare `directory` and `project` parameters.

## Write

Every write needs the password and `Content-Type: application/json`. When it carries an `Origin`, that origin must be allowed, so a page cannot post a form. A body is at most 20 MiB.

| Route | What it does |
|---|---|
| `POST /api/session` | creates a session, with `title` and `location.directory` |
| `POST /api/session/ID/prompt` | sends a message |
| `POST /api/session/ID/interrupt` | stops the turn: `{"interrupted": true}`, or `false` when nothing runs |
| `POST /api/session/ID/compact` | folds the history now |
| `PATCH /api/session/ID` | renames with `title`, archives or restores with `archived` |
| `DELETE /api/session/ID` | stops the turn and deletes the session |
| `POST /api/session/ID/agent`, `/model` | takes only the `build` agent, and a model that the server offers |

`PATCH` and `DELETE` answer `204`. A `PATCH` checks both fields before it applies either, and a running turn goes on.

A write takes the folder of its session, as in OpenCode, and ignores a directory that the request names. The reads of one session do not: they answer `404` for a session of another directory.

A server that is stopping answers `503` `ServiceUnavailableError` to a create, a prompt and a compact. Interrupt, delete and the reads stay open.

### Create a session

The app gives the id, which starts with `ses_`. An id that exists answers that session, unchanged. The folder passes the checks of `POST /v1/sessions`, and a relative one is a `400`.

### Send a prompt

The app gives the message an id that starts with `msg_`.

- The same id again in the same session returns the first answer and starts no turn.
- An id that another session used is `409` `ConflictError`.
- The turn is detached: closing the app does not stop it.
- `delivery: "queue"` is handled as `steer`.
- A prompt of blanks only is a `400`. OpenCode takes it, but Finn never sends an empty message to a model.

The server remembers up to 10,000 ids of messages for the `409`, and starts again past that. After a restart or past that number, a repeat in its own session is still recognized, but an id of another session is not. The id of a session that is gone is free again.

### Files of a prompt

| `uri` in `files` | What happens |
|---|---|
| `data:` with an image in base64 | goes to the model after the text, in order, with its name ([limits](sessions.md#images)) |
| `file:` (picked with `@`) | is dropped: the text holds its `@path`, and the model reads it with its own tools and rules |
| any other `data:`, or `media:` | `400` |

A prompt of images alone is taken. An image that cannot go (over a limit, not an image, or a model that takes none) is a `400` `InvalidRequestError` that says why, and nothing is stored.

A model that takes images has `image` in `capabilities.input`, so the app lets the user attach one. The message reads back with a line `[Image: name]` for each image, without its bytes.

### Compact

It answers the compaction item with the given `msg_` id and delivery (`steer` by default), also when there is nothing to fold.

- While work runs, it is `409` `ConflictError`. So is an id that another session used.
- The same id again answers without folding again.
- A summary that fails is `500` `UnknownError` with the reason. The history stays whole, so the call can be tried again.

### Refused, or without effect

- A typed `400`: agents and skills in a prompt, a file that is not an image, `resume: false`, `parentID`, permissions (an empty list is as none), and a model `variant`.
- `204` and nothing else: `view`, `background`, and the cancel of an inbox message.
- Not served: forking a session, and `POST /api/shell`.

## Files and folders

The routes that take a path leave out what a deny rule of `read_file` hides.

### List and find

`GET /api/fs/list` gives the children of a folder, and `GET /api/fs/find` ranks the files or folders under the location. Both give names, never contents:

```json
{"location": {"directory": "/home/me/app"}, "data": [{"path": "src/", "type": "directory"}]}
```

Paths are relative to the location: a folder outside it starts with `..`, and a folder ends in `/`.

| | `list` | `find` |
|---|---|---|
| Takes | `path`, absolute or relative; the location by default | `query`, `type` (`file` or `directory`), `limit` (50) |
| Reaches | any folder that the server can read | what is under the location |
| Hidden names | listed | left out |
| Links | left out | left out |
| Order | folders, then files, by name | names that start with the query, then paths that hold it, then those with its letters in order; shorter first |
| Bounds | 5000 entries, about 2 s | 5000 files, 2000 folders, about 2 s |

A find also leaves out `node_modules`, `deps`, `target`, `dist`, `build` and `__pycache__`. It never uses your [files command](config.md#the-files-command). From a huge folder it is cut short.

| Error | When |
|---|---|
| `404` `FileNotFoundError` | the folder does not exist, or is a file |
| `404` `LocationNotFoundError` | the location is not a folder |
| `400` | no `query`, another `type`, or a `limit` that is not a positive number |

### Read an image

`GET /api/fs/read/PATH` gives the bytes of a PNG, JPEG, GIF or WebP of up to 20 MB, with `ETag` and ranges. The type comes from its first bytes. The app uses it to show a Markdown image of a message.

`PATH` is relative to the location, or absolute with its first `/` escaped as `%2F`. Any other file, a missing one or a hidden one is `404` `FileNotFoundError`. The deny rules are those of the location and of every session folder that holds the file, for its path and its real path.

`GET /api/experimental/media/HASH` serves an image attached to a message, by the SHA-256 of its bytes (`media:HASH` in message files). It takes no path, so no deny rule applies to it.

### Read a file of a session folder

Under `/api/experimental/machine/file`, with absolute paths:

- `GET /list?path=PATH` lists a session folder.
- `POST /ticket?path=PATH` gives a `/read` URL for one file.

Treat that URL as a password: anyone with it can read that file for five minutes. The server checks the path and the deny rules again at each read.

## Background commands

A background job is also a shell of the app, with one id for both: `sh_SESSION_job-N_STARTED`, the start in milliseconds.

| Route | What it does |
|---|---|
| `GET /api/shell/ID` | its status |
| `GET /api/shell/ID/output` | a page of its output |
| `DELETE /api/shell/ID`, `POST /api/experimental/job/ID/cancel` | kills its process group, waits up to 3 s for the end, and answers `204` |

- **Reading on.** Ask from byte `cursor` (0 by default) for `limit` bytes (65536 by default, 1 MiB at most). Go on from the `cursor` of the answer while it is under `size`.
- **Characters.** A page never cuts a UTF-8 character. When a running command has written only part of one, the `cursor` stays: wait a little before the next read.
- **After a stop.** Unlike OpenCode, a `DELETE` keeps the record and the output, which the model can still read. It answers `204` for a job that ended or is not known too.
- **Unknown id.** A read is `404` `ShellNotFoundError`.
- **Location.** When the request names one, the lists and the `/api/shell/ID` routes look only in its sessions, by their own folder or that of their root session. The cancel of a job ignores it.

## Approvals

Finn asks before a call that no rule allows, and the app shows it as a request.

- `permission.asked` tells of a new one, and `permission.replied` that it ended.
- `GET /api/session/ID/permission` lists the ones that wait in a session, so the list is right after the app connects again.
- `GET /api/session/ID/permission/REQUEST` gives one that waits, or `404`.
- `GET /api/permission/request` lists those of a location, each with its session.

A request of a subagent is in the session of its parent, with a message that names the subagent.

| Field | What it holds |
|---|---|
| `action` | `bash`, `edit` (a write, an edit or a patch), `read`, `webfetch`, or the name of the tool |
| `resources` | the whole command or path |
| `metadata.input` | the tool, and what it would write: the content, the old and new text, the patch or the request |
| `save` | for a command, the pattern that `always` allows (`ls *`) |

### Answer

`POST /api/session/ID/permission/REQUEST/reply` takes `{"decision": "..."}`:

- `once` allows the call.
- `always` allows it for this session: the same call, or for a command the pattern of `save`. It never stores a rule.
- `reject` refuses the call.

A change under `.git/` or `.finn/` always asks: it has no `save`, and `always` is a `400`. Any other body or spelling is a `400` too, and allows nothing.

A request that does not wait in that session is `404`. The id carries a digest of the call, so a call that got the same number after a restart is not answered by mistake.

`permission.replied` comes however the request ended: an answer from the app, the terminal or `/v1`, the timeout, a stop, or the end of the turn.

The auto-approve setting of the app answers `once` to every request by itself. Finn cannot tell. Permissions cannot be created through this API, and the rules are not served.

## Questions

With [`questions`](config.md) on, the model can ask the user. The app shows it as a form with the title `Questions`, and the turn waits with no time limit.

| Route | What it does |
|---|---|
| `GET /api/session/ID/form` | the forms that wait in a session |
| `GET /api/session/ID/form/FORM` | one that waits, or `404` |
| `POST /api/session/ID/form/FORM/reply` | answer it: `204` |
| `DELETE /api/session/ID/form/FORM` | dismiss it and stop the turn: `204`. With `?message=...` the model reads the message and goes on |

A form has a field for each question, `q0`, `q1` and so on. A `string` field takes one text, and a `multiselect` one a list. Both take text that is not among the options. Leave out the key of a question to give no answer:

```json
{"answer": {"q0": "Postgres", "q1": ["Lint", "Tests"]}}
```

The errors are those of OpenCode:

- `404` `FormNotFoundError`: no such form in that session.
- `409` `FormAlreadySettledError`: it was answered or dismissed before.
- `400` `FormInvalidAnswerError`: a key or a value that does not fit. The form still waits.

`form.replied` and `form.cancelled` come whoever ended it. Forms of other kinds do not exist in Finn, and one cannot be created through this API.

## Events

`GET /api/event` is the stream that the app follows, as Server-Sent Events. Each frame is `data: {json}` with `id`, `created`, `type`, `location` and `data`.

- The first frame is `server.connected`.
- A `: heartbeat` comment comes every 15 seconds, since the app drops a stream that is silent for 45.
- `types` limits the events: `?types=session.created&types=session.deleted`. A name that OpenCode 2.5.1 does not know, a comma list or an empty value is a `400`.
- A `HEAD` gets the headers and no stream.
- There is no replay and no `Last-Event-ID`, as in OpenCode. Open the stream, then read the messages.

### What it tells

| Events | When |
|---|---|
| `session.created`, `session.deleted` | a session is made or deleted; a fork made with `/v1` is not told |
| `session.renamed`, `session.archived`, `session.unarchived` | those changes |
| `session.execution.started` | a turn starts |
| `session.execution.succeeded`, `.failed`, `.interrupted` | it ends; `.failed` has the error |
| `session.usage.updated` | after each model call |
| `session.step.*`, `session.text.*`, `session.reasoning.*`, `session.tool.*` | the answer as it is made |
| `session.inbox.enqueued`, `.delivered`, `.cancelled` | a user message waits, is read by the turn, or is dropped |
| `session.compaction.ended` | the history was folded, by hand or past the limit |
| `shell.created`, `shell.exited`, `experimental.job.updated` | a background command starts or ends |
| `permission.asked`, `permission.replied` | [approvals](#approvals) |
| `form.created`, `form.replied`, `form.cancelled` | [questions](#questions) |

`location` is only on the events that happen in a folder: created, renamed, archived, unarchived, and those of a background command.

A child session sends only `session.created` (with `parentID`), `session.deleted` and the events of its background commands.

### The answer of a turn

All that the model does between two user messages is one assistant message. Its id is that of the user message it answers, with `.a` at the end. Its frames come in this order:

1. `session.step.started`, with the agent `build` and the model, then `session.step.first-token`.
2. A part for each run of text or reasoning: `.started`, `.delta` and `.ended`, which carries the whole text.
3. A part for each tool call: `session.tool.input.started`, `.input.ended`, `.called`, `.progress`, then `.success` or `.failed`.
4. `session.step.streamed`, then `session.step.ended`, or `session.step.failed` with the error (`aborted` for a stopped turn).

The parts are the same as in the read of the finished turn:

- Text or reasoning of blanks only is no part, and reasoning next to reasoning is one part.
- A call whose id was used before in the message gets another, as `call_0.1`.
- The calls of a child session are not in the message.
- A call that had not finished when the turn ended is `session.tool.failed`.

### User messages

Each user message of a turn is told before it is read. So a message from the terminal, `/v1` or a wake shows in the app as its own do.

- `session.inbox.enqueued`: it was sent into a running turn, or a turn starts from it.
- `session.inbox.delivered`: the turn reads it, which also ends the assistant message in progress.
- `session.inbox.cancelled`: it waited, and a stop dropped it.

The messages that a failed turn leaves unread are read by the next turn that starts from them. A message id of `/v1` that does not start with `msg_` gets `msg_~` in front, here and in the reads.

### The idle row

After each turn, the messages have an idle row with the id `<message id>.idle`. The message is the last user message that the turn read, which includes a wake and one that was steered in.

The app makes the id of that row from the event that ends the execution, by replacing `evt_` with `msg_`. So Finn names that event `evt_`, the id of the message without its `msg_`, and `.idle`.

### Joining a running turn

A read of a running turn gives what the stream has told so far, in the same order: the finished messages, the one in progress with its text and calls, and the user messages it read. The next frames extend those parts, so a client that joins late ends with the same as one that watched from the start.

One race is left, which OpenCode's server has too. A frame that arrives while the app applies a read can be lost or repeated. The next read corrects it.

### When a stream closes

At most 64 streams are open at once: the next one is `503` `ServiceUnavailableError`. A stream is closed when:

- its client is 4096 events behind, or takes no piece for 10 seconds;
- the server lost events for it;
- the server stops.

The app then opens it again and reads again. A stream does not hold the server or a session.

## Turns that stop or fail

The text that the model had already written stays in the history, followed by the stop or the error. The messages keep the order in which it was said, also after a restart.

The assistant message and the idle row of a failed turn carry its `error`, with the `type` and `message` that the stream and the terminal show.

## Known limits

**Sessions and lists**

- The `subpath` filter is not honored, and search is a plain match of text, without `%` or `_`.
- The cursors of a list are offsets, so a session updated between two pages can shift a page.
- In the list, `created` is the last update, and cost and tokens are zero. The read of one session has the real ones.
- The sessions whose folder was deleted are left out, and come back with the folder.

**Messages**

- The time of a message is the last update of its session.
- The `type` filter matches only user, assistant and idle messages.
- A turn is one assistant message, where OpenCode has one per model step. A message sent during the turn also ends one.
- A turn that says nothing has no message and, in the read, no idle row.
- A read gives no tokens, cost, times or snapshot for an assistant message. The end of its step in the stream has the tokens and the cost.
- The input of a tool call holds only the command, path or URL that its summary names.
- Reasoning between two texts of one round is one part in the read, before the text, and two in the events.
- Token counts mix the input of the last call with the output of the whole session.

**Subagents and the inbox**

- The calls of a subagent are in its own session. The call that started it does not carry its session id, so the app cannot open its steps from there.
- The inbox lists only what the stream told, and `DELETE /api/session/ID/inbox/ID` withdraws nothing.

**Models, agents and projects**

- The models have default capabilities, a default context limit and zero costs. Only `image` in the input is real.
- Only the `build` agent is offered, and its permissions are OpenCode's defaults, not Finn's rules.
- The providers have no `integrationID` or settings, and `GET /api/config` has no entries.
- The ids of projects and locations are made from the path of the folder.
- A message whose provider offers no model names no model.
