# OpenCode API fixtures (phase 0)

Recorded on 2026-12-11 from the installed `opencode` binary (v2.2.6, `opencode serve` on 127.0.0.1:4096 with an isolated HOME/XDG and an empty git workdir), with Basic auth user `opencode`.
Response bodies are as sent, apart from the sanitization below; shapes were cross-checked against the `.references/opencode` checkout at `5c46f60e` (server 2.5.1, `packages/protocol/src/groups/` and `packages/schema/`), and version differences are noted where found.
Sanitized: `pid` → 4242, `hostname` → `fixture-host`, `ses_`/`prj_`/`evt_`/`per_`/`msg_` ids → `*_fixture…` placeholders, session `time.*` → `1700000000000`, the workdir → `/fixture-work`, the config/home paths → `/fixture-config`/`/fixture-home`, and the port in `urls` → 4096. No password, token or real path remains.
`model.list.json` is truncated to its first 2 entries (the full catalog is megabytes and churns with upstream updates); `provider.list.json` is empty because the capture environment configured no provider.

## Captured inventory

| Fixture | Request | Status | Notes |
|---|---|---|---|
| `info.unauthorized.json` | `GET /api/info` without credentials | 401 | `{"_tag":"UnauthorizedError",…}`, the shape Phase 1 already answers |
| `info.json` | `GET /api/info` | 200 | `capabilities.persistentPty` is `true` upstream; Finn answers `false` |
| `location.json` | `GET /api/location?location[directory]=…` | 200 | `{directory, project}` for the requested folder |
| `project.list.json` | `GET /api/project` | 200 | projects derived from the session folders |
| `agent.list.json` | `GET /api/agent` | 200 | builtin agents (`build`, `plan`, …) |
| `model.list.json` | `GET /api/model` | 200 | truncated to 2 entries, see above |
| `provider.list.json` | `GET /api/provider` | 200 | empty in the capture environment |
| `config.json` | `GET /api/config` | 200 | the server's own config paths |
| `session.create.json` | `POST /api/session` with `location.directory` | 200 | `PublicSessionInfo` wrapped in `data` |
| `session.list.json` | `GET /api/session?location[directory]=…` | 200 | `{data, cursor:{previous,next}}` |
| `session.get.json` | `GET /api/session/:id` | 200 | same session as created |
| `session.active.json` | `GET /api/session/active` | 200 | `{"data":{}}` when nothing runs; 2.5.1 types a running one as `{"type":"running",…}` |
| `session.messages.empty.json` | `GET /api/session/:id/message` | 200 | `{data:[], cursor:{}}` before any prompt |
| `permission.requests.json` | `GET /api/permission/request?location[directory]=…` | 200 | the location-wrapped pending-permission list, empty here |
| `session.permissions.json` | `GET /api/session/:id/permission` | 200 | empty pending list for the session |
| `session.diff.json` | `GET /api/session/:id/diff` | 200 | empty before any change |
| `prompt.accepted.json` | `POST /api/session/:id/prompt` `{"text":"hello"}` | 200 | answers the inbox user item at once (`delivery:"steer"`), even with no provider configured |
| `interrupt.idle.json` | `POST /api/session/:id/interrupt` | 200 | `interrupted:false` when nothing runs |
| `event.connected.sse` | `GET /api/event` (first frame) | 200 | in 2.2.6 the frame is `{id,type,data:{}}`; the 2.5.1 schema adds `created` and `data.stream` |
| (no fixture) | `DELETE /api/session/:id` | 204 | empty body |

A prompt with no provider configured is still accepted with 200; its execution failure arrives later as an event, which this capture did not record (the event stream was subscribed after the prompt), so the happy-path streaming sequence remains to capture when Phase 3 implements it.

## Called by the app, not captured here

From a static pass over `packages/app` (its `runtime/server` sync and session screens), on top of what is captured above: session inbox list/update/cancel, background and wait; file list/read/find/write/watch; MCP list/connect/disconnect and app-resource calls; plugin list/check/update; shell list/get/output; VCS status/branch/diff; worktree list/create/remove; project update; integration list/connect/oauth (connect, status, cancel) and command connect; credential list/create/update/activate/remove; experimental secret list/set/remove and flag get; job list/cancel; session form list/reply/cancel and a permission reply; config shells and the experimental config update; machine file list/read/ticket; and the terminal (PTY) endpoints the desktop app uses.
Each of those closes during its own phase by comparing Finn's answer with the generated client (`packages/client/src/promise/generated/`) decoding it, and adding its fixture here then.
