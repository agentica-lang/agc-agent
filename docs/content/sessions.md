---
title: Sessions
description: How Finn keeps a session, resumes it, goes back in its history, forks it, and folds a long history into a summary.
weight: 50
---

# Sessions

A session is one conversation in one folder: its messages, the model's answers and tool calls, and its settings (provider, model, thinking level). The server keeps it; a client attaches to it and draws it.

## Resume

A client starts a new session in the current folder, unless you name one:

```sh
finn --session ID
finn chat --session ID
```

In a session, `/resume` lists the other sessions, the last changed first, without the [archived](#archived-sessions) ones and those that hold no message yet (their files stay), and `/resume N` or `/resume ID` switches to one; it shows the session's turns as they were drawn: the thinking, the tool calls and how a turn ended. A session goes on when every client closes: the server keeps running its turn, and a client that attaches later sees what it missed.

`finn --delete ID` deletes a session and its file.

## Where it is kept

Each session is one file under `~/.local/share/finn/sessions/` ([Configuration](config.md#folders)), in JSON Lines, written as the session goes. It keeps every event but the text as it streams, in plain text, tool output and file contents included, until you delete it. The folder is readable by you alone. The server reads a session's file the first time a client asks for it.

Large [tool results](tools.md) are saved as private files next to the session, up to 256 artifacts per session. They are readable by ID even with file confinement on, survive a restart, and are removed with the session. A fork or clone copies artifacts referenced by the branch it copies.

A retained subagent of a session ([Sub-agents](tools.md#sub-agents)) is one more file here, named by its own id: it survives a server restart with the parent's file, but the session list never shows it. In `finn`, child subagent tool calls stay out of the main transcript (open `/agents` or press `F4` to inspect a child's read-only transcript, or stop a running child), while child approval prompts still appear on the parent's screen and a fixed line above the prompt names running children.

## Go back: the tree

A session is a tree. `/tree` shows your messages, with a branch one step in.

- `/tree N` goes back to before message N: your next message starts a branch from there.
- `/tree N+` goes back to after the answer to message N.

Nothing is lost: the other branches stay in the file, and `/tree` shows them. A wake parked for the next user message stays with the session across a `/tree` move and a restart, and is still taken exactly once; a consumed wake never comes back by moving.

## Fork and clone

- `/fork N` (or `/fork N+`) starts a new session with the history up to message N (or after its answer).
- `/clone` starts a new session with the whole history.

The new session keeps the folder, the system prompt, the provider, the model and the thinking level. It starts with no parked wakes: wakes waiting in the original session stay there and are not cloned.

## Export

`/export [PATH]` in either client, or `finn export SESSION [PATH]`, writes the branch the session is on to a Markdown file: the title and date, your messages and the answers in order, each tool call on one line (its name, what it was called on, and ok or error, without its output), and the todo list. The other branches of the tree are left out.

The file is `ID.md` in the folder that the client runs in, unless you give a path. A relative path is from that folder, and `~` is your home folder. With `/export`, the path is the rest of the line, spaces kept.

- A file that exists is refused. `--force`, given first, replaces it in one step, so a failure keeps the old file.
- A link or a folder is never replaced.
- Only you can read the file.

**Check the file before you share it.** It holds what the session holds, with nothing hidden: bash commands and MCP arguments are copied as they are.

Each message is in a code fence, so its text cannot pass for a heading. A control or bidirectional character is written as its code (`\u001b`), so nothing acts on your terminal. A line marks where the history was compacted.

## Name a session

`/rename TITLE` names the session: the lists of `finn`, `finn chat` and the web page show the title in place of the first message. The title is kept in the session file, up to 200 characters with something to show, and no control character, bidi control, line break or zero-width space, and it survives a restart, a fork and a compaction. `PATCH /v1/sessions/ID` takes it as `{"title": "..."}`, also while a turn runs.

## Archived sessions

An archived session is left out of the lists of `finn`, `finn chat` and the web page, and opens by its id (`--session ID` or `/resume ID`). The [OpenCode app](opencode-app.md#rename-archive-and-delete) archives and restores sessions, and so does `PATCH /v1/sessions/ID` with `{"archived": true}` or `false`; Finn's own clients have no command for it. The state is kept with the session and survives a restart; a fork of an archived session is not archived. Archiving or restoring counts as a change of the session, so it moves to the top of a list ordered by the last change, as in OpenCode.

## Send while a turn runs

A message you send while the model works waits in the turn's queue: the turn reads it before its next model call, so you can steer it. The full screen shows the message above the prompt until then, and draws it as a user message when the turn reads it. The queue holds 20 messages at most.

Every user message has an id, kept in the session file. `POST /v1/sessions/ID/messages` takes one as `"id"` (letters, digits, `_` and `-`, up to 128 characters), and answers the id that the message has.

- Sending the same id to the session again starts no turn and answers the same id, whatever its text. So a client can repeat a send that it is not sure of.
- Messages that wait while a turn runs, and start the next one together, keep one id each.
- An id from a branch that you left (after `/tree` or a rewind) can be sent again, and starts a turn.

A `PATCH` that names a `title` and other fields checks them together before anything is written.

In `finn`, Alt+Enter sends a message after the turn ends instead.

A turn stops after 500 tool rounds (`max_rounds`), and the loop guard (`loop_guard`) stops it sooner when the same one to three tool rounds, with the same calls and results, come three times in a row.

## Images

A message can carry images beside its text, for a model that takes them. In the API, `POST /v1/sessions/ID/messages` takes them as base64; `name` is optional and only shown, and a message of images alone has `"text": ""`:

```json
{"text": "What is wrong here?", "images": [{"data": "BASE64", "name": "shot.png"}]}
```

The model gets the text first and then the images in order, in the native form of its API. The type comes from the first bytes of each image (PNG, JPEG, GIF or WebP), never from its name. Finn does no resizing and no OCR.

When a request fails as invalid while the history has images, the error says that an image may be the cause. Go back before it with `/tree`, or fork from before it.

### Which models take images

A model takes images when one of these says so:

- the models.dev catalog lists `image` among its inputs (for a ChatGPT login, that of the same OpenAI model);
- its provider lists it under `image_models` in the config file ([Providers](providers.md#your-own-provider));
- `FINN_IMAGE_MODELS` names it ([Configuration](config.md)).

For any other model, a message with images is refused with `image.unsupported` (`409`) before anything is stored or sent. The error says how to turn it on, and the client keeps your draft.

**After a change of model.** A history with images goes on with a model that is not known to take them, since the catalog may not have loaded yet. It is refused only for a model that the catalog lists as text only: switch back, or fork the session from before the images.

**While a turn runs.** A message is checked against the model that the turn started with, since a change of model applies from the next turn. Messages that waited are checked again when that turn starts. When the new model cannot take their images, or those of the history, the whole queue is dropped and told with `queue_dropped`, as a stop does. So is a note from a job or a subagent that cannot start a turn for that reason.

### Limits of images

| Limit | Value | Setting |
|---|---|---|
| one image | 3.75 MB | `FINN_MAX_IMAGE_BYTES` |
| images in a request, those of the whole history included | 12 MB | `FINN_MAX_REQUEST_IMAGE_BYTES` |
| images in a message | 20 | fixed |
| images in a request | 100 | fixed |
| a message in the session file, text and images | 16 MiB | fixed |
| the body of a message with images | 20 MiB | fixed |

The values fit the strictest provider: 5 MB of base64 for an image, and 20 MB for a request on Amazon Bedrock. A byte setting is at most what a record of the session file can hold.

Past a limit, the message is refused with `image.too_large` (`413`), which names the setting. Bytes that are not an image, not base64, or cut before the end of the header are `image.invalid` (`400`).

### Where images are kept

The session file keeps each image as base64 in its message, so reopening, forking and exporting need no original file. A session with many large images is a large file, which a load reads whole.

- **History and events** tell each image by `media_type`, `size` and `name`, never its bytes. An export has a line for each.
- **A compaction** tells the summary only the type and size of the images it folds, so the summary does not describe them. An image of a message that it keeps is sent again.
- **A queued message** reaches the model with its images. One that the turn did not read when it stopped is dropped with them.
- **A Finn from before images** shows such messages with their text, and sends the model no image. It cannot read the record of a queued message with an image, so it skips that round.

### Images that the model reads

The model can look at an image by itself: `read_file` on a PNG, JPEG, GIF or WebP file gives the image with the result. So you can ask it to describe the pictures of a folder. The approval rules are those of any `read_file`, and a `run_script` script cannot read images.

The limits above hold, and two more: a PNG over 8000 pixels wide or high is refused, and so is any image once the request has 20, until `/compact` folds them. Anthropic holds more than 20 to a smaller size. Past a limit, or with a model that is not known to take images, the call answers with an error and the turn goes on.

After a change to a model without images, those that tools read are left out of its calls and their text stays, so the session goes on.

Anthropic and the Responses API get the image inside the tool result. Chat completions takes only text there, so it gets the image in a user message after the results.

## Compaction

Past the limit — a percent of the model's context window (95 % by default), or a fixed context when one is set (below), whichever comes first — the history after the first task becomes one summary. The last round of the running turn stays whole, with its tool call and result. `/compact` folds the history now.

- `FINN_COMPACT_PERCENT` (else `compact_percent` of the user's config file, [Configuration](config.md#the-users-config-file)) sets that percent, from 1 to 100.
- `FINN_COMPACT_AT` (else `compact_at` of the user's config file) sets a fixed context in tokens, such as 400000, at which the history compacts, even when the window is not known; a fixed context past the window itself does not count, and the percent of the window limits instead.
- The window is the `context_window` of the model ([below](#limits-per-model)), else `FINN_CONTEXT_WINDOW` when set. Else, for a local server: llama-server's `/props`, then the provider's `GET /models`, then the models.dev catalog. For the other providers: the catalog, then `GET /models`.
- `FINN_COMPACT_MODEL` names the model that writes the summary, for the sessions on the server's own provider and API. Else, and for the other sessions, it is the session's model. Its tokens are not in the session's usage or cost.
- A session that moves to another model takes the window of that model at once: when the history is past its limit, it is compacted before the first call. The model that the session was on writes that summary, since it is known to take the history, and gets only the messages it was sent before; if it fails, or after a restart of the server or a move with `/tree`, the new one writes it. With a `FINN_COMPACT_MODEL` for the session, only that model writes summaries.
- On Anthropic, the history folds only between turns. Past the limit inside a turn, the rest of the turn sends no thinking blocks; only a refusal of the provider (below) folds inside a turn, and the kept messages lose their thinking blocks.
- A [skill](skills.md) that the folded part had loaded comes back after the summary.

### When the provider refuses the size

Finn sets no limit of its own on the size of a request; the provider decides. When it refuses one, Finn tries to go on:

1. **Too large (HTTP 413).** Finn shortens tool results for that request and asks again, without running the tools again. It never shortens your messages.
2. **Still too large, or past the context of the model.** Finn folds the history into a summary, as `/compact` does, and asks again. This happens once per turn, and only when no text of that call reached you yet. It needs no known window.
3. **Refused again, or nothing to fold.** The turn ends with an error that says what you can do: `/compact`, `/tree` to go back before the large input, or a new session with a shorter one.

A fold does not help in every case. It folds only older history, so a large message of the running turn stays whole. It may not help either when the input fits, but not together with the output limit. A summary that fails ends the turn at once.

To stop a turn, see [CLI and TUI](cli.md#stop).

### Limits per model

`models` of the user's config file gives single models limits of their own, by the name of the provider and the id of the model:

```json
{
  "models": {
    "chatgpt/gpt-6.3-astra": { "context_window": 400000, "compact_at": 350000 },
    "opencode-go/muse-ember-1.1": { "compact_percent": 80 }
  }
}
```

- `context_window` is the window of the model in tokens, in place of the one that its provider or the catalog gives. Finn does not check that the provider takes that much.
- `compact_at` and `compact_percent` mean what they mean for the server. A model that sets one of them takes neither from the server, also when a variable sets it: with only `compact_at`, the percent is 95.
- A model that is not listed, or sets only `context_window`, compacts by the limits of the server.
- A model whose window is not known and that sets only `compact_percent` has nothing to take the percent of: give it a `context_window` or a `compact_at` too.
- A name with no provider stops the start; a provider that is not offered gives a warning in the log. A local server without `FINN_MODEL` is `local/default`.
