## The built-in subagent tools: `agent` starts one child session per task, sends it its prompt and either waits
## for their answers or returns their ids; `agent_send` sends a follow-up message to a child, waiting or not; and
## `agent_stop` stops a child's turn. `agent_list` lists the session's retained subagents, and `agent_delete`
## removes one. They run over the session's own handle (`Spec.Context.host`), so a stranger's
## id, a deleted child and the session itself are refused exactly as the handle refuses them. A child's answer comes
## back cut at `MAX_ANSWER_CHARS` characters, under its name and provider and model. A wait ends when the child's
## turn does or when `Limits.timeout_ms` stops it; a parent's `/stop` stops the children's turns too through the
## session route, and they stay open. A child that times out stays open for `agent_send` follow-up; an async child
## stays open too, and every child dies with its parent. One watcher per child dispatches each `turn_finished`
## by turn id: to the waiter of a waited turn, or to the parent's wake for an async turn, whose entry holds the
## real id of the session to wake. A turn nobody waits for and nobody is owed a wake for is stale and never wakes,
## so a waited follow-up after an async start and two waited follow-ups in a row each get their own answer and
## never wake twice. An async wake is owed before its send runs, unless a waiter with a running turn already owns
## the child's answer: then the send owes no wake and the finish goes to the waiter alone, and the contended send
## removes nothing it did not add, so an owed wake stays owed for its own turn. The send's accepted turn
## is recorded at once; a finish that lands before that finds no expectation and wakes nothing, and the send
## reconciles it from its own snapshot, waking exactly once for a turn that already ended. The expected turn is
## always recorded while its turn runs, so the cap counts it however the wake went. One watcher per child reads its
## events serially, but never atomically with the sends, and a full inbox drops an event outright: the pre-ack arm
## below therefore never consumes a wake, leaving every finish for the send that owns it to reconcile. Of the
## watcher and the reconciling send racing one finish, exactly one wakes: the per-child claim lock makes the
## owed-wake check and its consume one atomic claim, held across the tables alone and never across a host call, so
## a wake in flight cannot deadlock it. Transient per-turn state (the expected turns, the waiter addresses, the
## async wakes and the claim locks) is cleared on every completion, timeout, delete or release, so it never grows
## past the live turns; the names keep one display name per live child.
##
## A task or follow-up with `deliverable: true` saves the child's whole answer as a Markdown deliverable in the
## parent session's artifact store (`saving.port`, the same store `read_tool_output` reads), and answers with a
## bounded preview and a stable `[deliverable: ID]` reference instead of the whole text. The reference is only ever
## answered after the save succeeded, so it always reads back: waited and async completions save before the reference
## is claimed, a partial answer saves under its timeout head, and a write failure answers with a failure note and no
## reference. The deliverable stays after the child is deleted and after a server restart, under the store's own size
## limit, quota and cleanup; no sibling or stranger can read it, since `read_tool_output` reads only its own session.
##
## A task with `retain: true` keeps its child as a retained subagent instead: its conversation is kept on disk under
## the parent's id, so it stays discoverable after a server restart (`agent_list`) without appearing in the session
## list, and resumes with its prior context (`agent_send` with its id). A resumed child re-attaches to the same
## parent identity and authority, and is refused while it runs, when its folder is gone, or when it would escape the
## parent's confinement or trust. A retained child is removed by `agent_delete` or with its parent; its worktree or
## folder, when it has one of its own, is always left in place for explicit cleanup by hand. A restart never restarts
## a child: its cut turn ends as `cancelled` in its file, with no tool call replayed and no new turn started. Without
## `retain` a waited child is deleted with its answer, as before.

import Protocol from "pkg/protocol/protocol"
import Sandbox from "../tools/sandbox"
import Spec from "../tools/spec"
import Spill from "../tools/spill"
import Worktree from "../tools/worktree"

## A profile a subagent may run, with the provider and model it would take on this session (the session's own when
## the profile keeps them; a project's profile never names another provider).
struct Profile
  name: String
  description: String
  provider: String
  model: String
end

## What bounds the subagents of a session: at most `max` children with a running turn (0 for no cap), a child's
## turn stops `timeout_ms` after its prompt was sent (0 for no timeout), and a wait with no timeout reaps gone
## children and missed answers every `heartbeat_ms` (0 for the hour-long production heartbeat; tests bound it).
struct Limits
  max: Int = 0
  timeout_ms: Int = 0
  heartbeat_ms: Int = 0
end

## Where a Markdown deliverable goes: the parent session's artifact store, with one wanted flag per live child.
## The flag is set when a task or follow-up asks for one and consumed by its completion, so each completion saves
## at most once; every completion, timeout, delete or release clears it, so it never grows past the live turns.
struct Saving
  port: Optional[Spill.Port]
  wanted: ATS[String, Bool]
  ## The timer of each background turn with a timeout, by `child\nturn`: the address its stop goes to, so a turn
  ## that ends first ends its timer. Every completion, timeout, delete or release clears it, as it does `wanted`.
  timers: ATS[String, Address[Bool]]
end

## A `turn_finished` of a child: its id, the turn it ends and why it ended.
struct Heard
  id: String
  turn_id: String
  reason: String
end

## The subagent tools: a roster read fresh on every call (and naming the profiles in their description), the bounds,
## the per-session tables of expected turns, waiter addresses, async wakes (one parent id per child with an
## async turn: who its finish wakes) and display names, and where Markdown deliverables go. The description is made
## when the tools are, so a session reads its profiles again on every turn.
def tools(
  roster: Fn[List[Profile]],
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  trusted: List[String] = [],
  resuming: Optional[ATS[String, Bool]] = none,
) -> List[Spec.Tool]
  gate = resuming.unwrap_or(ATS.new())
  [
    Spec.Tool(
      name: AGENT,
      description: agent_description(roster),
      input_schema: JSON.schema(AgentArgs),
      asks: false,
      run: ->(ctx: Spec.Context, input: JSON.Value) {
        run_all(ctx, input, roster, limits, turns, waits, wakes, names, locks, saving, gate)
      },
      target: ->(_ctx: Spec.Context, input: JSON.Value) { ok(agent_target(input)) },
    ),
    Spec.Tool(
      name: SEND,
      description: (
        "Send a follow-up message to one of the session's subagents, or resume a retained one with its prior " +
        "context: `agent_list` lists them. With `wait` (the default) it answers with " +
        "the child's next answer, or the part of it there is when `FINN_SUBAGENT_TIMEOUT_MS` stops its turn; " +
        "without it, it answers with the id and the answer wakes this session. With `deliverable: true` it also " +
        "saves the answer as a Markdown deliverable in this session (the wake carries the reference when it " +
        "does not wait), read back with `read_tool_output`."
      ),
      input_schema: JSON.schema(SendArgs),
      asks: false,
      run: ->(ctx: Spec.Context, input: JSON.Value) {
        run_send(ctx, input, limits, turns, waits, wakes, names, locks, saving, trusted, gate)
      },
      target: ->(_ctx: Spec.Context, input: JSON.Value) { ok(send_target(input)) },
    ),
    Spec.Tool(
      name: STOP,
      description: "Stop the turn of one of the session's subagents: `stopped`, or `idle` when no turn runs.",
      input_schema: JSON.schema(StopArgs),
      asks: false,
      run: ->(ctx: Spec.Context, input: JSON.Value) { run_stop(ctx, input) },
      target: ->(_ctx: Spec.Context, input: JSON.Value) { ok(stop_target(input)) },
    ),
    Spec.Tool(
      name: LIST,
      description: (
        "List the session's retained subagents, oldest first: one line per child with its id, state (`idle`, " +
        "`running`, or `interrupted (REASON)` when its last turn did not end as asked), provider/model, profile " +
        "and folder (a managed worktree with its branch, or nothing for the session's own). Retained children " +
        "stay after a server restart; without one the list is empty."
      ),
      input_schema: JSON.schema(ListArgs),
      asks: false,
      run: ->(ctx: Spec.Context, input: JSON.Value) { run_list(ctx, input) },
      target: ->(_ctx: Spec.Context, input: JSON.Value) { ok(list_target(input)) },
    ),
    Spec.Tool(
      name: DELETE,
      description: (
        "Delete one of the session's subagents: its turn stops first and its conversation and artifacts go, " +
        "while its worktree or folder, when it has one of its own, is left in place for cleanup by hand. " +
        "Deleting the session deletes its subagents the same way. Only the session's own children are deleted."
      ),
      input_schema: JSON.schema(DeleteArgs),
      asks: false,
      run: ->(ctx: Spec.Context, input: JSON.Value) { run_delete(ctx, input, turns, waits, wakes, names, saving) },
      target: ->(_ctx: Spec.Context, input: JSON.Value) { ok(delete_target(input)) },
    ),
  ]
end

## What a retained child does now: `running` while its turn runs, else `interrupted (REASON)` when its last turn
## did not end as asked (a restart ends a cut turn as `cancelled`, with no tool call replayed and no new turn
## started), else `idle`.
def child_state(child: Protocol.Session) -> String
  for _ in option_list(child.turn_id)
    return "running"
  end

  if not child.history.empty?
    for stop in option_list(child.history.last.stop)
      return "interrupted (#{Protocol.stop_reason_name(stop.stop_reason)})"
    end
  end

  "idle"
end

## The branch name when `child_cwd` is a Finn-managed worktree of `parent_cwd`, else none.
def worktree_branch(parent_cwd: String, child_cwd: String, env: Fn[String, Result[String]]) -> Optional[String]
  return none if child_cwd == parent_cwd

  case Worktree.managed_branch(parent_cwd, child_cwd, env)
    ok(branch) -> some(branch)
    error(_) -> none
  end
end

private

AGENT = "agent"
SEND = "agent_send"
STOP = "agent_stop"
LIST = "agent_list"
DELETE = "agent_delete"
## The most characters of an answer a result keeps.
MAX_ANSWER_CHARS = 8000
## How long a wait with no timeout waits at once before it checks its children again.
WAIT_MS = 3_600_000
## Lock key serializing slot checks and reservations in `locks` (never matches a session id).
CAP_LOCK = "$cap"

struct AgentTask
  agent: Optional[String] = none
  prompt: String
  ## The folder the child works in (an existing folder; the session's own when none), or a managed Git worktree
  ## (`worktree`, never both): a fresh `finn/SLUG` branch under `.finn/worktrees` of the session's repository, on
  ## `base_ref` (the session's own commit when none). The answer names the folder and the branch.
  cwd: Optional[String] = none
  worktree: Optional[Spec.Worktree] = none
  ## Keep the child as a retained subagent of this session: its conversation is kept on disk, so it stays
  ## discoverable after a server restart (`agent_list`) and resumes with its prior context (`agent_send`), until
  ## `agent_delete` or the session's own delete removes it. Without it a waited child is deleted with its answer.
  retain: Optional[Bool] = none
  ## Save the child's whole answer as a Markdown deliverable in this session: the result carries a stable
  ## `[deliverable: ID]` reference with a bounded preview, read back with `read_tool_output`, also after the child
  ## is gone. Without it the answer comes back cut at 8000 characters with no reference.
  deliverable: Optional[Bool] = none
end

struct AgentArgs
  tasks: List[AgentTask]
  wait: Optional[Bool] = none
end

struct SendArgs
  id: String
  text: String
  wait: Optional[Bool] = none
  ## Save the child's answer as a Markdown deliverable in this session, as a task with `deliverable` does.
  deliverable: Optional[Bool] = none
end

struct StopArgs
  id: String
end

struct ListArgs
end

struct DeleteArgs
  id: String
end

## A child this call waits for: its task, its display name, where it works for the coordinator (its worktree path
## and branch, its explicit folder when it differs from the session's, and nothing when it is the session's own),
## and when its turn times out (none without a timeout).
struct Active
  index: Int
  id: String
  name: String
  place: String = ""
  deadline: Optional[Int] = none
  ## A retained child is kept after its answer instead of deleted, and its answer names its id for `agent_list`,
  ## `agent_send` and `agent_delete`.
  retain: Bool = false
end

struct Reaped
  live: List[Active]
  found: Map[Int, String]
end

## Who owns the async wake of one send: none while a waiter with a running turn owns the child's answer already
## (`contended`), else this call, with the wake entry it overwrote (`prior`, none when there was none).
struct WakeClaim
  contended: Bool
  prior: Optional[String]
end

## Where a child works for the coordinator: its folder, its worktree branch when it is a managed worktree, and how
## the answer names it (`worktree: PATH (branch NAME)`, `cwd: PATH`, or nothing for the session's own folder).
struct Place
  root: String
  branch: Optional[String]
  text: String
end

def agent_description(roster: Fn[List[Profile]]) -> String
  lines = roster.call().map { |p| "- #{p.name}: #{shown_description(p)} (#{p.provider}/#{p.model})" }
  base = (
    "Start one subagent per task: a child session with its own provider, model and profile that works on its " +
    "prompt and reports back, in parallel. `agent` names the profile it runs (the session's own when empty), " +
    "from the roster below; a profile whose provider is not set up is left out. Each task works in the session's " +
    "folder unless it names `cwd` (an existing folder) or `worktree` (`{}` for a worktree on the session's own " +
    "commit, or `{\"base_ref\": \"REF\"}` on the named ref): a fresh branch and directory per writer, which " +
    "the answer names. With `wait` (the default) it answers with each answer in input order, each under " +
    "`NAME (provider/model): reason` and cut at 8000 characters; without it, it answers with their ids, one per " +
    "line (each with its worktree path and branch when it has one), and each answer wakes this session. A task " +
    "with `retain: true` keeps its child after its answer instead of deleting it: the answer names its id, which " +
    "`agent_list` lists, `agent_send` resumes with its prior context (also after a server restart), and " +
    "`agent_delete` removes. A task " +
    "with `deliverable: true` also saves its whole answer as a Markdown deliverable in this session: the result " +
    "carries a `[deliverable: ID]` reference with the first 8000 characters, and `read_tool_output` reads the " +
    "whole answer by that ID, also after the child is gone."
  )

  return "#{base} No profile is set up, so no subagent can start." if lines.empty?

  "#{base} Profiles:\n#{lines.join("\n")}"
end

def shown_description(profile: Profile) -> String
  return "no description" if profile.description.strip.empty?

  profile.description.strip
end

def agent_target(input: JSON.Value) -> String
  case Spec.args(input, AgentArgs.codec)
    ok(args) ->
      names = args.tasks.map { |t| t.agent.unwrap_or("") }.select { |n| not n.empty? }
      return "#{args.tasks.size} tasks: #{names.join(", ")}" if not names.empty?

      "#{args.tasks.size} tasks"
    error(_) -> AGENT
  end
end

def send_target(input: JSON.Value) -> String
  case Spec.args(input, SendArgs.codec)
    ok(args) -> args.id
    error(_) -> SEND
  end
end

def stop_target(input: JSON.Value) -> String
  case Spec.args(input, StopArgs.codec)
    ok(args) -> args.id
    error(_) -> STOP
  end
end

def delete_target(input: JSON.Value) -> String
  case Spec.args(input, DeleteArgs.codec)
    ok(args) -> args.id
    error(_) -> DELETE
  end
end

def list_target(input: JSON.Value) -> String
  case Spec.args(input, ListArgs.codec)
    ok(_) -> LIST
    error(_) -> LIST
  end
end

def run_all(
  ctx: Spec.Context,
  input: JSON.Value,
  roster: Fn[List[Profile]],
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  resuming: ATS[String, Bool],
) -> Result[String]
  args = try Spec.args(input, AgentArgs.codec)
  return error("agent needs at least one task") if args.tasks.empty?

  host = try need_host(ctx, AGENT)
  own = try need_session(ctx, AGENT)
  listed = roster.call()
  for task in args.tasks
    return error("a task needs a prompt") if task.prompt.strip.empty?
    return error("a task takes either `cwd` or `worktree`, not both") if task.cwd.some? and task.worktree.some?

    for name in option_list(profile_of(task))
      if not listed.any? { |p| p.name == name }
        return error("unknown profile #{name.inspect}: one of #{listed.map { |p| p.name }.join(", ")}")
      end
    end
  end

  parent = try parent_profile(host, own)
  store = gated(ctx, saving)
  if args.wait.unwrap_or(true)
    run_waiting(
      host,
      parent,
      args.tasks,
      limits,
      turns,
      waits,
      wakes,
      names,
      locks,
      store,
      ctx.root,
      ctx.env,
      resuming,
    )
  else
    run_async(
      host,
      own,
      parent,
      args.tasks,
      limits,
      turns,
      waits,
      wakes,
      names,
      locks,
      store,
      ctx.root,
      ctx.env,
      resuming,
    )
  end
end

def run_send(
  ctx: Spec.Context,
  input: JSON.Value,
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  trusted: List[String],
  resuming: ATS[String, Bool],
) -> Result[String]
  args = try Spec.args(input, SendArgs.codec)
  return error("agent_send needs some text") if args.text.strip.empty?

  host = try need_host(ctx, SEND)
  own = try need_session(ctx, SEND)
  return error("agent_send takes a subagent id, not the session's own") if args.id == own

  retained = (try host.retained.call()).include?(args.id)
  if retained
    # `false` blocks a second concurrent resume of this child without claiming a cap slot before `resume_allowed`.
    if not resuming.put_new(args.id, false)
      return error("subagent #{args.id} is running; wait for its answer or stop it with agent_stop first")
    end

    case resume_allowed(host, own, args.id, trusted)
      ok(_) -> nil
      error(e) ->
        resuming.delete(args.id)
        return error(e)
    end

    try claim_resume_slot(host, args.id, limits, turns, wakes, locks, saving, resuming)
  end

  store = gated(ctx, saving)
  if args.wait.unwrap_or(true)
    send_waiting(host, own, args, limits, turns, waits, wakes, names, locks, store, retained, resuming)
  else
    send_async(host, own, args, limits, turns, waits, wakes, names, locks, store, retained, resuming)
  end
end

## The deliverable store of this call: the session's own when the turn's tools offer `read_tool_output` to read it
## back with, else none, so no reference is ever answered that the coordinator cannot read.
def gated(ctx: Spec.Context, saving: Saving) -> Saving
  return saving if ctx.tools.any? { |tool| tool.name == Spill.NAME }

  saving.with(port: none)
end

## A task or follow-up that asks for a deliverable wants its child's next completion saved. Callers consume the
## flag with `take_save` in their completion first; `deliver` itself never consumes it.
def want(saving: Saving, child: String, deliverable: Optional[Bool]) -> Void
  if deliverable.unwrap_or(false)
    saving.wanted.put(child, true)
  end
end

## Whether the next completion of `child` is a Markdown deliverable, consumed: each completion saves at most once.
def take_save(saving: Saving, child: String) -> Bool
  case saving.wanted.get(child)
    ok(_) ->
      saving.wanted.delete(child)
      true
    error(_) -> false
  end
end

## The body of a deliverable answer: the whole answer saved as a session artifact of the parent first, with the
## reference and a bounded preview, or a failure note with the preview when it could not be saved. The reference is
## only ever answered after the save succeeded, so it always reads back. An empty answer saves nothing and answers
## with no reference, so it consumes no artifact quota.
def deliver(answer: String, saving: Saving) -> String
  return cut(answer) if answer.empty?

  for port in option_list(saving.port)
    case port.save.call(answer)
      ok(id) ->
        return "[deliverable: #{id}] #{answer.bytesize} bytes; use read_tool_output with this ID.\n#{cut(answer)}"
      error(e) -> return "[the deliverable was not saved: #{e.message}]\n#{cut(answer)}"
    end
  end

  "[the deliverable was not saved: read_tool_output is not shown in this session]\n#{cut(answer)}"
end

def run_stop(ctx: Spec.Context, input: JSON.Value) -> Result[String]
  args = try Spec.args(input, StopArgs.codec)
  host = try need_host(ctx, STOP)
  own = need_session(ctx, STOP).unwrap_or("")
  return error("agent_stop takes a subagent id, not the session's own") if args.id == own and not own.empty?

  case host.stop.call(args.id)
    ok(false) -> ok("idle")
    ok(_) -> ok("stopped")
    error(e) -> error(e)
  end
end

## The session's retained subagents, oldest first: one line per child with its stable id, state, provider/model,
## profile and folder. A stranger's id never reaches here: `host.retained` lists only the session's own children.
def run_list(ctx: Spec.Context, input: JSON.Value) -> Result[String]
  _ = try Spec.args(input, ListArgs.codec)
  host = try need_host(ctx, LIST)
  own = try need_session(ctx, LIST)
  ids = try host.retained.call()
  return ok("no retained subagents") if ids.empty?

  parent = try host.snapshot.call(own)
  ok(ids.map { |id| describe(host, parent, id, ctx.env) }.join("\n"))
end

def describe(host: Spec.Host, parent: Protocol.Session, id: String, env: Fn[String, Result[String]]) -> String
  case host.snapshot.call(id)
    ok(child) ->
      profile = child.profile.map { |shown| shown.name }.unwrap_or("build")
      "#{id} #{child_state(child)} #{child.provider}/#{child.model} #{profile}#{listed_place(child, parent, env)}"
    error(e) -> "#{id} gone: #{e.message}"
  end
end

## Where a retained child works for the coordinator: its managed worktree path and branch, its explicit folder when
## it differs from the session's, and nothing when it is the session's own. Best-effort: anything other than a
## Finn-managed worktree reads as an explicit folder.
def listed_place(child: Protocol.Session, parent: Protocol.Session, env: Fn[String, Result[String]]) -> String
  return "" if child.cwd == parent.cwd

  case worktree_branch(parent.cwd, child.cwd, env)
    some(branch) -> " worktree: #{child.cwd} (branch #{branch})"
    none -> " cwd: #{child.cwd}"
  end
end

## Delete one of the session's subagents: its turn stops first, and its conversation and artifacts go with it. Its
## worktree or folder, when it has one of its own, is always left in place for explicit cleanup by hand, as is an
## interrupted turn's unmerged work. Only the session's own children are deleted: a stranger's id, a deleted child
## and the session itself are refused exactly as the handle refuses them.
def run_delete(
  ctx: Spec.Context,
  input: JSON.Value,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
) -> Result[String]
  args = try Spec.args(input, DeleteArgs.codec)
  host = try need_host(ctx, DELETE)
  own = need_session(ctx, DELETE).unwrap_or("")
  return error("agent_delete takes a subagent id, not the session's own") if args.id == own and not own.empty?

  leftover = ""
  case host.snapshot.call(args.id)
    ok(child) ->
      for _ in option_list(child.turn_id)
        _ = host.stop.call(args.id)
      end

      case host.snapshot.call(own)
        ok(parent) -> leftover = delete_leftover(child, parent, ctx.env)
        error(_) -> nil
      end

    # An unloaded child whose folder is gone cannot be loaded for a snapshot, yet still belongs to this session
    # (`FindChild` already refused strangers with `KIND_SESSION_NOT_FOUND`): proceed straight to `host.delete`.
    error(e) if e.kind == Protocol.KIND_SESSION_UNAVAILABLE -> nil
    error(e) -> return error("subagent #{args.id} is gone: #{e.message}")
  end

  try host.delete.call(args.id)
  forget(turns, waits, wakes, saving, args.id)
  names.delete(args.id)
  ok("deleted #{args.id}#{leftover}")
end

## What a delete leaves behind: nothing for a child in the session's own folder, else its worktree or folder path
## for cleanup by hand. A delete never merges or removes work, dirty or merged: removing it stays explicit.
def delete_leftover(child: Protocol.Session, parent: Protocol.Session, env: Fn[String, Result[String]]) -> String
  return "" if child.cwd == parent.cwd

  case Worktree.managed_branch(parent.cwd, child.cwd, env)
    ok(branch) ->
      (
        " (its worktree #{child.cwd} (branch #{branch}) is left in place; remove it by hand: " +
        "`git worktree remove #{child.cwd}`, then `git branch -d #{branch}`)"
      )
    error(_) -> " (its folder #{child.cwd} is left in place; remove it by hand)"
  end
end

## Whether `agent_send` may resume the retained child `id`: it must be idle (one live writer per child), its folder
## must still exist, and it must not escape the parent's current confinement or trust. Anything else is refused
## before any message is sent: no folder is recreated, no turn is restarted, and no unfinished tool call is replayed.
## A child gone since, a stranger's id and the session itself are refused exactly as the handle refuses them.
def resume_allowed(host: Spec.Host, own: String, id: String, trusted: List[String]) -> Result[Void]
  child = try retained_child(host, id)

  for _ in option_list(child.turn_id)
    return error("subagent #{id} is running; wait for its answer or stop it with agent_stop first")
  end

  opened_child = case Sandbox.open(child.cwd)
    ok(real) -> ok(real)
    error(_) -> error("subagent #{id}'s folder #{child.cwd} is gone; delete it with agent_delete and start again")
  end

  real_child = try opened_child

  parent = try host.snapshot.call(own)
  opened_parent = case Sandbox.open(parent.cwd)
    ok(real) -> ok(real)
    error(e) -> error("session folder #{parent.cwd} cannot be opened: #{e.message}")
  end

  real_parent = try opened_parent

  if parent.confine and not Sandbox.inside?(real_parent, real_child)
    return error(
      "subagent #{id} works in #{child.cwd}, outside this confined session's folder; " +
      "delete it with agent_delete and start again",
    )
  end

  if Sandbox.trusted?(trusted, real_child) and not Sandbox.trusted?(trusted, real_parent)
    return error(
      "subagent #{id} works in trusted #{child.cwd}, outside this session's trust; " +
      "delete it with agent_delete and start again",
    )
  end

  ok()
end

## The retained child `id` for a resume, or why it is gone: a stranger's id, a deleted child and the session itself
## are refused exactly as the handle refuses them.
def retained_child(host: Spec.Host, id: String) -> Result[Protocol.Session]
  case host.snapshot.call(id)
    ok(session) -> ok(session)
    error(e) if e.kind == Protocol.KIND_SESSION_UNAVAILABLE ->
      error("subagent #{id} cannot be loaded (its folder may be gone); delete it with agent_delete and start again")
    error(e) -> error("subagent #{id} is gone: #{e.message}")
  end
end

# Every task's child, started up to `limits.max` at once (in input order) and collected as they finish, in input
# order. A child that fails to start fails only its task. A wait with no timeout loops on its heartbeat instead of
# stopping anything; a timed-out child is stopped but stays open for follow-up.
def run_waiting(
  host: Spec.Host,
  parent: String,
  tasks: List[AgentTask],
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  home: String,
  env: Fn[String, Result[String]],
  resuming: ATS[String, Bool],
) -> Result[String]
  done: Channel[Heard] = Channel.new([2 * tasks.size + 2, 4].max.unwrap!)
  live: List[Active] = []
  results: Map[Int, String] = {}
  next = 0
  while next < tasks.size or not live.empty?
    while next < tasks.size
      slot = ""
      if limits.max > 0
        case claim_new_slots(host, 1, limits, turns, wakes, locks, saving, resuming)
          ok(reserved) -> slot = reserved[0]
          error(_) -> break
        end
      end

      name = named(tasks[next], parent)
      case start_child(
        host,
        tasks[next],
        name,
        next,
        limits,
        done,
        turns,
        waits,
        wakes,
        names,
        locks,
        saving,
        home,
        env,
        resuming,
        slot,
      )
        ok(active) -> live = live.push(active)
        error(e) -> results = results.put(next, "#{name}: #{e.message}")
      end

      next = next + 1
    end

    if live.empty?
      # The cap is held by older children: the rest cannot start.
      while next < tasks.size
        results = results.put(next, "#{named(tasks[next], parent)}: #{capped(limits.max)}")
        next = next + 1
      end

      break
    end

    case done.recv(wait_ms(limits, live))
      ok(heard) ->
        case live.find { |a| a.id == heard.id }
          ok(active) ->
            live = live.select { |a| a.id != active.id }
            results = results.put(
              active.index,
              collected(host, active, heard.reason, turns, waits, wakes, names, saving, true),
            )
          error(_) -> nil
        end

      error(_) ->
        overdue = live.select { |a| past?(a) }
        if limits.timeout_ms > 0 and not overdue.empty?
          for active in overdue
            _ = host.stop.call(active.id)
            results = results.put(active.index, partial(host, active, limits, saving))
            forget(turns, waits, wakes, saving, active.id)
            live = live.select { |a| a.id != active.id }
          end
        else
          # A heartbeat with nothing overdue: reap gone children and answers the watcher missed, then wait again.
          # A real parent `/stop` cancels this task, so this never stops anything.
          reaped = reap_finished(host, live, turns, waits, wakes, names, saving)
          live = reaped.live
          for index in reaped.found.keys()
            for text in option_list(reaped.found.get(index))
              results = results.put(index, text)
            end
          end
        end
    end
  end

  ok(ordered(results, tasks.size).join("\n\n"))
end

def ordered(results: Map[Int, String], count: Int) -> List[String]
  out: List[String] = []
  for index in 0...count
    out = out.push(results.get(index).unwrap_or(""))
  end

  out
end

# The async wake this call owes for `child`, owed before its send runs: nobody while a waiter with a running turn
# owns the child's answer already (its finish goes to the waiter alone, so this call records nothing of its own
# for it); otherwise the wake, with any stale entry overwritten.
def claim_wake(
  host: Spec.Host,
  child: String,
  own: String,
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
) -> WakeClaim
  return WakeClaim(contended: true, prior: none) if live_waiter?(host, child, waits)

  prior = case wakes.get(child)
    ok(owed) -> some(owed)
    error(_) -> none
  end

  wakes.put(child, own)
  WakeClaim(contended: false, prior: prior)
end

# Whether a waiter with a running turn owns the child's answer already: a stale waiter entry (no running turn)
# owns nothing, so the caller overwrites it and reconciles the turn itself.
def live_waiter?(host: Spec.Host, child: String, waits: ATS[String, Address[Heard]]) -> Bool
  case waits.get(child)
    ok(_) ->
      case host.snapshot.call(child)
        ok(session) -> session.turn_id.some?
        error(_) -> false
      end

    error(_) -> false
  end
end

# Take back what the claim added when the send never ran: only the owed wake (restoring any earlier entry, which
# names the same session anyway), never another generation's turn or waiter.
def abandon_wake(wakes: ATS[String, String], child: String, prior: Optional[String]) -> Void
  case prior
    some(owed) -> wakes.put(child, owed)
    none -> wakes.delete(child)
  end
end

# Forget what this call's send recorded when the child is gone since: the turn only while it is still the accepted
# one, and the owed wake. A live turn or waiter belongs to another generation and is left alone.
def forget_own(
  turns: ATS[String, String],
  wakes: ATS[String, String],
  child: String,
  accepted: String,
  prior: Optional[String],
) -> Void
  forget_turn_if(turns, child, accepted)
  abandon_wake(wakes, child, prior)
end

# Delete the expected turn only while it is still `turn`: a newer turn another send recorded stays tracked.
def forget_turn_if(turns: ATS[String, String], child: String, turn: String) -> Void
  case turns.get(child)
    ok(recorded) if recorded == turn -> turns.delete(child)
    ok(_) -> nil
    error(_) -> nil
  end
end

# The per-child wake-claim lock: `dispatch` and a reconciling send each hold it across the owed-wake check and
# its consume only, never across a host call, so a wake in flight cannot deadlock it. Taking it only ever waits on
# the tables of one child, which no other child touches. Only table reads and writes run inside: nothing there
# yields, fails or returns early, so the lock always goes back.
def claim_lock(locks: ATS[String, Bool], child: String) -> Void
  while not locks.put_new(child, true)
    Task.sleep(0)
  end
end

def release_lock(locks: ATS[String, Bool], child: String) -> Void
  locks.delete(child)
end

# The atomic claim of the owed async wake for `turn`: of `dispatch` and the reconciling send racing the same
# finish, exactly one finds the wake still owed for the expected turn and consumes it, so exactly one wakes. Only
# the delivered turn's entries go, so a newer turn stays tracked.
def take_wake(
  locks: ATS[String, Bool],
  child: String,
  turn: String,
  turns: ATS[String, String],
  wakes: ATS[String, String],
) -> Optional[String]
  claim_lock(locks, child)
  claimed = claim_wake_held(child, turn, turns, wakes)
  release_lock(locks, child)
  claimed
end

# `take_wake` for the timeout: a waiter that took the turn over owns it, checked under the same lock a waited send
# registers under, so of the two exactly one owns the turn.
def take_unwaited_wake(
  locks: ATS[String, Bool],
  child: String,
  turn: String,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
) -> Optional[String]
  claim_lock(locks, child)
  claimed: Optional[String] = none
  if not waits.get(child).ok?
    claimed = claim_wake_held(child, turn, turns, wakes)
  end

  release_lock(locks, child)
  claimed
end

def claim_wake_held(
  child: String,
  turn: String,
  turns: ATS[String, String],
  wakes: ATS[String, String],
) -> Optional[String]
  owned = wakes.get(child).unwrap_or("")
  live = turns.get(child).unwrap_or("")
  claimed: Optional[String] = none
  # An empty turn or a missing entry never matches a tracked turn, so only the expected turn's own entries go.
  if not owned.empty? and not turn.empty? and live == turn
    forget_own(turns, wakes, child, turn, none)
    claimed = some(owned)
  end

  claimed
end

# The turn a send to `child` started or queued into, so its finish can be reconciled.
def send_turn(host: Spec.Host, child: String, text: String) -> Result[String]
  case host.send.call(child, text)
    ok(sent) -> ok(sent.turn_id)
    error(e) -> error(e.message)
  end
end

# The send answered with `accepted`, the turn it started or queued into: a child send always answers with one
# (only a parked wake answers empty, which never comes from a send). It is recorded at once, so a finish landing
# between the send and the snapshot below still finds its turn. The snapshot then reconciles it: a running turn is
# the live one (the accepted turn when nothing slipped between, else the turn holding the queued text now) and
# stays recorded, so the cap counts it however the wake went; an idle child already holds the accepted turn's
# answer and wakes from it, with `ended` for the reason the deferred finish carried; only a child gone since
# fails. The waiter with a running turn that made this call contended owns the ended turn instead, so nothing
# wakes and nothing this call did not add is removed: an owed wake and the waiter entry belong to their own calls.
def reconcile_async(
  host: Spec.Host,
  child: String,
  own: String,
  accepted: String,
  claim: WakeClaim,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Result[Void]
  if not claim.contended and not accepted.empty?
    turns.put(child, accepted)
  end

  case host.snapshot.call(child)
    ok(session) ->
      case session.turn_id
        some(running) if running != accepted ->
          # The live turn stays recorded while it runs; a contended call records nothing of its own, since the
          # waiter owns the answer and its own entries track it.
          if not claim.contended
            turns.put(child, running)
          end

          ok()
        some(_) -> ok()
        # A waiter with a running turn that made this call contended owns the ended turn instead, so nothing
        # wakes and nothing this call did not add is removed.
        none if claim.contended -> ok()
        none ->
          # Idle: the accepted turn already ended. Whoever of this call and the racing watcher claims the
          # still-owed wake delivers it; the wake itself runs past the claim, never under the lock.
          case take_wake(locks, child, accepted, turns, wakes)
            some(_) ->
              end_timer(saving, child, accepted)
              wake_now(host, own, child, names, saving, "ended")
              ok()
            none -> ok()
          end
      end

    error(e) ->
      if not claim.contended
        forget_own(turns, wakes, child, accepted, claim.prior)
        saving.wanted.delete(child)
      end

      error(e.message)
  end
end

# Every task's child at once when the whole batch fits; otherwise nothing starts and the call fails with the cap, so
# no started id is ever lost and no unknown child is left running. Each answer wakes the session when it comes.
def run_async(
  host: Spec.Host,
  own: String,
  parent: String,
  tasks: List[AgentTask],
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  home: String,
  env: Fn[String, Result[String]],
  resuming: ATS[String, Bool],
) -> Result[String]
  slots = try claim_new_slots(host, tasks.size, limits, turns, wakes, locks, saving, resuming)
  started: List[String] = []
  shown: Map[String, String] = {}
  kept: Map[String, Bool] = {}
  index = 0
  for task in tasks
    name = named(task, parent)
    created = host.create.call(
      Spec.NewChild(profile: profile_of(task), cwd: task.cwd, worktree: task.worktree, retain: task.retain),
    )

    case created
      error(e) ->
        release_slots(resuming, slots)
        cleanup_started(host, started, turns, waits, wakes, names, saving)
        return error(e.message)
      ok(_) -> nil
    end

    child = created.unwrap_or("")
    started = started.push(child)
    names.put(child, name)
    kept = kept.put(child, task.retain.unwrap_or(false))
    place = place_of(host, child, home, task.worktree.some?, env)
    shown = shown.put(child, suffixed(place))
    # The wake is owed before the send runs, unless a waiter with a running turn owns the child's answer already.
    claim = claim_wake(host, child, own, waits, wakes)
    case ensure_watch(host, child, turns, waits, wakes, names, locks, saving)
      error(e) ->
        release_slots(resuming, slots)
        unstarted(host, child, place, turns, waits, wakes, names, saving, env)
        cleanup_started(host, started, turns, waits, wakes, names, saving)
        return error(e.message)
      ok(_) -> nil
    end

    case send_turn(host, child, task.prompt)
      error(e) ->
        release_slots(resuming, slots)
        unstarted(host, child, place, turns, waits, wakes, names, saving, env)
        cleanup_started(host, started, turns, waits, wakes, names, saving)
        return error(e.message)
      ok(accepted) ->
        want(saving, child, task.deliverable)
        reconciled = reconcile_async(host, child, own, accepted, claim, turns, wakes, names, locks, saving)
        if index < slots.size
          resuming.delete(slots[index])
        end

        case reconciled
          ok(_) -> time_turn(host, child, limits, turns, waits, wakes, names, locks, saving)
          error(e) ->
            release_slots(resuming, slots)
            cleanup_started(host, started, turns, waits, wakes, names, saving)
            return error(e.message)
        end
    end

    index = index + 1
  end

  ok(started.map { |id| id + shown.get(id).unwrap_or("") + kept_suffix(kept, id) }.join("\n"))
end

# The timeout of the background turn a send just left tracked (none when it already ended, or when a waiter owns it):
# past `limits.timeout_ms` that turn is stopped and wakes with the part of its answer there is. One timer per turn,
# armed by the send that started it: a follow-up queued into the running turn keeps that turn's deadline, a later
# turn has its own, and a turn that ends first ends its timer (`end_timer`). The timer runs as a task of the parent's
# turn that ran the call: a `/stop` while that turn still runs ends it, and once that turn is over it runs on.
def time_turn(
  host: Spec.Host,
  child: String,
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Void
  turn = turns.get(child).unwrap_or("")
  return if limits.timeout_ms <= 0 or turn.empty? or not wakes.get(child).ok? or waits.get(child).ok?

  _ = Task.spawn do timer(host, child, turn, limits, turns, waits, wakes, names, locks, saving) end
end

# Waits out `turn`'s timeout unless its end comes first. A turn that already has a timer keeps it, and a turn that
# ended before this timer was there to be ended is no longer tracked: either way this timer ends at once.
def timer(
  host: Spec.Host,
  child: String,
  turn: String,
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Void
  key = timer_key(child, turn)
  ended: Channel[Bool] = Channel.new(1)
  return if not saving.timers.put_new(key, ended.address)

  if turns.get(child).unwrap_or("") != turn
    saving.timers.delete(key)
    return
  end

  return if ended.recv(limits.timeout_ms).ok?

  saving.timers.delete(key)
  timed_out(host, child, turn, limits, turns, waits, wakes, names, locks, saving)
end

def timer_key(child: String, turn: String) -> String = "#{child}\n#{turn}"

# Ends the timer of `turn`, or of every turn of `child` when `turn` is empty: its turn ended, a waiter owns it, or it
# is no longer owed.
def end_timer(saving: Saving, child: String, turn: String) -> Void
  keys = [timer_key(child, turn)]
  if turn.empty?
    keys = saving.timers.keys().select { |key| key.start_with?(timer_key(child, "")) }
  end

  for key in keys
    case saving.timers.get(key)
      ok(address) -> _ = address.send(true, 0)
      error(_) -> nil
    end

    saving.timers.delete(key)
  end
end

# The deadline of `turn`. A waiter that took the turn over owns it and its own deadline. Otherwise whoever of this
# timer and the watcher claims the owed wake delivers it, so it wakes once: a turn still running is stopped (that
# turn only) and wakes with the timeout, and a turn that already ended, whose finish never came, wakes as `ended`.
def timed_out(
  host: Spec.Host,
  child: String,
  turn: String,
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Void
  return if waits.get(child).ok?

  running = case host.snapshot.call(child)
    ok(session) -> some(session.turn_id.unwrap_or(""))
    error(_) -> none
  end

  for now in option_list(running)
    return if not now.empty? and now != turn

    for own in option_list(take_unwaited_wake(locks, child, turn, turns, waits, wakes))
      reason = "ended"
      if now == turn
        reason = stopped_reason(host, child, turn, limits, turns)
      end

      wake_now(host, own, child, names, saving, reason)
    end
  end
end

# Stops `turn` alone, so a turn that started since is never stopped: the timeout, or `ended` when the turn ended
# first, or the timeout with why the stop failed. A waited send that queues into the turn after its wake was claimed
# here gets the stopped answer as its own.
def stopped_reason(host: Spec.Host, child: String, turn: String, limits: Limits, turns: ATS[String, String]) -> String
  text = "timed out after #{limits.timeout_ms} ms"
  stopped = case host.stop_turn
    some(stop) -> stop.call(child, turn)
    none -> host.stop.call(child)
  end

  case stopped
    ok(true) -> text
    ok(_) -> "ended"
    error(e) ->
      # The turn may still run: it stays tracked, so the cap counts it.
      _ = turns.put_new(child, turn)
      "#{text}; the stop failed: #{e.message}"
  end
end

## How an async answer names a retained child: its id with a `(retained)` mark, else its id alone.
def kept_suffix(kept: Map[String, Bool], id: String) -> String
  return " (retained)" if kept.get(id).unwrap_or(false)

  ""
end

def capped(max: Int) -> String
  (
    "at most #{max} subagents run at once of this session: start more after a running one answers, or stop one " +
    "with agent_stop"
  )
end

def send_waiting(
  host: Spec.Host,
  own: String,
  args: SendArgs,
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  retained: Bool,
  resuming: ATS[String, Bool],
) -> Result[String]
  done: Channel[Heard] = Channel.new(4)
  addr = done.address
  id = args.id
  # The follow-up keeps the display name the child's first call recorded: an unknown id keeps its id, and nothing
  # is stored for it, so a refused id leaves no name behind.
  name = case names.get(id)
    ok(known) -> known
    error(_) -> id
  end

  case ensure_watch(host, id, turns, waits, wakes, names, locks, saving)
    error(e) ->
      if retained
        resuming.delete(id)
      end

      return error(e.message)
    ok(_) -> nil
  end

  # The waiter owns the child's next answer and its own deadline: a background timer of the same turn ends.
  claim_lock(locks, id)
  waits.put(id, addr)
  release_lock(locks, id)
  end_timer(saving, id, "")
  sent = host.send.call(id, args.text)
  case sent
    error(e) ->
      if retained
        resuming.delete(id)
      end

      forget(turns, waits, wakes, saving, id)
      return error(e.message)
    ok(accepted) ->
      if not accepted.turn_id.empty?
        turns.put(id, accepted.turn_id)
      end
  end

  want(saving, id, args.deliverable)
  active = Active(index: 0, id: id, name: name, deadline: deadline(limits))
  case turn_of_child(host, id)
    ok(turn) ->
      turns.put(id, turn)
      if retained
        resuming.delete(id)
      end

    error(e) ->
      if retained
        resuming.delete(id)
      end

      # The turn may have finished between `send` and the snapshot: its finish is already waiting, so it is
      # collected instead of failing a child that has an answer.
      case done.recv(0)
        ok(heard) -> return ok(collected(host, active, heard.reason, turns, waits, wakes, names, saving, false))
        error(_) ->
          forget(turns, waits, wakes, saving, id)
          return error(e.message)
      end
  end

  while true
    case done.recv(wait_ms(limits, [active]))
      ok(heard) -> return ok(collected(host, active, heard.reason, turns, waits, wakes, names, saving, false))
      error(_) ->
        if limits.timeout_ms > 0 and past?(active)
          _ = host.stop.call(id)
          text = partial(host, active, limits, saving)
          forget(turns, waits, wakes, saving, id)
          return ok(text)
        end

        # A heartbeat with no deadline: the turn is still running, so wait again. A child gone since is an
        # error, and an answer the watcher missed is collected from its snapshot.
        case host.snapshot.call(id)
          ok(session) ->
            if session.turn_id.some?
              nil
            else
              # Collected before anything is cleared: the completion consumes its deliverable flag while saving,
              # and clears the tables itself; clearing first would lose the reference.
              return ok(collected(host, active, "ended", turns, waits, wakes, names, saving, false))
            end

          error(e) ->
            forget(turns, waits, wakes, saving, id)
            return error(e.message)
        end
    end
  end

  error("the agent call stopped with its turn")
end

def send_async(
  host: Spec.Host,
  own: String,
  args: SendArgs,
  limits: Limits,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  retained: Bool,
  resuming: ATS[String, Bool],
) -> Result[String]
  id = args.id
  # The wake is owed before the send runs, unless a waiter with a running turn owns the child's answer already.
  claim = claim_wake(host, id, own, waits, wakes)
  case ensure_watch(host, id, turns, waits, wakes, names, locks, saving)
    error(e) ->
      if retained
        resuming.delete(id)
      end

      if not claim.contended
        abandon_wake(wakes, id, claim.prior)
      end

      return error(e.message)
    ok(_) -> nil
  end

  sent = send_turn(host, id, args.text)
  case sent
    error(e) ->
      if retained
        resuming.delete(id)
      end

      if not claim.contended
        abandon_wake(wakes, id, claim.prior)
      end

      error(e.message)
    ok(accepted) ->
      want(saving, id, args.deliverable)
      reconciled = reconcile_async(host, id, own, accepted, claim, turns, wakes, names, locks, saving)
      if retained
        resuming.delete(id)
      end

      case reconciled
        ok(_) ->
          time_turn(host, id, limits, turns, waits, wakes, names, locks, saving)
          ok(id)
        error(e) -> error(e.message)
      end
  end
end

# One finished child: its last answer under its name, or why it cannot be read. A deliverable answer is saved
# as the parent's artifact before anything else, so the reference it carries always reads back. A child this call
# started is deleted with its answer, so no worker of it is left; a follow-up child stays open.
def collected(
  host: Spec.Host,
  active: Active,
  reason: String,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
  remove: Bool,
) -> String
  text = case host.snapshot.call(active.id)
    ok(session) ->
      answer = last_answer(session.history)
      body = cut(answer)
      if take_save(saving, active.id)
        body = deliver(answer, saving)
      end

      shown = headed(active, head(active.name, session.provider, session.model, reason), body)
      # A retained child stays instead of going: its answer names its stable id for `agent_list`, `agent_send`
      # and `agent_delete`.
      if active.retain
        shown = "#{shown}\n[retained as #{active.id}]"
      end

      shown
    error(e) -> "#{active.name}: could not read the answer: #{e.message}"
  end

  forget(turns, waits, wakes, saving, active.id)
  if remove and not active.retain
    _ = host.delete.call(active.id)
    names.delete(active.id)
  end

  text
end

# A child past its deadline: its turn is stopped, and the result holds the part of the answer there is, saved as
# a deliverable when one was asked for. The child stays open for `agent_send` follow-up.
def partial(host: Spec.Host, active: Active, limits: Limits, saving: Saving) -> String
  text = "timed out after #{limits.timeout_ms} ms"
  case host.snapshot.call(active.id)
    ok(session) ->
      answer = last_answer(session.history)
      body = cut(answer)
      if take_save(saving, active.id)
        body = deliver(answer, saving)
      end

      headed(active, head(active.name, session.provider, session.model, text), body)
    error(e) -> "#{active.name}: #{text}: #{e.message}"
  end
end

## A headed answer with where the child worked: its place between the head and the answer, or the head alone.
def headed(active: Active, head: String, answer: String) -> String
  return "#{head}\n#{answer}" if active.place.empty?

  "#{head}\n#{active.place}\n#{answer}"
end

def head(name: String, provider: String, model: String, reason: String) -> String
  "#{name} (#{provider}/#{model}): #{reason}"
end

def named(task: AgentTask, parent: String) -> String = profile_of(task).unwrap_or(parent)

def profile_of(task: AgentTask) -> Optional[String]
  case task.agent
    some(name) if not name.empty? -> some(name)
    _ -> none
  end
end

def parent_profile(host: Spec.Host, own: String) -> Result[String]
  case host.snapshot.call(own)
    ok(session) ->
      for profile in option_list(session.profile)
        return ok(profile.name)
      end

      ok("build")
    error(e) -> error(e.message)
  end
end

def start_child(
  host: Spec.Host,
  task: AgentTask,
  name: String,
  index: Int,
  limits: Limits,
  done: Channel[Heard],
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  home: String,
  env: Fn[String, Result[String]],
  resuming: ATS[String, Bool],
  slot: String,
) -> Result[Active]
  created = host.create.call(
    Spec.NewChild(profile: profile_of(task), cwd: task.cwd, worktree: task.worktree, retain: task.retain),
  )

  case created
    ok(_) -> nil
    error(e) ->
      release_slot(resuming, slot)
      return error(e.message)
  end

  child = created.unwrap_or("")

  names.put(child, name)
  place = place_of(host, child, home, task.worktree.some?, env)
  addr = done.address
  case ensure_watch(host, child, turns, waits, wakes, names, locks, saving)
    error(e) ->
      release_slot(resuming, slot)
      unstarted(host, child, place, turns, waits, wakes, names, saving, env)
      return error(e.message)
    ok(_) -> nil
  end

  waits.put(child, addr)
  case host.send.call(child, task.prompt)
    error(e) ->
      release_slot(resuming, slot)
      unstarted(host, child, place, turns, waits, wakes, names, saving, env)
      return error(e.message)
    ok(accepted) ->
      if not accepted.turn_id.empty?
        turns.put(child, accepted.turn_id)
      end
  end

  want(saving, child, task.deliverable)

  case turn_of_child(host, child)
    ok(turn) ->
      turns.put(child, turn)
      release_slot(resuming, slot)
    error(e) ->
      # The turn may have finished between `send` and the snapshot: its finish is already waiting for the waiter,
      # so the child keeps its turn instead of failing with an answer on its way.
      case done.recv(0)
        ok(heard) ->
          turns.put(child, heard.turn_id)
          release_slot(resuming, slot)
        error(_) ->
          release_slot(resuming, slot)
          cleanup_one(host, child, turns, waits, wakes, names, saving)
          return error(e.message)
      end
  end

  ok(
    Active(
      index: index,
      id: child,
      name: name,
      place: place.text,
      deadline: deadline(limits),
      retain: task.retain.unwrap_or(false),
    ),
  )
end

## Where the child works for the coordinator: its worktree path and branch, its explicit folder when it differs from
## the session's (`home`), and nothing when it is the session's own. A child gone since names nothing, never the
## session's own folder as a worktree.
def place_of(host: Spec.Host, child: String, home: String, managed: Bool, env: Fn[String, Result[String]]) -> Place
  seen = host.snapshot.call(child)
  gone = not seen.ok?
  root = case seen
    ok(session) -> session.cwd
    error(_) -> home
  end

  return Place(root: home, branch: none, text: "") if gone

  branch: Optional[String] = none
  if managed and seen.ok?
    case Worktree.branch_of(root, env)
      ok(found) -> branch = some(found)
      error(_) -> nil
    end
  end

  if managed
    line = "worktree: #{root}"
    for name in option_list(branch)
      line = "worktree: #{root} (branch #{name})"
    end

    return Place(root: root, branch: branch, text: line)
  end

  return Place(root: root, branch: none, text: "") if root == home

  Place(root: root, branch: none, text: "cwd: #{root}")
end

## How the `agent` answer names a child with somewhere of its own: its id and its place, else its id alone.
def suffixed(place: Place) -> String
  return "" if place.text.empty?

  " #{place.text}"
end

## A child whose turn never started is gone: its session is deleted, and its managed worktree (which never ran) is
## removed when that is safe. A child past its first send keeps its worktree, whatever stopped it.
def unstarted(
  host: Spec.Host,
  child: String,
  place: Place,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
  env: Fn[String, Result[String]],
) -> Void
  cleanup_one(host, child, turns, waits, wakes, names, saving)
  for branch in option_list(place.branch)
    Worktree.release(place.root, branch, env)
  end
end

# The one watcher of a child: later watches of the same names keep this first handler by the `Watch` contract,
# so every waiter registers through it. It sends the finish to the waiter of its turn, or wakes the parent when an
# async turn owes it a wake. The handler reads who to wake from the tables, never from what the registering call
# captured, so a child a waited start registered wakes the same as one an async start did. A turn id it does not
# expect is stale and dropped, so no duplicate or misdirected wake ever runs.
def ensure_watch(
  host: Spec.Host,
  child: String,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Result[Void]
  host.watch.call(
    child,
    ["turn_finished"],
    ->(seen: Spec.Seen) { dispatch(host, child, turns, waits, wakes, names, locks, saving, seen) },
  )
end

def dispatch(
  host: Spec.Host,
  child: String,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  seen: Spec.Seen,
) -> Void
  turn = turn_of(seen)
  reason = reason_of(seen)
  case turns.get(child)
    ok(expected) if turn != "" and turn != expected ->
      end_timer(saving, child, turn)
      return
    ok(_) -> nil
    error(_) ->
      # No expected turn yet: the send has not recorded it. A waiter still gets it, so a fast finish cannot hang;
      # without a waiter nothing is delivered: an owed async wake stays owed for its send to reconcile, so a late
      # or duplicate turn can neither wake nor hide the live turn, and anything else is stale and dropped.
      case waits.get(child)
        ok(addr) ->
          _ = addr.send(Heard(id: child, turn_id: turn, reason: reason), 1000)
          waits.delete(child)
          return
        error(_) -> return
      end
  end

  case waits.get(child)
    ok(addr) ->
      # The waiter owns this turn's answer: a waited call waits for it, and a follow-up sent while an async turn
      # ran is answered by it. Its entries go, but never an async wake: the send that owes one reconciles it from
      # its own snapshot, and a send that queued into this turn never owed one.
      _ = addr.send(Heard(id: child, turn_id: turn, reason: reason), 1000)
      forget_turn_if(turns, child, turn)
      waits.delete(child)
      end_timer(saving, child, turn)
    error(_) ->
      # The async turn's wake: of this arm and the reconciling send racing the same finish, exactly one claims
      # the still-owed wake and delivers it, so a second event for the turn finds nothing and never wakes twice.
      # Only the delivered turn's entry goes, so a newer turn stays tracked. The wake itself runs past the claim,
      # never under the lock.
      case wakes.get(child)
        ok(_) ->
          for own in option_list(take_wake(locks, child, turn, turns, wakes))
            end_timer(saving, child, turn)
            wake_parent(host, own, child, names, saving, seen, reason)
          end

        error(_) ->
          # A turn nobody waits for and nobody is owed a wake for: stale or idle, never a wake. Its entry goes so
          # the cap never counts a turn nobody owns, with a deliverable nobody will collect.
          turns.delete(child)
          saving.wanted.delete(child)
          end_timer(saving, child, "")
      end
  end
end

# The wake of an async answer: one event wakes once, and a child gone since is no wake. The wake comes from the
# extension, since only a child's own handle wakes as the child.
def wake_parent(
  host: Spec.Host,
  own: String,
  child: String,
  names: ATS[String, String],
  saving: Saving,
  seen: Spec.Seen,
  reason: String,
) -> Void
  wake_now(host, own, child, names, saving, reason)
end

# The same wake without the event at hand: the answer the child's snapshot holds now, under the same headed line.
# A send that reconciles an already-ended turn wakes this way, with `ended` for the reason the deferred finish
# carried, as a missed answer the heartbeat reaps does. The flag is consumed up front: `take_wake` claimed this
# turn, so no newer flag for this child can exist at this point.
def wake_now(
  host: Spec.Host,
  own: String,
  child: String,
  names: ATS[String, String],
  saving: Saving,
  reason: String,
) -> Void
  saved = take_save(saving, child)
  snapshot = case host.snapshot.call(child)
    ok(session) -> some(session)
    error(_) -> none
  end

  for session in option_list(snapshot)
    display = case names.get(child)
      ok(name) -> name
      error(_) -> child
    end

    answer = last_answer(session.history)
    body = cut(answer)
    if saved
      body = deliver(answer, saving)
    end

    headed = head(display, session.provider, session.model, reason)
    _ = host.send.call(own, "#{headed}\n#{body}")
  end
end

def cleanup_one(
  host: Spec.Host,
  child: String,
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
) -> Void
  forget(turns, waits, wakes, saving, child)
  names.delete(child)
  _ = host.delete.call(child)
end

def cleanup_started(
  host: Spec.Host,
  started: List[String],
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
) -> Void
  for child in started
    cleanup_one(host, child, turns, waits, wakes, names, saving)
  end
end

def forget(
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  saving: Saving,
  child: String,
) -> Void
  turns.delete(child)
  waits.delete(child)
  wakes.delete(child)
  saving.wanted.delete(child)
  end_timer(saving, child, "")
end

# Atomically reserve a cap slot for the retained child `id` (which already holds `resuming[id] == false`): dead turns
# are pruned outside `CAP_LOCK`, and the active count plus reservation run under `CAP_LOCK` with table operations
# alone, so two concurrent resumes of distinct children cannot both pass `limits.max`.
def claim_resume_slot(
  host: Spec.Host,
  id: String,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  resuming: ATS[String, Bool],
) -> Result[Void]
  return ok() if limits.max == 0

  idle = prune_turns(host, turns, wakes, saving)
  claim_lock(locks, CAP_LOCK)
  allowed = active_count(turns, resuming, idle) < limits.max
  if allowed
    resuming.put(id, true)
  else
    resuming.delete(id)
  end

  release_lock(locks, CAP_LOCK)
  return ok() if allowed

  error(capped(limits.max))
end

# Atomically reserve `count` cap slots for newly started children under `CAP_LOCK`, returning their keys in `resuming`.
def claim_new_slots(
  host: Spec.Host,
  count: Int,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  resuming: ATS[String, Bool],
) -> Result[List[String]]
  return ok([]) if limits.max == 0

  idle = prune_turns(host, turns, wakes, saving)
  claim_lock(locks, CAP_LOCK)
  slots: List[String] = []
  allowed = active_count(turns, resuming, idle) + count <= limits.max
  if allowed
    for _i in 0...count
      slots = slots.push(reserve_key(resuming))
    end
  end

  release_lock(locks, CAP_LOCK)
  return ok(slots) if allowed

  error(capped(limits.max))
end

def reserve_key(resuming: ATS[String, Bool]) -> String
  while true
    slot = "$slot-#{OpenSSL.Random.hex(8)}"
    return slot if resuming.put_new(slot, true)
  end

  ""
end

def release_slot(resuming: ATS[String, Bool], slot: String) -> Void
  if not slot.empty?
    resuming.delete(slot)
  end
end

def release_slots(resuming: ATS[String, Bool], slots: List[String]) -> Void
  for slot in slots
    resuming.delete(slot)
  end
end

# Inspect `turns` outside `CAP_LOCK`: a child whose turn has ended since (its parent `/stop` stopped it, or its answer
# is on its way) frees its slot at once, while an async turn still owed its wake keeps its entry and is recorded in
# the returned map so `active_count` skips that turn id. Freeing the slot never drops a deliverable flag unless the
# child itself is gone (`KIND_SESSION_NOT_FOUND`).
def prune_turns(
  host: Spec.Host,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  saving: Saving,
) -> Map[String, String]
  idle: Map[String, String] = {}
  for id in turns.keys()
    recorded = turns.get(id).unwrap_or("")
    case host.snapshot.call(id)
      ok(session) if session.turn_id.some? -> nil
      ok(_) ->
        case wakes.get(id)
          ok(_) -> idle = idle.put(id, recorded)
          error(_) ->
            forget_turn_if(turns, id, recorded)
            end_timer(saving, id, recorded)
        end

      error(e) if e.kind == Protocol.KIND_SESSION_NOT_FOUND -> forget_turn(turns, saving, id)
      error(_) -> nil
    end
  end

  idle
end

# How many slots are held now under `CAP_LOCK`: tracked turns (excluding async turns `prune_turns` already saw idle
# on the same turn id) plus in-flight slot reservations (`resuming[key] == true`), deduplicated by key. Only table
# reads run here, never a host call.
def active_count(turns: ATS[String, String], resuming: ATS[String, Bool], idle: Map[String, String]) -> Int
  count = 0
  counted: List[String] = []
  for id in turns.keys()
    recorded = turns.get(id).unwrap_or("")
    if not recorded.empty? and idle.get(id) != some(recorded)
      count = count + 1
      counted = counted.push(id)
    end
  end

  for id in resuming.keys()
    if resuming.get(id) == ok(true) and not counted.include?(id)
      count = count + 1
    end
  end

  count
end

def forget_turn(turns: ATS[String, String], saving: Saving, id: String) -> Void
  turns.delete(id)
  saving.wanted.delete(id)
  end_timer(saving, id, "")
end

# A heartbeat with nothing overdue: children gone since fail their task, and answers the watcher missed are
# collected from their snapshots, so a dropped event never hangs the call.
def reap_finished(
  host: Spec.Host,
  live: List[Active],
  turns: ATS[String, String],
  waits: ATS[String, Address[Heard]],
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
) -> Reaped
  kept: List[Active] = []
  found: Map[Int, String] = {}
  for active in live
    case host.snapshot.call(active.id)
      ok(session) ->
        if session.turn_id.some?
          kept = kept.push(active)
        else
          # Collected before anything is cleared: the completion consumes its deliverable flag while saving, and
          # clears the tables itself; clearing first would lose the reference.
          found = found.put(active.index, collected(host, active, "ended", turns, waits, wakes, names, saving, true))
        end

      error(e) ->
        forget(turns, waits, wakes, saving, active.id)
        names.delete(active.id)
        found = found.put(active.index, "#{active.name}: #{e.message}")
    end
  end

  Reaped(live: kept, found: found)
end

def turn_of_child(host: Spec.Host, child: String) -> Result[String]
  case host.snapshot.call(child)
    ok(session) ->
      for turn in option_list(session.turn_id)
        return ok(turn)
      end

      error("the subagent ended before its turn started")
    error(e) -> error(e.message)
  end
end

def last_answer(history: List[Protocol.Message]) -> String
  said = history.select { |m| not m.thinking and m.tool.none? and m.stop.none? }
  return "" if said.empty?

  said.last.text
end

def reason_of(seen: Spec.Seen) -> String
  text = JSON.string(JSON.get(seen.data, "stop_reason").unwrap_or(JSON.from(""))).unwrap_or("")
  return "ended" if text.empty?

  text
end

def turn_of(seen: Spec.Seen) -> String
  JSON.string(JSON.get(seen.data, "turn_id").unwrap_or(JSON.from(""))).unwrap_or("")
end

def cut(answer: String) -> String
  return answer if answer.length <= MAX_ANSWER_CHARS

  shown = answer.slice(0, MAX_ANSWER_CHARS)
  "#{shown}\n[answer cut: #{answer.length} characters, the first #{MAX_ANSWER_CHARS} are shown]"
end

def need_host(ctx: Spec.Context, tool: String) -> Result[Spec.Host]
  case ctx.host
    some(host) -> ok(host)
    none -> error("#{tool} needs a session to run in")
  end
end

def need_session(ctx: Spec.Context, tool: String) -> Result[String]
  case ctx.session
    some(id) -> ok(id)
    none -> error("#{tool} needs a session to run in")
  end
end

def deadline(limits: Limits) -> Optional[Int]
  return none if limits.timeout_ms == 0

  some(Time.monotonic_ms + limits.timeout_ms)
end

def past?(active: Active) -> Bool
  for end_at in option_list(active.deadline)
    return Time.monotonic_ms >= end_at
  end

  false
end

def wait_ms(limits: Limits, live: List[Active]) -> Int
  bound = WAIT_MS
  if limits.heartbeat_ms > 0
    bound = limits.heartbeat_ms
  end

  ends = live.flat_map { |a| option_list(a.deadline) }
  return bound if ends.empty?

  [[ends.min.unwrap! - Time.monotonic_ms, 0].max.unwrap!, bound].min.unwrap!
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end
