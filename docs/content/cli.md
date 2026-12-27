---
title: CLI and TUI
description: The finn commands, the slash commands of a session, the keys of the full screen, and the ! and @ shortcuts.
weight: 40
---

# CLI and TUI

Finn has two clients for a session: `finn`, a full-screen one, and `finn chat`, a line-mode one. Both start the server when none runs and leave it running when they quit.

## Commands

| Command | What it does |
|---|---|
| `finn` (or `finn tui`) | chat in this folder on the full screen; it needs a terminal |
| `finn chat` | chat in this folder, line by line |
| `finn -p TASK` | run one task and exit; `-p -` reads it from stdin |
| `finn serve` | run the server in the foreground (`--host NAME` binds another address, over `FINN_HOST` and `host` of the config file; [The web UI](server.md#the-web-ui)) |
| `finn login [PROVIDER]` | set up a provider with its key ([Providers](providers.md)); prints the result on the console when it ends, and Esc cancels with status 0 |
| `finn logout [PROVIDER]` | remove a stored key, or all of them |
| `finn user add NAME` | add a user for the web UI login ([Configuration](config.md#the-users-file)); the password is asked twice, hidden, and never an argument (`--password-stdin` reads the two lines from stdin, for scripts) |
| `finn user passwd NAME` | change a web user's password, asked the same way |
| `finn user list` | list the web users: names only, sorted |
| `finn user remove NAME` | remove a web user |
| `finn server ACTION` | `status`, `start`, `stop`, `restart` or `logs` of the server; `finn status`, `finn start`, `finn stop`, `finn restart` and `finn logs` work as top-level aliases |
| `finn export SESSION [PATH]` | write a session to a Markdown file ([Sessions](sessions.md#export)) |
| `finn docs [PAGE]` | list the pages of Finn's own documentation, or print one as Markdown, without its front matter; they are the files of `docs/content` in the install that runs, so they match its version. A name that is no page exits 1 with the list. [The skill `finn`](skills.md#the-finn-skill) gives the model the same pages |
| `finn --version` | the versions of the server and the client |

`finn --help`, `finn chat --help`, `finn tui --help`, `finn serve --help`, `finn server --help`, `finn export --help` and `finn docs --help` list every option.

### Options of a session

These work for `finn` and `finn chat`:

| Option | What it does |
|---|---|
| `--session ID` | resume that session ([Sessions](sessions.md#resume)); default: a new one |
| `--cwd DIR` | the folder of a new session (default: the current folder) |
| `--provider NAME` | the provider of a new session |
| `--model NAME` | the model of a new session |
| `--api NAME` | the model API of a new session: `openai` or `openai_responses` |
| `--profile NAME` | the [profile](tools.md#profiles) of a new session: the tools its model sees (default: `build`) |
| `--thinking` | show the model's thinking |
| `--yolo` | with the approvals on, allow the tool calls of the turns this client starts |
| `--state-dir DIR` | the folder of `server.json` (default: `FINN_STATE_DIR`) |

`finn chat` also takes `--delete ID` ([Sessions](sessions.md#resume)) and `--server-command` (the program that starts a server); `finn` with one of them runs `finn chat`.

### One task

`finn -p TASK` sends one task and exits when the turn ends. The answer goes to stdout and the rest to stderr. With the approvals on, a call that would ask is denied unless you add `--yolo`. The exit status:

- `0`: the turn ended normally, also after a denied call;
- `130`: the turn was cancelled;
- `1`: anything else, such as a failed send, a busy session or an empty task.

For a program that drives Finn, `--json` turns stdout into JSON lines, and everything else, the text included, goes to stderr, each message whole. The first line comes as soon as the session opens, so the caller can resume or steer it while the turn runs: `{"type":"session","session":"ID"}`. The last comes when the client exits, also after a failed send, or a failure before the session opens (with `"session":null`); only a wrong option (exit 2) writes none:

```json
{"type":"result","session":"ID","turn_id":"T","stop_reason":"end_turn","answer":"...","usage":{"input":15605,"output":122,"cache_read":15360,"cache_write":0,"context":15510,"cost":0.0025},"error":null,"exit":0}
```

`answer` is the text after the turn's last tool call. `stop_reason` is `end_turn`, `cancelled`, `max_tokens`, `max_rounds`, `loop_guard`, `refusal`, `error` or another reason the provider gave, and `null` when the turn did not end while the client watched it. `usage` sums the turn's own calls: `context` is the last call's, and `cost` is the turn's in USD (`null` without prices). `error` is the last `{"kind","message"}` the turn or the send failed with, and `exit` is the exit status.

`--detach` sends the task and exits as soon as the server takes it, without following the turn:

- **A new turn.** It runs on in the server with no client. Stderr says `[turn T started]`.
- **A turn that runs already.** With `--session ID`, the message is queued into that turn, which reads it after its running tool call. So another program can steer a session that a `finn -p` follows. Stderr says `[queued into turn T as M]`.

With `--json`, this line comes after the session line, and no result line follows (`message_id` is `null` for a new turn):

```json
{"type":"accepted","session":"ID","turn_id":"T","message_id":"M"}
```

Exit 0 means that the server took the task. A send that fails (no such session, a full queue) ends with the result line and exit 1. With `--session`, the session line names the id as given.

With the approvals on, a call that asks is denied once no client watches the session. A queued message also ends the `--yolo` of the `finn -p` that follows the turn, until that turn ends. `--detach` does not take `--yolo`.

### The server

`finn server stop` waits for the running turns to end (`FINN_DRAIN_MS`, a minute by default), and `--now` cancels them. The sessions are kept.

A server that does not take the request (one of another version, or one that does not answer) is stopped by the pid of its `server.json`, which stops its running turns. When it is still there after 30 s, the error names `finn server stop --now`, which forces it. The pid is used only when that process proves to be the server of the folder: it is Agentica, it started before `server.json` was written, and it holds the lock of that state folder.

`finn server logs` prints the end of the server's log, and `-f` follows it.

### Versions

The version of Finn is the UTC time of the commit it runs, `YYYYMMDDhhmmss`, and each one on `main` that changes more than `docs/`, Markdown files or `.github/` has the tag `finn-YYYYMMDDhhmmss`; a docs-only commit has none, and its version is the time of that commit. `bin/finn` reads it from git (or, in an archive without `.git`, from `bin/commit-time`) and passes it to the server and the clients in `FINN_VERSION`; a program started without it says `unknown`. It is the time of the last commit, so edits that are not committed show the same version, and a rebased or amended checkout may show as older.

A server keeps running the code it started with, so after a `git pull` it can be older than the client. The client then says which side is older. A server of the same protocol still serves it, with one line such as `the server runs an older Finn (20261101093000) than this client (20261118123456)`, and `finn server restart` starts the new one; a server of another protocol is not used, and the client says the same. `finn server status` shows the comparison next to the server's version.

A client that may not use a server of another version asks: `Restart it and go on? It keeps the sessions. [Y/n]`.

- **Yes** does what `finn server restart` does, and goes on.
- **No** prints why the server is not used, and exits 1.

When the server has running turns, the question says so (`It waits for 2 running turns to end`) and the default is no.

It asks only in a terminal, in `finn` and `finn chat` without `-p`. A script, a pipe or `finn -p` prints the line and asks nothing. There, `--restart` (or `FINN_RESTART=1`) answers yes: the restart waits for the running turns to end.

## Slash commands

Type them in either client:

| Command | What it does |
|---|---|
| `/new` | a new session in this folder |
| `/resume [N\|ID]` | list the other sessions that hold something; with a number or an id, switch to one |
| `/tree [N\|N+]` | the session's messages; `N` goes back before message N, `N+` after its answer |
| `/fork [N\|N+]` | a new session from before message N (or after its answer) |
| `/clone` | a new session with this one's history |
| `/export [--force] [PATH]` | write the session to a Markdown file ([Sessions](sessions.md#export)) |
| `/model refresh` | fetch the latest ChatGPT models and list them without changing the session |
| `/model [PROVIDER/]NAME` | change the model (and provider) from the next turn on; alone, pick or show it |
| `/thinking [low\|medium\|high\|default]` | show or change the thinking level |
| `/confine [on\|off]` | keep the file tools in the session folder, or let them reach any path; alone: show it |
| `/mcp [NAME \| reconnect NAME]` | the [MCP servers](mcp.md) with their states (`connecting`, `connected`, `failed` and why) in the side panel of `finn` with a cursor (see below; `finn chat` prints them); `/mcp NAME` lists the tools of one; `/mcp reconnect NAME` starts one again, such as a server that failed at the start (Tab completes the name in `finn`, the failed ones first); a failed server is also in the banner at the start of `finn` |
| `/jobs` | [background jobs](#the-jobs-panel) of this session in the side panel of `finn`: read output or kill a running job |
| `/agents` | the session's [subagents](tools.md#sub-agents) in a centered dialog of `finn` (or `F4`), with their states, models, profiles and places; Enter opens a read-only transcript of the selected child and `s` stops a running one |
| `/profile [NAME]` | change the [profile](tools.md#profiles) between turns (Tab completes it in `finn`); alone, list them (in the side panel of `finn`) |
| `/rename TITLE` | name the session: the lists show the title in place of the first message |
| `/compact` | fold the history into a summary now |
| `/login [PROVIDER]` | set up a provider (`finn`) |
| `/logout [PROVIDER]` | remove a stored key; alone, every one |
| `/mouse` | turn the mouse of `finn` off or on; off, the terminal selects text ([Copying text](#copying-text)) |
| `/logs [N]` | the last N lines (default 50) of the server log, read through the server, in the [side panel](#the-side-panel) of `finn`, where it follows the log (`finn chat` prints it); the warnings of the server show in a yellow banner when `finn` opens, which a click or Esc (empty prompt) closes |
| `/reload` | the server reads its config file, MCP servers, skills and `AGENTS.md` again, without a restart ([what it covers](config.md#reload)); the answer is one line and a line for each warning (in the side panel of `finn`) |
| `/stop` | stop the running turn |
| `/shortcuts` | the keys of the full screen, one row each, with the ones your `keys` map sets and the keys of the `/mcp` panel (in the side panel of `finn`) |
| `/help` | the list (in the side panel of `finn`) |
| `/quit` | leave; a session with something in it prints how to come back to it (`finn --session ID`, `finn chat --session ID`) |

Any other `/name` goes to the agent as a message, so `/name` of a [skill](skills.md) loads that skill, and a [slash command](#slash-commands) puts its prompt there. What `/tree`, `/fork` and `/compact` do is on [Sessions](sessions.md).

## Slash commands

A slash command is a prompt you keep in a file and send with `/NAME`. It is a file `NAME.md` in `~/.config/finn/commands/` (`$XDG_CONFIG_HOME/finn/commands/`), or in `.finn/commands/` of a [trusted](config.md#trusted-folders) project, which wins over yours with a warning.

```markdown
---
description: Review a change
---
Review $ARGUMENTS: look for bugs first, then for missing tests.
```

- `/review src/a.agc` sends the prompt with `$ARGUMENTS` replaced by `src/a.agc`. Without `$ARGUMENTS`, the text after the name goes after the prompt, after a blank line.
- The model gets the prompt; your history shows what you typed. The file is read again at each use. A `/name` of a [skill](skills.md) in the prompt loads that skill, as in a message you type.
- NAME is lowercase letters, digits, `-` and `_`; the front matter (only `description`) is optional, and the file holds at most 64 KiB. Another file there is skipped with a warning (a link counts only when it leads to a file inside the folder), and a broken one fails only its own name. With the approvals on, a change of the model under `.finn/` always asks ([why](security.md)).
- The clients' own commands keep their names: a `model.md` is skipped. A command wins over a [skill](skills.md) of the same name, with a warning.
- `/help` lists the session's commands, and `finn` suggests them after `/` (read when a session of another folder opens, and again on `/help`).

## Shell commands

- `!CMD` runs `CMD` in the session folder; the model gets its output with your next message.
- `!!CMD` runs it without giving the output to the model.

The command runs as the `bash` tool would, with a timeout of 10 minutes. It never asks: you typed it. The deny rules refuse it as they refuse a call of `bash` ([how](security.md#how-rules-check-bash)).

## Stop

`/stop`, Esc (`finn`) or Ctrl+C (`finn chat`) stops the running turn or shell command. Your messages that waited in its queue are dropped; the answer of a subagent or the note of a job that waited there goes with your next message. In `finn chat`, a second Ctrl+C leaves, and so does Ctrl+C when nothing runs.

## The MCP panel

`/mcp` in `finn` opens the [MCP servers](mcp.md) in a dialog over the session. The dialog has the keyboard until it closes.

| Key | What it does |
|---|---|
| Up, Down, `j`, `k` | move the cursor; the mouse wheel and the page keys scroll |
| `r` | connect the selected server again |
| `t`, Enter | list its tools by name; Enter on a tool shows its description |
| `l` | show the end of its log |
| `?` | show the keys of the panel, until Esc or `q` |
| Esc, Backspace | go back one level; Esc on the list closes the dialog |

## The jobs panel

`/jobs` in `finn` shows the session's 50 most recent [background jobs](tools.md#background-jobs) and any older ones still running. While jobs run, a line above the prompt shows their count, IDs and command previews (`◉ 1 job · job-2 make test`). The line and the open list refresh every two seconds, and a `bash` command that starts a job brings it in at once. With no running job and the panel closed, the line disappears and the list waits for the slower status refresh.

With the panel focused and the prompt empty, use Up and Down or `j` and `k` to select a job. Enter shows the tail of its output (up to 30,000 bytes); scroll with the arrows or PgUp and PgDn, press Enter to refresh, or Esc to return to the list. On the list, Delete asks to kill the selected running job and its process group. Press `y` to confirm or `n` or Esc to cancel. Esc on the list closes the panel.

## The subagents panel

`/agents` (or `F4`) in `finn` opens the session's [subagents](tools.md#sub-agents) in a dialog over the session. Each row shows the id, the state, the provider and model, the profile, the place (the branch of its worktree or its folder), and `(retained)` or `(ephemeral)`.

| Key | What it does |
|---|---|
| Up, Down, `j`, `k` | move the cursor |
| Enter | read the transcript of the subagent; the same keys, PgUp and PgDn scroll it |
| `s` | stop a running subagent; `y` or Enter confirms, `n` or Esc cancels |
| Esc | go back from the transcript (Backspace too), or close the dialog |

Running subagents have a line of their own above the prompt, below the running jobs: `◉ 1 subagent · s2 coder 3m (claude)`. Both lines shorten long previews, and show `+N more` when not all fit.

The time is how long the subagent has worked on its current turn, in minutes (`<1m`, `3m`, `1h 5m`). A running subagent shows it in `/agents` too, after its state.

The tool calls of a subagent stay out of the main transcript. Its approval prompts still appear on the parent's screen.

## Answer a question

The model can ask you something in the middle of its work: which option you prefer, or what you meant. The turn waits for your answer with no time limit.

In `finn` the question takes the place under the prompt, with its options:

| Key | What it does |
|---|---|
| Up, Down, or a number | move to an option; the last one is for an answer of your own |
| Space | mark an option, when the question takes several |
| letters, or a paste | write an answer of your own |
| Enter | take the answer, and go on to the next question or send them all |
| Left | go back to the question before |
| Esc | close the side panel when one is open; else dismiss the questions and stop the turn |
| Tab | go back to the prompt, or to the question |

If you were writing when the question came, or a side panel or a dialog had the keys, press Tab to answer. Once the keys are in the prompt, the question takes them only with Tab, and Esc there stops the turn as always. An approval that waits is asked first.

In `finn chat`, type the number of an option, several as `1,3` when the question takes them, or your own text. While a question waits, any line you send is its answer. `/stop` dismisses the questions. `finn -p` has nobody to answer, so the model is told to go on by itself. In a session that you share with it, that also ends a question that waits on another screen.

You can also answer from the web page or the [OpenCode app](opencode-app.md#answer-a-question): the first answer counts. A session that you left working with `--detach` waits until you open it. To never be asked, set [`questions`](config.md#the-users-config-file) to `false`.

## Keys of the full screen

`/shortcuts` in `finn` lists the keys in effect. The keys below are the defaults, and [you can move some of them](#move-a-key).

| Key | What it does |
|---|---|
| Enter | send; during a turn, the turn reads it before its next model call ([Sessions](sessions.md#send-while-a-turn-runs)) |
| Alt+Enter | send after the running turn ends (a follow-up) |
| Ctrl+J | a new line |
| Ctrl+V | attach the image of the clipboard as `[Image 1]` ([Paste an image](#paste-an-image)) |
| Ctrl+G | edit the prompt in `$VISUAL`, else `$EDITOR` (it may hold arguments, as `code -w`); what the editor saves becomes the prompt, with a large paste as its text. The text goes through a file only you can read in the state folder, removed afterwards. In the editor, Ctrl+C is a key for it and never quits `finn` |
| Esc | with the [side panel](#the-side-panel) open, close it, whatever has the focus (a selection shown is cleared first); then stop the running turn |
| Ctrl+C; Ctrl+D on an empty prompt while nothing runs and no approval waits | quit |
| Shift+Tab | the next [profile](tools.md#profiles): `build`, `plan`, then yours by name, then `build` again. It applies from the next turn, as `/profile` does, and while a turn runs it is refused with a note |
| F2 | the next thinking level (`/thinking` sets one by name) |
| Ctrl+T | show or hide the thinking |
| Ctrl+O | show or hide the tool output |
| `@` | complete a file path of the session folder; an image file is also sent as an image ([Name a file with @](#name-a-file-with-)) |
| `/` | complete a command and its argument ([Complete a command](#complete-a-command)); Esc then Enter sends the text as typed |
| Up, Down | move between the rows of the prompt, keeping the column; Up on an empty prompt shows the earlier messages you sent, and while one is shown, Up from its first row and Down from its last row go through them |
| Ctrl+A, Ctrl+E | the start or the end of the line |
| Ctrl+Left, Ctrl+Right, Alt+Left, Alt+Right, Alt+B, Alt+F | the word before or after; a word move stops at the end of a line |
| Ctrl+W, Alt+Backspace | delete the word before the cursor; at the start of a line, the line end before it |
| Ctrl+U, Ctrl+K | delete to the start or the end of the line |
| Delete, Ctrl+D | delete the character after the cursor |
| PgUp, PgDn | scroll the transcript, or the side panel when it has the focus |
| Home, End | on an empty prompt, the first or the last row of the transcript; else the start or the end of the prompt |
| Ctrl+P | open the side panel on the server log, or close it (the footer says `^P logs` while it is closed) |
| F6 | with the side panel open on a wide screen, move the focus between it and the transcript (named in the panel's title row) |
| Ctrl+Y, Ctrl+N | allow or deny the call that waits for an approval |
| Tab | move to the approval panel: `y` allow, `n` deny, `a` allow the same call for the session; Tab or Esc goes back |

While the answer streams, the transcript follows it only when its end is on the screen. Scroll up (PgUp or the wheel) and the view stays on its rows while new text arrives, with a `↓ new messages` button at the right of its last row; click it, or press End on an empty prompt, to go back to the end and follow again. PgDn or the wheel down to the end follows again too.

The mouse answers the keys of a panel, opens a tool call or the thinking, and moves the cursor in the prompt. The cursor of the prompt is the terminal's own (it blinks when the terminal is set to), hidden while a picker, a dialog or the approval panel takes the keyboard.

### Paste an image

Ctrl+V puts a token `[Image 1]` in the prompt, then `[Image 2]` and so on. The text goes to the model with its tokens, so you can write "compare [Image 1] and [Image 2]", and the images follow in that order. Delete a token to remove its image.

- The model must take images ([Sessions](sessions.md#images)). When the server refuses the message, the prompt and the images come back with the reason, so you can change the model or delete the token.
- It reads the clipboard with `wl-paste` (`$WAYLAND_DISPLAY`), `xclip` (`$DISPLAY`) or, on macOS, `osascript`, which macOS ships. Over SSH it does not, since those would read the other machine.
- With no PNG image or no such program, in WSL, name the file with `@path` instead.
- Alt+Enter, and a `/` or `!` command, do not take images.

The terminal's own paste of text (Ctrl+Shift+V, Cmd+V) is not changed.

### Name a file with @

Type `@` and part of a name to complete a path of the session folder. The paths come from the server, which walks the folder or runs [your files command](config.md#the-files-command).

An image named so (`@shot.png`; png, jpg, jpeg, gif or webp, up to 3.75 MB) is also sent as an image, after those of the tokens. This works in `finn`, in `finn chat` and in a task of `finn chat -p`.

- The client reads the file, so it must be on the client's machine. The path is relative to the session's folder, or absolute.
- Punctuation around the name (`(@shot.png)`, `@shot.png?`) is not part of it.
- Any other file stays text, which the model reads with its tools. So does a path that cannot be read, and the images past 12 MB in one message.

When the server refuses the images and all of them came from `@`, the message is sent again as text alone, with a note that says why. The model's tools can then read the files.

### Complete a command

After `/model `, `/resume `, `/tree `, `/fork ` or `/thinking `, the list holds the models, sessions, messages or levels that the server gives. After `/mcp reconnect ` it holds the MCP servers, the failed ones first.

- **Tab** puts the highlighted row in the prompt, and runs nothing.
- **Enter** runs the command with the highlighted row, on `/model `, `/resume `, `/tree `, `/fork ` and `/profile `. On `/thinking ` it does so only when you moved to a row.
- An argument that you typed whole, such as `/model p/gpt-5`, runs as typed unless you moved.
- With no row, the line is sent as typed, and the command alone opens its picker.

Right after Enter completes a name (`/prof` to `/profile `), the list is still being read. Enter, Up and Down are dropped until it shows, so a quick second Enter never runs the bare command. Esc ends the wait.

### Move a key

The `keys` map of [the config file](config.md#the-users-config-file) moves the keys of these actions:

| Action | Default | Action | Default |
|---|---|---|---|
| `cycle_profile` | Shift+Tab | `logs` | Ctrl+P |
| `thinking_level` | F2 | `side_focus` | F6 |
| `agents` | F4 | `edit_prompt` | Ctrl+G |
| `show_thinking` | Ctrl+T | `page_up` | PgUp |
| `show_tools` | Ctrl+O | `page_down` | PgDn |

```json
{"keys": {"thinking_level": "f3", "logs": "f9"}}
```

A key is `ctrl+x`, `alt+x` (a letter), `shift+tab`, `f1` to `f12`, `pgup` or `pgdn`. Case is ignored, and a name has no spaces inside. `/reload` applies a change, and the old key stops working. Two actions may swap their keys.

Some keys cannot be used:

- Esc, Enter and those of line editing are fixed: Ctrl+A, C, D, E, J, K, N, U, V, W and Y, Alt+B and Alt+F.
- A terminal sends Ctrl+I, Ctrl+M and Ctrl+H as Tab, Enter and Backspace, and cannot report `ctrl+[` or `ctrl+shift+x`.

A wrong name, a refused key or a key given to two actions is a warning, at the start of `finn` and in the report of `/reload`. That action keeps its default.

## The side panel

Local output that is not part of the conversation opens in a panel on the right, so that the transcript holds only what the model sees: `/logs` (the server log, which the panel follows as the server writes), `/help`, `/shortcuts`, the report of `/reload` and the list of `/profile`. Short confirmations (`mouse on`, `copied 12 characters (xclip)`, `sent 12 characters to the terminal (OSC 52)`, `model X from the next turn`) stay in the transcript as notes, and so do the warnings of a profile and the end of a compaction.

`/help` and `/shortcuts` list one entry per line with air between them and the names in bold, and `/mcp NAME` lists the tools of one the same way. The description of a tool and the text of the popup are Markdown drawn as the transcript draws it (headings, bold, lists, fenced code and tables); CSS `.panel-text` and `.panel-head` style them.

On a screen of 100 columns or more, the panel sits beside the transcript, prompt and footer, which take the columns it leaves (40% of the screen, 40 to 80 columns). On a narrower one it takes the place of the transcript, and the prompt and the footer stay.

The panel has its own scroll and its own focus. It has the focus when it opens, and always on a narrow screen.

| To | Do |
|---|---|
| move the focus | F6, or click in a side |
| scroll | PgUp and PgDn for the side with the focus, the mouse wheel for the side it is over |
| close it | Esc, whatever has the focus (with a selection shown, the first Esc clears it), or Ctrl+P |
| open it on the server log | Ctrl+P while it is closed |

Once the panel is closed, Esc does what it did, such as stop a running turn. Opening another output replaces the one shown, and `/new` or `/resume` closes the panel.

The text of the panel cannot be selected yet: use Shift+drag, the terminal's own selection, or `finn server logs`. A drag that begins in the transcript goes on over the panel and copies as usual.

The server log is read again every second while the panel follows its end. Scroll up and the panel stops where it is (its title says `paused`); PgDn to the end follows again. `/logs N` sets how many of the last lines it holds.

## Copying text

In `finn`, drag over the transcript to select text; letting go copies it and a note says what was done. The copy is the transcript's text, without the gutter and the breaks the screen made to fit its width. The tabs of a code block, and of a command and its output, are copied as tabs; anywhere else a tab is copied as spaces. A double click selects a word, and any key clears the selection. The selection follows the text when the transcript scrolls or grows.

User messages draw one column further in than the rest, like a bubble; the extra column is part of the gutter, so a copy leaves it out.

`finn` picks where the copy goes the way Neovim does, over SSH or not:

1. Over SSH (`$SSH_TTY`, `$SSH_CONNECTION` or `$SSH_CLIENT`) inside tmux (`$TMUX`): `tmux load-buffer -w -`. It sets the tmux buffer and, with `-w` (tmux 3.2 or later), sends it to the clipboard of the outer terminal through tmux's own OSC 52 when tmux knows that the terminal has a clipboard (below). The tools of a display would fill the clipboard of the remote machine, not yours, so they are not used.
2. Not over SSH, with a display: `pbcopy` on macOS, `wl-copy` with `$WAYLAND_DISPLAY`, `xclip` or `xsel` with `$DISPLAY`, `clip.exe` in WSL (the text goes as UTF-16). These come before tmux, even inside it, because a terminal may ignore the OSC 52 that tmux sends (gnome-terminal and xfce-terminal do) and tmux cannot say so. Inside tmux with none of them: `tmux load-buffer -w -`.
3. Otherwise, or over SSH with no tmux: OSC 52, which works in most local terminals and over SSH. tmux passes it on only with `set-clipboard on`, GNU screen cuts long sequences, and a terminal may ignore it.

The note says what happened: `copied 12 characters (xclip)` when a program took the text, and `sent 12 characters to the terminal (OSC 52)` for the sequence, since nothing can confirm that the terminal used it. A program that fails (not installed after all, no display, a nonzero exit) is named in the note with the first line it wrote, and the text goes to the terminal as OSC 52. A program that runs more than 3 seconds is killed and counts as failed. The text is not read from the clipboard back, so `copied` means that the program ended well.

With tmux, the text reaches your terminal only when tmux knows that it has a clipboard. When it does not, the note says `copied 12 characters to the tmux buffer; this terminal may not get it (no clipboard feature in tmux)`. Add this to `tmux.conf`:

```
set -as terminal-features ',xterm*:clipboard'
set -g set-clipboard on
```

`external` works for `set-clipboard` too. `finn` asks `tmux display -p '#{client_termfeatures}'`; the `Ms` capability of the terminfo entry gives the feature as well.

tmux inside tmux keeps the text in a buffer that the terminal never sees, and `finn` cannot tell: the note still says `(tmux)`. Paste with the tmux key (`prefix ]`) to check, or force `osc52` below.

Native Windows is not covered: `finn` does not run there, and `clip.exe` is used only from WSL.

To force a provider, set `clipboard` in [the config file](config.md#the-users-config-file) to `osc52`, `tmux`, `command` or `auto` (the default), and for `command` name the program in `clipboard_command`, which reads the text on its input: `"clipboard_command": ["xclip", "-selection", "clipboard"]`. A `clipboard_command` alone means `command`. `finn` reads the setting when it starts; the server reads it when it starts and on `/reload`.

A selection over 74000 bytes is not sent as OSC 52 (a note says so): terminals and multiplexers cut longer sequences. A program takes up to 1000000 bytes.

The terminal's own selection still works with Shift+drag (Option+drag in iTerm2), which does not reach `finn`. `/mouse` turns the mouse reporting of `finn` off, so the terminal selects with a plain drag (and a click no longer folds a tool call), and on again; `"mouse": false` in [the config file](config.md#the-users-config-file) starts `finn` with it off.

## Tables in the full-screen transcript

Markdown pipe tables render with aligned columns, highlighted headers and box-drawing separators. Long cells wrap within their columns. If the terminal is too narrow even for the columns and separators, the table falls back to normal text wrapping. Tables inside fenced code blocks stay literal.

A Markdown link shows its text and then its address in parentheses, so that your terminal can open it. A tab shows as spaces.

## Footer of the full screen

The two rows under the prompt:

- the session folder (`~` for your home), its git branch and the first line of the session's first message;
- the status (`ready`, `YOLO`, `approval waiting`, `question waiting`), the counts, the quota of a ChatGPT session and the key hints that fit, then the profile (unless it is `build`), the model and the thinking level on the right.

On a short screen the first row goes first, so an approval keeps its rows.

The counts read `↑4.8k ↓40 R3.6k 75% cached $0.013 15.0%/32k`. All but `$` are about the last model call: `↑` its whole prompt (the cached part too), `↓` its output, `R` the prompt read from the cache and the part of the prompt it was, and the prompt as a part of the model's window (its size in tokens while the window is not known). `$` is the session's cost, when the [catalog](providers.md) has prices.

After the counts, `42 tok/s` is how fast the model wrote its last reply:

- **While it streams**, `~42 tok/s` is an estimate from the text of the last second, about 4 characters a token. A pause of over a second starts a new measure.
- **At the end**, it is the tokens of the answer over the time from its first piece (text or a tool call) to its end, without the reasoning.
- **When the provider does not count the reasoning apart**, or the answer lasted under a second, it is all the output over the whole time.

A call of under a second is not measured, since the figure would mislead: the last rate stays. A narrow row drops the rate early.

In a ChatGPT session the row also shows what is left of your plan, as `5h 62% · 7d 80%`: the percentages of the five-hour and the seven-day window. A narrow row drops them before the rate.

The server asks ChatGPT with your login, about once a minute for all clients. After a failed read it waits five to ten minutes, and the row keeps the last numbers. It never renews the login. The numbers come from an internal ChatGPT endpoint that can change: when it never answers, nothing is shown.

`status_line` in [the config file](config.md#the-status-line) changes which segments the row has, and their order.

In `finn chat`, answer an approval with `y`, `n` or `a` and Enter. The answers are on [Approvals and security](security.md#answer).
