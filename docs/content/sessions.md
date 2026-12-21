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

The file is `ID.md` in the folder the client runs in unless you give a path. With `/export` the path is the rest of the line, spaces kept; a relative path is from the client's folder, and `~` is your home folder. A file that exists is refused; `--force`, given first, replaces it in one step, so a failure keeps the old file. A link or a folder is never replaced. The file is made readable by you alone, and it holds what the session holds, with nothing hidden: the tool summaries are copied as they are, bash commands and MCP arguments included, so check the file before you share it. Each message is in a code fence, so its text cannot pass for a heading, and a control or bidi character is written as its code (`\u001b`), so the file shows nothing a terminal would act on. A line marks where the history was compacted.

## Name a session

`/rename TITLE` names the session: the lists of `finn`, `finn chat` and the web page show the title in place of the first message. The title is kept in the session file, up to 200 characters with something to show, and no control character, bidi control, line break or zero-width space, and it survives a restart, a fork and a compaction. `PATCH /v1/sessions/ID` takes it as `{"title": "..."}`, also while a turn runs.

## Archived sessions

An archived session is left out of the lists of `finn`, `finn chat` and the web page, and opens by its id (`--session ID` or `/resume ID`). The [OpenCode app](opencode-app.md#rename-archive-and-delete) archives and restores sessions, and so does `PATCH /v1/sessions/ID` with `{"archived": true}` or `false`; Finn's own clients have no command for it. The state is kept with the session and survives a restart; a fork of an archived session is not archived. Archiving or restoring counts as a change of the session, so it moves to the top of a list ordered by the last change, as in OpenCode.

## Send while a turn runs

A message you send while the model works waits in the turn's queue: the turn reads it before its next model call, so you can steer it. The full screen shows the message above the prompt until then, and draws it as a user message when the turn reads it. The queue holds 20 messages at most.

Every user message has an id, kept in the session file. `POST /v1/sessions/ID/messages` takes one as `"id"` (letters, digits, `_` and `-`, up to 128 characters) and answers the id the message has. Sending the same id to the session again starts no turn and answers the same id (whatever its text, as OpenCode does), so a client can repeat a send it is not sure of. Messages that wait while a turn runs and start the next one together keep one id each. A `PATCH` that names a `title` and other fields checks them together before anything is written. A message id from a branch you have left (after `/tree` or a rewind) can be sent again and starts a turn.

In `finn`, Alt+Enter sends a message after the turn ends instead.

A turn stops after 500 tool rounds (`max_rounds`), and the loop guard (`loop_guard`) stops it sooner when the same one to three tool rounds, with the same calls and results, come three times in a row.

## Images

A message can carry images beside its text, for a model that takes them: `POST /v1/sessions/ID/messages` takes `"images": [{"data": "BASE64", "name": "shot.png"}]` (`name` is optional, only shown), and a message of images alone has `"text": ""`. The server reads the type from the first bytes of each image (PNG, JPEG, GIF or WebP; never from the name or from what the client says) and sends the model the text first and then the images in order, natively: Anthropic `image` blocks, chat completions `image_url` and Responses `input_image` parts with a base64 data URL. There is no resizing and no OCR: an image the provider refuses is the provider's error, and when a request fails as invalid while the history has images, the error says that an image may be the cause and how to go on (`/tree` back before it, or a fork from before it).

A model takes images when the models.dev catalog lists `image` among its input types (for a ChatGPT login, those of the same OpenAI model), when its provider lists it under `image_models` in the config file ([Providers](providers.md#your-own-provider)), or when `FINN_IMAGE_MODELS` names it ([Configuration](config.md)). A model that nothing says anything about is taken to have none for a new image: the message is refused with `image.unsupported` (`409`) before anything is stored or sent, and says how to turn it on, so a client keeps its draft. A message sent while a turn runs is checked against the model that turn started with, since a switch with `/model` or `PATCH` applies from the next turn. A history with images goes on with a model that is not known to take them (the catalog may not have loaded yet), and is refused with `image.unsupported` only for a model that the catalog lists as text only: switch back to a model that takes images, or fork the session from before the images. Messages that waited while the model changed are checked again when the next turn starts: when the new model cannot take their images, or the history's, the whole queue is dropped and told with `queue_dropped`, as a stop does; a note from a job or a subagent that cannot start a turn for the same reason is told the same way.

The limits keep every request inside what the strictest provider takes (5 MB of base64 for an image; 20 MB for a request on Amazon Bedrock): 3.75 MB for an image (`FINN_MAX_IMAGE_BYTES`), 12 MB of images for a request, which sends those of the whole history again (`FINN_MAX_REQUEST_IMAGE_BYTES`), and, fixed, 20 images for a message and 100 for a request; a byte setting is at most what a record of the session file can hold. Past a limit the message is refused with `image.too_large` (`413`) naming the setting; so is a message whose record, text and images together, would be over the 16 MiB line of the session file, also in the queue of a running turn; bytes that are not an image, not base64, or a file that ends before its header, are `image.invalid` (`400`). A body of a message with images may be 20 MiB.

The session file keeps each image as base64 in the record of its message, so reopening, forking and exporting need no original file; a session with many large images is a large file (up to 16 MiB for the line of one message), which a load reads whole. The history and the events (`message_queued`, `message_delivered`) tell each image by `media_type`, `size` and `name`, never its bytes, and an export has a line for each image. A compaction folds an image of the span into its summary request as a note of its type and size, so the summary does not describe it; an image of a message the compaction keeps is sent again. A message sent while a turn runs, with images, queues like any other and reaches the model with its images; one that the turn did not read when it stopped is dropped with its images. A Finn from before images, opening such a file, shows the messages with their text and sends the model no image; the record of a queued message with an image is one it cannot read, so it skips that round.

The model can also look at an image by itself: `read_file` on a PNG, JPEG, GIF or WebP file, known by its first bytes, gives the image with the result, so you can ask it to describe the pictures of a folder. The approval rules are those of any `read_file`. Anthropic and the Responses API get the image inside the tool result; chat completions, which takes only text there, gets it in a user message after the results. The limits above hold, and besides them a PNG over 8000 pixels wide or high is refused, and any image once the request has 20 (Anthropic holds more than that to a smaller size), until `/compact` folds them; past a limit, or with a model that is not known to take images, the call answers with an error and the turn goes on. After a switch to a model without images, those that tools read are left out of its calls and their text stays, so the session goes on. A `run_script` script cannot read images.

## Compaction

Past the limit — a percent of the model's context window (95 % by default), or a fixed context when one is set (below), whichever comes first — the history after the first task becomes one summary. The last round of the running turn stays whole, with its tool call and result. `/compact` folds the history now.

- `FINN_COMPACT_PERCENT` (else `compact_percent` of the user's config file, [Configuration](config.md#the-users-config-file)) sets that percent, from 1 to 100.
- `FINN_COMPACT_AT` (else `compact_at` of the user's config file) sets a fixed context in tokens, such as 400000, at which the history compacts, even when the window is not known; a fixed context past the window itself does not count, and the percent of the window limits instead.
- The window is the `context_window` of the model ([below](#limits-per-model)), else `FINN_CONTEXT_WINDOW` when set. Else, for a local server: llama-server's `/props`, then the provider's `GET /models`, then the models.dev catalog. For the other providers: the catalog, then `GET /models`.
- `FINN_COMPACT_MODEL` names the model that writes the summary, for the sessions on the server's own provider and API. Else, and for the other sessions, it is the session's model. Its tokens are not in the session's usage or cost.
- A session that moves to another model takes the window of that model at once: when the history is past its limit, it is compacted before the first call. The model that the session was on writes that summary, since it is known to take the history, and gets only the messages it was sent before; if it fails, or after a restart of the server or a move with `/tree`, the new one writes it. With a `FINN_COMPACT_MODEL` for the session, only that model writes summaries.
- On Anthropic, the history folds only between turns. Past the limit inside a turn, the rest of the turn sends no thinking blocks; only a refusal of the provider (below) folds inside a turn, and the kept messages lose their thinking blocks.
- A [skill](skills.md) that the folded part had loaded comes back after the summary.

Finn sets no limit of its own on the size of a request; the provider decides. If the provider refuses the next request as too large (HTTP 413), Finn shortens tool results for that request, even in sessions saved before artifacts existed, and tries again without rerunning tools. It does not silently shorten your messages. If the provider still refuses it as too large, or refuses it because it passes the model's context (the error names the context length), Finn folds the history into a summary as `/compact` does and asks again, once per turn; the retry runs only when no text of that call reached you yet. If the second request is refused too, or there is nothing to fold (a single huge first message), the turn ends with an error that suggests `/compact` (not after a failed summary), `/tree` to go back before the large input, or start a new session with a shorter input. The fold needs no known window, so it also runs when the window is unknown. It folds only older history: a large message of the running turn stays whole, so a refusal caused by it is not cured, and a failed summary ends the turn at once. A refusal that comes when the input plus the output limit passes the window may not be cured by the fold either.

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
