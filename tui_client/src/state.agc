## The state of the full screen, pure: the model, its messages, and the small steps every part of `update` takes.

import Client from "pkg/client/client"
import Protocol from "pkg/protocol/protocol"
import TUI from "pkg/tui/tui"
import Approvals from "approvals"
import Questions from "questions"
import Clipboard from "clipboard"
import Args from "args"
import Input from "input"
import Picker from "picker"
import Prompt from "prompt"
import Rate from "rate"
import Select from "select"
import Side from "side"
import Tty from "terminal"
import Theme from "theme"
import Transcript from "transcript"
import Yolo from "pkg/client/yolo"

WAIT_MS = 3_600_000
SPINNER = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
SPIN_MS = 80

## A queued message: the `message_id` of its `message_queued` and its text. `source` names the wake it came from
## (`child:ID` or `extension`) and stays empty for a user's own message; a parked wake has no id and is never
## delivered.
struct Waiting
  id: Optional[String]
  text: String
  source: Optional[String] = none
end

## A message on its way: its text, the images that go beside it, and, when some come from tokens of the prompt, the prompt
## and the pastes it was made from, which come back if the server refuses it.
struct Outgoing
  text: String
  images: List[Protocol.ImageInput] = []
  draft: String = ""
  pastes: List[Input.Paste] = []
end

struct Model
  ## The calls on the server (`Client.http_backend`; a test gives its own).
  backend: Client.Backend
  id: String
  ## The folder of the session.
  cwd: String = ""
  ## What `/new` makes a session with.
  options: Args.Options
  signals: Channel[System.Signal]
  ## The columns of the app (transcript, prompt, footer): the screen's, less the side panel when it is beside them.
  width: Int
  height: Int
  ## The columns of the screen.
  screen_width: Int
  entries: List[Transcript.Entry] = []
  prompt: String = ""
  ## The cursor in the prompt, a character index (clamped to the text when used).
  cursor: Int = 0
  ## The column Up and Down keep while they move the cursor across shorter rows.
  goal_column: Optional[Int] = none
  ## Rows above the bottom of the transcript, 0 to follow its end.
  scroll: Int = 0
  turn: Bool = false
  ## The rows of the yellow banner at the top of the screen (the server's warnings when the client opened), until a
  ## click or Esc closes it.
  banner: List[String] = []
  ## A `!` command of the session runs.
  shell: Bool = false
  stopping: Bool = false
  ## The reader of the event stream and the channel it fills.
  stream: Optional[Task[Void]] = none
  feed: Optional[Channel[Client.Item]] = none
  generation: Int = 0
  last_event_id: Int = 0
  ## The highest event id already drawn, so a replay draws nothing twice.
  shown_id: Int = 0
  reconnects: Int = 0
  ## `resync` events in a row, with no other event between.
  resyncs: Int = 0
  ## The messages to send, in order, one at a time: the first is on its way. The stream waits in `held` until every
  ## reply came, so its events meet the state the replies give (the turn this client started, the message it queued).
  outbox: List[Outgoing] = []
  held: List[Client.Item] = []
  ## Messages for after the turn (Alt+Enter), sent together when it ends.
  follow_ups: List[String] = []
  ## The messages queued into the running turn that it has not read yet, oldest first; its `message_delivered` moves
  ## one into the transcript. A turn that ends first starts the next one with them, or drops them (`queue_dropped`).
  waiting: List[Waiting] = []
  ## The prompts sent, oldest first, and the one Up shows (none: the prompt being typed).
  history: List[String] = []
  recall: Optional[Int] = none
  ## The large pastes and the images behind the tokens of the prompt, until it is sent.
  pastes: List[Input.Paste] = []
  ## The files of the session's folder once read, the selected one of the `@` or `/` list, the first one it shows, and
  ## the word that Esc closed.
  files: Optional[List[String]] = none
  reading_files: Bool = false
  ## The choices of the argument of the command in the prompt, read from the server when its argument starts.
  arguments: Optional[Input.Arguments] = none
  reading_arguments: Bool = false
  ## The command whose choices could not be read, not asked again until the command changes.
  arguments_failed: Optional[String] = none
  ## The last list read was cut: said once, until a whole one comes.
  files_cut: Bool = false
  ## The note of the last list of files (why the server's walk listed them), said once until it changes.
  files_note: String = ""
  ## After a read that timed out, while the server may still walk the folder, `@` asks again only from this time on.
  files_again_at: Int = 0
  mention_selected: Int = 0
  mention_top: Int = 0
  ## The command whose argument list a row was moved to in: until then, or once the command changes, the selected row
  ## is the current value of the argument, if listed, and Enter sends the line as typed.
  mention_moved: Optional[String] = none
  mention_closed: Optional[Int] = none
  ## Esc came before the turn of a message sent started: the turn stops once the reply says it did.
  stop_wanted: Bool = false
  ## How many times a session was opened, so the reply to a send made before is dropped.
  opened: Int = 0
  ## The picker of `/resume`, `/tree` or `/fork`, open over the prompt.
  picker: Optional[Picker.Picker] = none
  ## The provider and model of the session, as `provider/model`, for the status line and the `/model` picker.
  serving: String = ""
  ## The session's profile for the status line; empty for the built-in `build`.
  profile: String = ""
  ## The keys in effect (an empty map is the defaults).
  keys: Client.Bindings
  ## The slash commands of the session's folder `custom_dir`, for the suggestions after `/` and `/help`; read again
  ## when a session of another folder opens.
  custom: List[Client.Usage] = []
  custom_dir: Optional[String] = none
  ## The tree the picker of `/tree` or `/fork` showed last, whose numbers `/tree N` and `/fork N` name.
  listed: Optional[Protocol.SessionTree] = none
  ## A branch, a fork or a copy is on its way: nothing is sent until its reply.
  moving: Bool = false
  ## The prompt holds the message a move went back before, selected: typing replaces it.
  prefilled: Bool = false
  ## The provider whose key the prompt asks for, and the key typed so far: drawn as dots, kept nowhere else, and
  ## cleared once it is sent or the ask is closed.
  key_for: Optional[String] = none
  secret: String = ""
  ## The login of `key_for` asks for a base URL, shown as typed, not a key.
  asking_url: Bool = false
  ## The device login (ChatGPT) that is waited for: the user types its code at its URL. A new login or Esc bumps
  ## `device_serial`, so the polls of the one before are dropped.
  device: Optional[Protocol.DeviceLogin] = none
  device_for: String = ""
  device_serial: Int = 0
  device_copy: String = ""
  ## Closed when the dialog ends so a queued command can skip the write.
  copying_code: Optional[Channel[Bool]] = none
  ## A login offered at the first start: closing it stores an empty key file, so it is offered once. With
  ## `login_only` (`finn login`), the app ends after the login.
  first_login: Bool = false
  login_only: Bool = false
  ## What the console gets on stdout once the screen is closed (the end of `finn login`).
  line: Optional[String] = none
  ## The model `/model` set, until the turn after it ends: a failed call there gets a warning.
  new_model: Optional[String] = none
  yolo: Yolo.Yolo
  ## The thinking of the model is drawn.
  thinking: Bool = false
  ## The output of the tool calls is shown whole.
  tools: Bool = false
  ## The thinking level the rules show, none for the model's default; the server's own is `confirmed`.
  effort: Optional[String] = none
  confirmed: Optional[String] = none
  ## The level whose change is on its way: one at a time, and the reply sends the latest one wanted.
  level_sending: Optional[String] = none
  ## The frame of the spinner while a turn runs.
  spin: Int = 0
  approvals: Approvals.Panel
  questions: Questions.Panel
  ## The colors of the screen.
  theme: Theme.Theme
  ## The `usage` of the session's last model call, the git branch of its folder and the home folder, for the footer.
  usage: Optional[Protocol.Usage] = none
  statusline: Optional[Protocol.StatusLine] = none
  status_segments: List[Protocol.StatusSegment] = []
  reading_status: Bool = false
  status_gone: Bool = false
  status_generation: Int = 0
  ## The model's last output speed, and the text of the call that streams now.
  rate: Optional[Rate.Rate] = none
  streamed: Optional[Rate.Streamed] = none
  branch: String = ""
  home: String = ""
  ## The editor of Ctrl+G (`$VISUAL`, else `$EDITOR`), and whether it has the terminal now.
  editor: String = ""
  editing: Bool = false
  ## The private folder the edits of Ctrl+G go in; "" when there is none.
  edits: String = ""
  ## The side panel: local output that is not part of the conversation, open or not.
  side: Optional[Side.Side] = none
  ## The log it follows is being read, and which open panel the read is for (a read for a closed one is dropped).
  reading_side: Bool = false
  side_serial: Int = 0
  ## The side panel is the list of MCP servers (`/mcp`): its keys act on the server under the cursor while it is active.
  mcp: Optional[McpPanel] = none
  ## A short notice over the screen: it holds every key until Esc or `q` closes it.
  popup: Optional[Popup] = none
  jobs: Jobs
  jobs_panel: Optional[JobsPanel] = none
  ## The subagents of the session and the open `/agents` modal.
  agents: List[Protocol.AgentSummary] = []
  reading_agents: Bool = false
  agents_panel: Optional[AgentsPanel] = none
  ## The text a drag selected, and where the button went down while it may still drag.
  selection: Optional[Select.Selection] = none
  pressed: Optional[Select.Press] = none
  ## The last click that ended where it began, for a double click.
  click: Optional[Select.Click] = none
  ## The terminal reports the mouse; off, it selects text itself.
  mouse: Bool = true
  ## Writes to the terminal outside the grid (the copy and the mouse reporting); a test gives its own.
  write: Fn[String, Void]
  ## How a selection is copied: what the machine offers, what the config of the server asks, and the run of a program that
  ## takes the text (a test gives its own).
  host: Clipboard.Host
  clipboard: Protocol.ClipboardSetting
  clipboard_known: Bool = true
  run: Fn[List[String], Bytes, Result[String]]
  ## Reads the image of the clipboard with a program (a test gives its own).
  read_image: Fn[List[String], Result[Bytes]]
  ## The monotonic ms and the wall clock s of the message being handled.
  now: Int = 0
  clock_s: Int = 0
  ## The commands the message being handled starts.
  effects: List[TUI.Cmd[Msg]] = []
  exit: Optional[Int] = none
  ## Why the client ends with an error.
  failure: Optional[String] = none
end

## What the popup shows: a title and markdown lines.
struct Popup
  title: String
  lines: List[String]
end

## The MCP panel: the servers as the last read gave them, the row of the cursor, and what the panel shows now: the list
## (`view` empty), or the `tools` or the `log` of the server `name`. In the tools view `tool` is the row of the cursor,
## and `detail` shows the description of that tool.
struct McpPanel
  servers: List[Protocol.McpServer]
  cursor: Int = 0
  view: String = ""
  name: String = ""
  tool: Int = 0
  detail: Bool = false
  ## The log lines that were read, for the view `log`.
  log: List[String] = []
end

## The latest session snapshot outlives the side panel so running jobs stay visible above the prompt.
struct Jobs
  list: Optional[Protocol.JobList] = none
  reading: Bool = false
  generation: Int = 0
  killing: Bool = false
  failure: String = ""
end

struct JobsPanel
  cursor: Int = 0
  output: String = ""
  confirming: String = ""
  loading: Bool = false
end

## The `/agents` modal: the cursor row, whether it shows the roster (`view` empty) or a child's `"transcript"`,
## any pending stop confirmation, and the loaded child session.
struct AgentsPanel
  cursor: Int = 0
  view: String = ""
  child_id: String = ""
  confirming_stop: Optional[String] = none
  loading_list: Bool = false
  loading_child: Bool = false
  child_session: Optional[Protocol.Session] = none
  child_error: Optional[String] = none
end

enum Msg
  StatusTick
  StatusRead(Int, String, Int, Result[Protocol.StatusSegments])
  Key(TUI.Event)
  ## A signal, none when the wait ended without one.
  Signal(Optional[System.Signal])
  ## The items of the stream of a generation, so the messages of an old stream are dropped.
  Stream(Int, List[Client.Item])
  ## The reply of the server to the answer of the questions with the id, in the session opened as that number.
  QuestionAnswered(Int, String, Result[Void])
  ## The reply of the server to the answer of an approval.
  Answered(String, Result[Void])
  ## A note for the transcript (a compaction's end).
  Note(String)
  ## The servers read again for the open MCP panel with that serial.
  McpRead(Int, Result[Protocol.McpStatus])
  ## The log lines of a server for the open MCP panel with that serial.
  McpLogRead(Int, String, Result[Protocol.McpLog])
  ## The end of `/mcp reconnect`: the note, and the states of the servers read right after it, for the banner.
  Mcp(String, Optional[Protocol.McpStatus])
  JobsTick
  JobsRead(Int, Int, Result[Protocol.JobList])
  JobOutput(Int, Int, Result[Protocol.JobText])
  JobKilled(Int, Result[Protocol.JobText])
  ## The children of the session read for `opened`.
  AgentsRead(Int, Result[Protocol.AgentList])
  ## A child session read for the `/agents` transcript view.
  AgentTranscriptRead(Int, Int, String, Result[Protocol.Session])
  ## The reply to stopping a child in `/agents`.
  AgentStopped(Int, Int, String, Result[Bool])
  ## The text a program was asked to copy, which program, how it ended, and what its check said (tmux's `set-clipboard`).
  Copied(String, Clipboard.Method, Result[String], String)
  ## The server was checked again before the stream of a generation is read again.
  Rechecked(Int, Result[Void])
  ## The reply to a message sent: the `opened` count when it was sent, and the message.
  Sent(Int, Outgoing, Result[Protocol.MessageAccepted])
  ## The image that the clipboard program gave, ready to attach: the `opened` count when it was asked, and the image.
  Imaged(Int, Result[Protocol.ImageInput])
  ## The reply to a stop.
  Stopped(String, Result[Bool])
  ## The spinner moves on.
  Spin
  ## The reply to a change of the thinking level.
  Leveled(Result[Void])
  ## The open server log is read again.
  LogTick
  ## The lines of the server log, for the panel with that serial.
  LogRead(Int, Result[Protocol.ServerLog])
  ## The reply to a branch, a fork or a copy: the session to go on in.
  Moved(Result[Protocol.Branched])
  ## The reply to a login, with no key in it.
  LoggedIn(String, Result[Protocol.LoginStatus])
  DeviceCopied(Int, String)
  ## The start of the device login of a provider, with its serial.
  DeviceStarted(String, Int, Result[Protocol.DeviceLogin])
  ## Where that device login is now.
  DevicePolled(String, Int, Result[Protocol.DeviceState])
  ## The files of the session's folder, for the `opened` count when they were asked.
  Files(Int, Result[Protocol.FileList])
  ## The choices of a command's argument, for the `opened` count when they were asked.
  Arguments(Int, String, Result[Input.Arguments])
  ## The text the editor of Ctrl+G saved.
  Edited(Result[String])
  ## Where `/export` wrote the session.
  Exported(Result[String])
  ## The reply to a `!` command: the command, and whether it runs.
  ShellSent(String, Result[Protocol.ShellAccepted])
  ## The git branch of the session's folder, for the `opened` count when it was read.
  Branch(Int, String)
end

## The model before the session is opened.
def seed(
  backend: Client.Backend,
  options: Args.Options,
  signals: Channel[System.Signal],
  width: Int,
  height: Int,
) -> Model
  Model(
    backend: backend,
    id: "",
    options: options,
    signals: signals,
    width: width,
    height: height,
    screen_width: width,
    thinking: options.thinking,
    approvals: Approvals.Panel(),
    questions: Questions.Panel(),
    jobs: Jobs(),
    yolo: Yolo.Yolo(on: options.yolo),
    theme: Theme.default(),
    home: System.env("HOME").unwrap_or(""),
    write: &Tty.write,
    host: Clipboard.Host(),
    clipboard: Protocol.ClipboardSetting(),
    keys: Client.defaults(),
    run: &Clipboard.run,
    read_image: &Clipboard.image,
    editor: editor_of(System.env("VISUAL").unwrap_or(""), System.env("EDITOR").unwrap_or("")),
    now: Time.monotonic_ms,
    clock_s: Time.now_ms / 1000,
  )
end

def effect(app: Model, cmd: TUI.Cmd[Msg]) -> Model = app.with(effects: app.effects.push(cmd))

def listen(signals: Channel[System.Signal]) -> TUI.Cmd[Msg]
  TUI.Cmd.Run(
    -> {
      case signals.recv(WAIT_MS)
        ok(signal) -> Msg.Signal(some(signal))
        error(_) -> Msg.Signal(none)
      end
    },
  )
end

def cursor(app: Model) -> Int = Prompt.clamp(app.prompt, app.cursor)

## Whether a dialog that takes every key is open.
def dialog?(app: Model) -> Bool = app.mcp.some? or app.agents_panel.some? or app.popup.some?

def escape?(event: TUI.Event) -> Bool
  case event
    TUI.Event.Key(TUI.Key.Escape, _) -> true
    _ -> false
  end
end

def ctrl_c?(event: TUI.Event) -> Bool
  case event
    TUI.Event.Key(TUI.Key.Ctrl("c"), _) -> true
    _ -> false
  end
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

def page(app: Model) -> Int = [app.height / 2, 1].max.unwrap!

## A command that failed says why; the session goes on.
def tried(app: Model, result: Result[Model]) -> Model
  case result
    ok(next_app) -> next_app
    error(e) -> noted(app, "error: #{e.message}")
  end
end

## The text of the last note on the screen.
def last_notice(app: Model) -> Optional[String]
  notices = app.entries.select { |entry| entry.kind == Transcript.Kind.Notice }
  return none if notices.empty?

  some(notices.last.text)
end

def noted(app: Model, text: String) -> Model = app.with(entries: Transcript.note(app.entries, text))

def busy?(app: Model) -> Bool = app.turn or app.shell

def folds(app: Model) -> Transcript.Folds
  Transcript.Folds(
    thinking: app.thinking,
    tools: app.tools,
    thinking_key: Client.short(Client.key_of(app.keys, "show_thinking")),
    tools_key: Client.short(Client.key_of(app.keys, "show_tools")),
  )
end

## A level wanted while its change is on its way stays across a new read of the session.
def wanted_level(app: Model, server: Optional[String]) -> Optional[String]
  return app.effort if app.level_sending.some?

  server
end

def level_of(effort: String) -> Optional[String]
  return none if effort == Protocol.EFFORT_DEFAULT

  some(effort)
end

def level_name(level: Optional[String]) -> String = level.unwrap_or(Protocol.EFFORT_DEFAULT)

## The session's profile by name: `build` when the status line names none.
def profile_name(app: Model) -> String
  return "build" if app.profile.empty?

  app.profile
end

def serving_of(session: Protocol.Session) -> String = "#{session.provider}/#{session.model}"

## The editor of Ctrl+G: `$VISUAL`, else `$EDITOR`; "" when neither is set.
def editor_of(visual: String, editor: String) -> String
  return visual.strip if not visual.strip.empty?

  editor.strip
end

## Whether the panel under the prompt asks a question of the model: an approval, a picker and a login go first.
def asks?(app: Model) -> Bool
  return false if app.picker.some? or app.key_for.some? or app.device.some?

  app.approvals.pending.empty? and not app.questions.pending.empty?
end

## The children of the session that are currently running.
def running_agents(agents: List[Protocol.AgentSummary]) -> List[Protocol.AgentSummary]
  agents.select { |agent| agent.state == "running" }
end

## How long the turn of a child has run, in minutes, after a space; "" when the server does not say.
def run_time(agent: Protocol.AgentSummary) -> String
  for ms in option_list(agent.running_ms)
    minutes = ms / 60_000
    return " <1m" if minutes < 1
    return " #{minutes}m" if minutes < 60

    return " #{minutes / 60}h #{minutes % 60}m"
  end

  ""
end
