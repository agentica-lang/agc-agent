## What the actor of a session holds and the messages it takes: shared by the actor and the files it calls
## (`stream`, `turn`, `branch`).

import Actor from "std/actor"
import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Agent from "../agent/agent"
import Catalog from "../providers/catalog"
import Images from "../providers/images"
import CodeMode from "../tools/code_mode"
import Question from "../tools/question"
import Compaction from "../agent/compaction"
import Config from "../config/config"
import Extensions from "../config/registry"
import Profiles from "../config/profiles"
import Store from "store"
import Tools from "../tools/tools"

CALL_MS = 5000

## What a session takes from its provider and model API, by their names; `model` is the provider's default.
struct Endpoint
  name: String
  api: String
  model: String
  provider: LLM.Provider
  extra: Map[String, JSON.Value] = {}
  cache: Bool = false
  headers: Map[String, String] = {}
  refresh: Optional[Fn[Result[LLM.Provider]]] = none
  props_url: String = ""
  api_key: String = ""
  compact_model: String = ""
  catalog_provider: String = ""
  ## The models that take images, which the config lists for the provider.
  image_models: List[String] = []
end

struct Setup
  id: String
  cwd: String
  model: String
  provider: LLM.Provider
  system: String
  ctx: Tools.Context
  keep_events: Int
  approval_timeout_ms: Int
  file: Store.Ref
  ## The model's window in tokens, 0 to ask the provider.
  window: Int = 0
  ## The model that writes a compaction's summary; the session's model when empty.
  compact_model: String = ""
  ## A fixed context in tokens past which the history compacts; 0 compacts only past `compact_percent` of the
  ## window, and so does a `compact_at` past it.
  compact_at: Int = 0
  ## The percent of the window past which the history compacts; 0 takes the default, 95.
  compact_percent: Int = 0
  ## The limits of single models, by `model_key`, over the three above.
  model_limits: Map[String, Config.ModelLimits] = {}
  props_url: String = ""
  api_key: String = ""
  extra: Map[String, JSON.Value] = {}
  code_mode: Optional[CodeMode.Settings] = none
  ## The output limit of every call (`FINN_MAX_TOKENS`); none takes the model's from the catalog.
  max_tokens: Optional[Int] = none
  catalog: Optional[Catalog.Catalog] = none
  catalog_provider: String = ""
  catalog_wait_ms: Int = 1500
  ## The models that take images that the config lists, and the limits of the images of a request.
  image_models: List[String] = []
  image_limits: Optional[Images.Limits] = none
  ## How long a turn waits for the queued messages before it goes on without them.
  take_ms: Int = 5000
  ## The most tool rounds of a turn; it ends with `max_rounds` after that many.
  max_rounds: Int = Agent.MAX_ROUNDS
  ## Ask the provider for its prompt cache.
  cache: Bool = false
  ## HTTP headers of every call; `${session}` in a value is the session's id.
  headers: Map[String, String] = {}
  ## A provider with a fresh token, after a 401.
  refresh: Optional[Fn[Result[LLM.Provider]]] = none
  ## What the core's own extensions (the skills) give the session.
  builtins: List[Extensions.Opened] = []
  ## The thinking level of the calls; none leaves it to the model.
  effort: Optional[String] = none
  ## The provider and model API by name, and the endpoint of a provider (with the API now) for a `PATCH`.
  provider_name: String = ""
  api: String = ""
  endpoint: Optional[Fn[String, String, Result[Endpoint]]] = none
  ## The endpoint that serves a model (its provider, the model) on a provider that gives each model its own API; none
  ## for another provider; an error when the model uses an API Finn does not speak. A turn and a compaction take the
  ## provider, fields and API of it, not of `provider`.
  routed: Optional[Fn[String, String, Result[Optional[Endpoint]]]] = none
  ## The provider of the thinking saved before providers, which names none: the session's first, as `provider/api`.
  origin: String = ""
  ## Why a turn cannot start (the provider is not offered now); empty when it can.
  refused: String = ""
  ## The approval, with what the session's answers and mode allowed so far; none runs every call.
  approver: Optional[Extensions.Approver] = none
  ## What the extensions of the server add: the `message` and `fold` handlers.
  registry: Optional[Extensions.Registry] = none
  ## The observers of the extensions, which get the events of the session.
  observers: List[Extensions.Observer] = []
  ## The session that started this one (`Core.Host`); none for a session of its own.
  parent: Optional[String] = none
  ## The actor of the session that started this one, for the child's events, approvals and cost; none without a
  ## parent. Cached at creation: the parent stays loaded while the child runs, and a delete takes the children first.
  parent_at: Optional[Address[Msg]] = none
  ## The parent's profile at child creation: the ceiling of the child's tools, never widened by a profile change or
  ## reload; none for a session of its own.
  ceiling: Optional[String] = none
  ## Whether the session's profile shows a tool to the model; none shows every tool.
  shows: Optional[Fn[String, Bool]] = none
  ## Whether the model has the tool `question`.
  questions: Bool = false
  ## The session's profile as clients see it, and why it does not load (empty when it does): a turn is refused then,
  ## also after a provider switch. `system` is `base_system` with the profile's text.
  profile: Optional[Protocol.Profile] = none
  profile_refused: String = ""
  base_system: String = ""
  prompt: Optional[Store.Prompt] = none
  ## The profiles of the session's folders, read again at each call.
  profiles: Optional[Fn[Profiles.Loaded]] = none
  ## What a reload reads again: the system prompt, the extensions' parts and the approval; none for a session that
  ## cannot reload. `skills` are the names the catalog of `system` lists now.
  reopen: Optional[Fn[Result[Reopened]]] = none
  skills: List[String] = []
  ## How often a wake may start a turn per user message (`FINN_WAKES_MAX`); 0 is no cap.
  wakes_max: Int = 100
  ## How long a session may go with no client attached (after having had one) before its running subagent turns
  ## stop (`FINN_DISCONNECT_GRACE_MS`); 0 disables the rule.
  disconnect_grace_ms: Int = 30_000
end

## What a reload gives a session: its system prompt with the project's `AGENTS.md` and the skills catalog read again,
## the extensions' parts and the approval of the rules now, and the names of the skills.
struct Reopened
  system: String
  prompt: Store.Prompt
  builtins: List[Extensions.Opened]
  approver: Optional[Extensions.Approver]
  skills: List[String]
  warnings: List[String] = []
end

## The skills a reload added to a session and took away; they apply from its next turn.
struct Reloaded
  added: List[String] = []
  removed: List[String] = []
  warnings: List[String] = []
end

enum Msg
  Snapshot(Actor.Reply[Protocol.Session])
  Subscribe(Optional[Int], Actor.Reply[Channel[Bytes]])
  ## A user's message: `Bool` marks it as detached work (`detach` of the request); the id the sender gave it, if any.
  Send(String, List[Images.Attached], Bool, Optional[String], Actor.Reply[Result[Protocol.MessageAccepted]])
  ## A message for the running turn only: it queues as `Send` does while a turn runs, and is dropped with an empty
  ## `turn_id` when none does, so it never starts a turn.
  Steer(String, String, Actor.Reply[Result[Protocol.MessageAccepted]])
  ## A wake: `text` from `source` (`child:ID` for a child's answer, `extension` otherwise). It starts a turn like a
  ## user's message does, unless the stop window is open or the cap is reached, when it parks for the next one.
  Wake(String, String, Actor.Reply[Result[Protocol.MessageAccepted]])
  ## The answer of a child (its id, the answered turn, then the text): a wake from `child:ID` that lets a child kept
  ## by detached work go.
  ChildAnswer(String, String, String, Actor.Reply[Result[Protocol.MessageAccepted]])
  ## Gives the events of `names` to `handler` until the session stops; watching the same names again keeps the first.
  Watch(List[String], Fn[Extensions.Seen, Void], Actor.Reply[Bool])
  Answer(String, Protocol.Decision, Actor.Reply[Result[Void]])
  ## The actor of the session that started this one, after a restart dropped the cached one: the reopened child
  ## reaches the same parent identity and authority again.
  ParentAt(Address[Msg])
  Stop(Optional[String], Actor.Reply[Bool])
  Place(Actor.Reply[Place])
  ## The observers that watch the session, for the stop of the server to wait for their tasks.
  Watchers(Actor.Reply[List[Extensions.Observer]])
  Close(Actor.Reply[Result[Void]])
  Emit(String, Protocol.Event)
  ## An event of the child session `String` for the parent's stream: the parent stamps its `session` and saves it
  ## with its own events, so a replay shows it with its provenance. Only the tool, approval and usage events come;
  ## the child's text and thinking deltas never do.
  ChildEmit(String, Protocol.Event)
  ## Whether the answers of this session allow a call of the child's `tool` on `target` again, without the
  ## accept-edits mode: the parent's session allows count for the child, but the mode is not inherited.
  AllowsChild(String, String, Actor.Reply[Bool])
  ## Since when no client is attached, after the subscribers that left are dropped; none while one is attached.
  AloneSince(Actor.Reply[Optional[Int]])
  ## Whether the session is past the disconnect grace: it had a client, lost the last one past
  ## `disconnect_grace_ms` ago, and no detached turn runs; for a child id, also that detached work did not start it.
  BeyondGrace(Optional[String], Actor.Reply[Bool])
  ## A child that the running turn's send or steer reached (its id, then the turn it reached): kept past the
  ## disconnect grace when that turn is detached work, unless that turn's answer already came.
  DetachedChild(String, String, Actor.Reply[Bool])
  ## A child deleted since: detached work keeps it no longer.
  ChildGone(String)
  Ask(String, Agent.Ask, Channel[Protocol.Decision])
  ## The turn's id, the call that asks, and its questions.
  AskUser(String, String, List[Protocol.Question], Channel[Question.Reply])
  AnswerQuestion(String, Protocol.AnswerQuestion, Actor.Reply[Result[Void]])
  Expire(String)
  Commit(String, List[LLM.Message], List[String], List[Agent.Queued])
  Compacted(String, Compaction.Compaction)
  ## The window of a model (see `model_key`).
  Window(String, Int)
  ## The turn's id, how it stopped, and the output limit its last call sent.
  Finished(String, Protocol.StopReason, Optional[Int])
  Take(String, Int, Actor.Reply[List[Agent.Queued]])
  Update(Protocol.UpdateSession, Actor.Reply[Result[Void]])
  ## Reads the system prompt, the skills and the approval again, for the next turn.
  Reload(Actor.Reply[Result[Reloaded]])
  Fold(Actor.Reply[Result[Fold]])
  Folded(Optional[Compaction.Compaction], Actor.Reply[Result[Void]])
  Stripped(String)
  ## A fresh token of the provider of that name.
  Renewed(String, LLM.Provider)
  Tree(Actor.Reply[Result[Protocol.SessionTree]])
  Exported(Actor.Reply[Result[Protocol.SessionExport]])
  Branch(Int, Actor.Reply[Result[Protocol.Branched]])
  Copy(Optional[Int], Copying, Actor.Reply[Result[Copied]])
  Shell(Protocol.RunShell, Actor.Reply[Result[Protocol.ShellAccepted]])
  ShellDone(String, Tools.Output, Int)
  ## The task of the command ended; after its `ShellDone`, if that came.
  ShellDown(String, TaskDown)
  Load(Actor.Reply[Load])
end

## Whether the session works now (a turn or a shell command), and whether all it waits for is an answer to an approval.
## The folder of a session and what its rules hide from a listing of it.
struct Place
  root: String
  hidden: Optional[Fn[String, Bool]] = none
end

struct Load
  running: Bool
  asking: Bool
  ## How long the running turn has run; none when no turn runs.
  turn_ms: Optional[Int] = none
end

## Where `copy` writes the new session: its header, in the folder `dir`.
struct Copying
  header: Store.Header
  dir: String
end

## A copy of a session: its file, and the user message it went back before ("" when none).
struct Copied
  file: Store.Ref
  text: String
end

## What a compaction that a client asked for needs, taken from the session while no turn runs.
struct Fold
  provider_name: String
  own: Agent.Writer
  holder: Optional[Agent.Writer] = none
  history: List[LLM.Message]
  span: Optional[Compaction.Compaction]
end

## The setup of a call that measured the context, and how much of the history it was sent, once a turn of another
## model began.
struct Measured
  setup: Setup
  known: Optional[Int] = none
end

struct Waiting
  request: Protocol.ApprovalRequested
  reply: Channel[Protocol.Decision]
  asked_ms: Int
end

## Questions that wait for the user.
struct Asking
  request: Protocol.QuestionAsked
  reply: Channel[Question.Reply]
end

## A message sent while a turn runs, until the turn reads it: the `message_id` its sender got, its text, and who
## sent it when the user did not (`child:ID` or `extension`; none for a user's message).
struct Unread
  id: String
  text: String
  source: Optional[String] = none
  ## Whether it is detached work (sent with `detach`, or a kept child's answer), so the turn it starts is one the
  ## disconnect rule leaves alone.
  detached: Bool = false
  ## The id of the user message it becomes, that its sender gave or the session made.
  user_id: String = ""
  images: List[Images.Attached] = []
end

## A wake that waits for the next user message: its text, and who sent it (`child:ID` or `extension`).
struct Parked
  text: String
  source: String
end

struct Running
  id: String
  task: Task[Void]
  ## The monotonic time of its start.
  started_ms: Int
  from_event_id: Int
  ## The text of the turn's answers so far, kept as it is committed, so a compaction of the history leaves it whole.
  texts: List[String] = []
  ## The text the model streamed in the call that runs, until its round is committed: a stop keeps it.
  streamed: List[String] = []
  ## The thinking the model streamed in that call, and the place in the display where its round's lines begin: a stop
  ## shows them as the round's own, as the history shows a round that ended.
  thought: List[String] = []
  round_at: Int = 0
  ## The messages queued into the turn so far, which number their ids.
  queued: Int = 0
  ## The size of the display when the turn started: what it shows of the turn after that, the events give again.
  shown: Int = 0
  ## The place in the display of the turn's first user message: those from there on, queued ones too, are the turn's.
  first_item: Int = 0
  ## The setup the turn started with: the session's model may change while it runs, the turn's does not.
  setup: Optional[Setup] = none
end

## A command a client runs in the session folder.
struct ShellRun
  id: String
  command: String
  context: Bool
  task: Task[Void]
  started_ms: Int
end

struct State
  setup: Setup
  prompt_pending: Bool = false
  ## The observers of this session alone (`Core.Host.watch`).
  watchers: List[Extensions.Observer] = []
  counter: Int = 0
  log: List[Store.Logged] = []
  subscribers: List[Channel[Bytes]] = []
  history: List[LLM.Message] = []
  display: List[Protocol.Message] = []
  turn: Optional[Running] = none
  turns: Int = 0
  pending: List[Waiting] = []
  approvals: Int = 0
  ## The approvals answered, so a late answer is told it came late.
  resolved: List[String] = []
  questions: List[Asking] = []
  ## How many `question_asked` the session had, which number the next.
  asked: Int = 0
  ## Since when no client is attached.
  alone_since: Optional[Int] = none
  ## Whether a client (an SSE subscriber, never an internal observer) attached at least once since the load: the
  ## disconnect rule never fires for a session that never had one.
  ever_attached: Bool = false
  ## The turn a user message sent with `detach` (`finn -p --detach`, which reads no events) started or queued
  ## into: its id, cleared when that turn ends. While it runs, the disconnect rule leaves this session's subagent
  ## turns alone.
  detached_turn: Optional[String] = none
  ## The children that detached work sent to, until their answer wakes this session: the disconnect rule leaves
  ## their turns and wakes alone, and that answer's turn is detached work too.
  detached_children: List[String] = []
  ## The last answered turn of each child: a send or steer noted after that turn's answer keeps nothing.
  answered_turns: Map[String, String] = {}
  ## Why the last write to the file failed; none once one works. The next write starts on a new line, since the failed
  ## one may have left part of its line.
  broken: Optional[String] = none
  ## The output tokens of every call of the session.
  output: Int = 0
  ## The context of the last call, and its `usage` as the clients got it.
  context: Int = 0
  usage: Optional[Protocol.Usage] = none
  ## What the calls cost in USD, from the catalog's prices: the session's and the running turn's.
  cost: Optional[Float] = none
  turn_cost: Float = 0.0
  ## Messages sent while the turn runs, which it has not read yet. They live only here: a crash of the server loses
  ## them with no `queue_dropped`.
  queued: List[Unread] = []
  ## The wakes since the last user message that started a turn. Per-process only: a restart counts again.
  wakes: Int = 0
  ## The wakes that wait for the next user message, which takes them before its own. Durable: `parked` records
  ## keep them in the file, and the user record that takes them carries them, so a restart replays exactly the
  ## wakes no user message took yet; a branch keeps the live list with a `parked_set` in the same write, never what
  ## its target file holds, so a consumed wake never comes back by navigating. A fork or copy keeps none: waiting
  ## wakes stay with the original session.
  parked: List[Parked] = []
  ## The job ids whose end note this session already accepted (`job:<id>` wakes), oldest first, capped: a retry of
  ## the same wake (its first reply lost) is answered as already received instead of delivered twice. Per-process,
  ## rebuilt at load from the parked job wakes; the jobs' own notified flag covers restarts.
  job_receipts: List[String] = []
  ## A stop waits for the next user message: wakes park meanwhile, so none restarts a stopped turn. Per-process
  ## only: a restart closes the window but keeps the parked wakes, so no parked answer is lost.
  stop_window: Bool = false
  ## The names the extensions noted: the skills the session loaded.
  marks: List[String] = []
  ## The model's window: 0 until it is known, -1 when the provider does not say.
  window: Int = 0
  ## Whose call gave `context`; none when no call did since the start, the last compaction or a move in the tree.
  measured: Optional[Measured] = none
  ## The ids up to this one are saved or reserved in the file.
  reserved: Int = 0
  ## Loaded from the file: a client that attaches from before this id would miss deltas that were not saved.
  lost_below: Int = 0
  ## The turn that a failed write stopped, for a client that attaches from inside it.
  lost: Optional[Lost] = none
  ## A compaction that a client asked for runs: no turn starts meanwhile.
  compacting: Bool = false
  ## Anthropic requests go without thinking blocks until the next fold: a turn passed the limit inside a tool round.
  stripped: Bool = false
  ## The tree of the file as far as the session read it.
  entries: Optional[Store.Entries] = none
  shell: Optional[ShellRun] = none
  ## The output of the commands that go to the model before the next message.
  shells: List[String] = []
  ## The model's todo list: that of the last `todos` event on the branch.
  todos: List[Protocol.Todo] = []
  ## The name a client gave the session; none while it has none.
  title: Optional[String] = none
  ## When a client archived the session; none while it is not archived.
  archived_ms: Optional[Int] = none
end

## The end of a turn that a failed write stopped: the clients got `frames` without an id after event `to`, and a
## client whose replay passes `to` gets them again.
struct Lost
  to: Int
  frames: List[String]
end

## The model of a setup, by its provider.
def model_key(setup: Setup) -> String = "#{setup.provider_name}/#{setup.model}"

def limits_of(setup: Setup) -> Config.ModelLimits
  setup.model_limits.get(model_key(setup)).unwrap_or(Config.ModelLimits())
end

## The window that the config sets for the model of a setup, 0 to ask the provider.
def window_of(setup: Setup) -> Int
  own = limits_of(setup).context_window
  return own if own > 0

  setup.window
end

## `state` on `setup`: another model has a window of its own.
def with_setup(state: State, setup: Setup) -> State
  return state.with(setup: setup) if model_key(setup) == model_key(state.setup)

  state.with(setup: setup, window: window_of(setup))
end

def busy?(state: State) -> Bool = state.turn.some? or state.compacting or state.shell.some?

def busy_reason(state: State) -> String
  return "a turn is running" if state.turn.some?
  return "a shell command is running" if state.shell.some?

  "the history is being compacted"
end

def choice(setup: Setup) -> Store.Choice
  Store.Choice(
    model: setup.model,
    effort: setup.effort,
    provider: setup.provider_name,
    api: setup.api,
    profile: setup.profile.map { |p| p.name },
  )
end

def last_todos(events: List[Store.Logged]) -> List[Protocol.Todo]
  last: List[Protocol.Todo] = []
  for logged in events
    case logged.event
      Protocol.Event.Todos(list) -> last = list.todos
      _ -> nil
    end
  end

  last
end

## `last_usage` has no context after a compaction: no call measured the new history.
def last_usage(events: List[Store.Logged]) -> Protocol.Usage
  last = Protocol.Usage(input: 0, output: 0, cache_read: 0, cache_write: 0, context: 0)
  for logged in events
    case logged.event
      Protocol.Event.Usage(usage) -> last = usage
      Protocol.Event.CompactionFinished(_) -> last = last.with(context: 0)
      _ -> nil
    end
  end

  last
end
