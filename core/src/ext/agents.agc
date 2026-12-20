## The built-in subagent tools: `agent` starts one child session per task in the background, sends it its prompt
## and answers with the children's ids; `agent_send` sends a follow-up message to a child the same way; and
## `agent_stop` stops a child's turn. `agent_list` lists the session's retained subagents, and `agent_delete`
## removes one. They run over the session's own handle (`Spec.Context.host`), so a stranger's id, a deleted child
## and the session itself are refused exactly as the handle refuses them. Each answer wakes the session as a message
## of its own, cut at `MAX_ANSWER_CHARS` characters, under the child's name and provider and model;
## `Limits.timeout_ms` stops a turn that runs too long, and its wake keeps the part of the answer there is. A send
## to a running child queues into its session like a user message mid-turn and steers its turn at the next step
## boundary, without cancelling it. A child stays open for `agent_send` follow-up and dies with its parent. One
## watcher per child dispatches each `turn_finished` by turn id to the parent's wake, whose entry holds the real id
## of the session to wake. A turn
## nobody is owed a wake for is stale and never wakes. A wake is owed before its send runs. The send's accepted turn
## is recorded at once; a finish that lands before that finds no expectation and wakes nothing, and the send
## reconciles it from its own snapshot, waking exactly once for a turn that already ended. The expected turn is
## always recorded while its turn runs, so the cap counts it however the wake went. One watcher per child reads its
## events serially, but never atomically with the sends, and a full inbox drops an event outright: the pre-ack arm
## below therefore never consumes a wake, leaving every finish for the send that owns it to reconcile. Of the
## watcher, the reconciling send and the timeout racing one finish, exactly one wakes: the per-child claim lock makes
## the owed-wake check and its consume one atomic claim, held across the tables alone and never across a host call,
## so a wake in flight cannot deadlock it. Transient per-turn state (the expected turns, the wakes, the timers and the
## claim locks) is cleared on every completion, timeout, delete or release, so it never grows past the live turns;
## the names keep one display name per live child.
##
## A task or follow-up with `deliverable: true` saves the child's whole answer as a Markdown deliverable in the
## parent session's artifact store (`saving.port`, the same store `read_tool_output` reads), and answers with a
## bounded preview and a stable `[deliverable: ID]` reference instead of the whole text. The reference is only ever
## answered after the save succeeded, so it always reads back: a completion saves before the reference
## is claimed, a partial answer saves under its timeout head, and a write failure answers with a failure note and no
## reference. The deliverable stays after the child is deleted and after a server restart, under the store's own size
## limit, quota and cleanup; no sibling or stranger can read it, since `read_tool_output` reads only its own session.
##
## A task with `retain: true` keeps its child as a retained subagent instead: its conversation is kept on disk under
## the parent's id, so it stays discoverable after a server restart (`agent_list`) without appearing in the session
## list, and resumes with its prior context (`agent_send` with its id). A resumed child re-attaches to the same
## parent identity and authority, and is refused when its folder is gone or when it would escape the
## parent's confinement or trust; a send while it runs queues into its turn instead. A retained child is removed
## by `agent_delete` or with its parent; its worktree or
## folder, when it has one of its own, is always left in place for explicit cleanup by hand. A restart never restarts
## a child: its cut turn ends as `cancelled` in its file, with no tool call replayed and no new turn started. Without
## `retain` a child stays open for follow-up until it is deleted or its parent is.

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

## What bounds the subagents of a session: at most `max` children with a running turn (0 for no cap), and a child's
## turn stops `timeout_ms` after its prompt was sent (0 for no timeout).
struct Limits
  max: Int = 0
  timeout_ms: Int = 0
end

## Where a Markdown deliverable goes: the parent session's artifact store, with one wanted flag per live child.
## The flag is set when a task or follow-up asks for one and consumed by its completion, so each completion saves
## at most once; every completion, timeout, delete or release clears it, so it never grows past the live turns.
struct Saving
  port: Optional[Spill.Port]
  wanted: ATS[String, Bool]
  ## The timer of each background turn with a timeout, by `child\nturn`: the address its stop goes to, so a turn
  ## that ends first ends its timer. `time_turn` registers it here before spawning its task, and the timer
  ## removes its own entry as it exits; `end_timer` only signals it. Every completion, timeout, delete or
  ## release ends it, as it does `wanted`.
  timers: ATS[String, Address[Bool]]
  ## The turn each child's last steer queued into: only a turn that this steer may have started next takes the owed
  ## wake over (`moved_on`). None tracks no steer, and then no wake moves.
  steered: Optional[ATS[String, String]] = none
  ## The last turn of each child whose wake this session claimed (its finish, timeout or stop): a steer into it, while
  ## it still runs, is refused. None tracks no claim.
  claimed: Optional[ATS[String, String]] = none
  ## When each child's turn was first recorded as tracked, by `child\nturn` (monotonic ms): its timeout counts
  ## from there, so a turn adopted by a steer counts from the adoption, not from when it started. Recorded only
  ## while a timer is registered, and cleared with it, so a turn with no timeout leaves no moment behind.
  ## None tracks no moment.
  tracked_at: Optional[ATS[String, Int]] = none
end

## A `Saving` over the per-child tables, all of them tracking: `port` is where deliverables go.
def saving(
  port: Optional[Spill.Port],
  wanted: ATS[String, Bool],
  timers: ATS[String, Address[Bool]],
  steered: ATS[String, String],
  claimed: ATS[String, String],
  tracked_at: ATS[String, Int],
) -> Saving
  Saving(
    port: port,
    wanted: wanted,
    timers: timers,
    steered: some(steered),
    claimed: some(claimed),
    tracked_at: some(tracked_at),
  )
end

## The subagent tools: a roster read fresh on every call (and naming the profiles in their description), the bounds,
## the per-session tables of expected turns, wakes (one parent id per child with a turn running: who its finish
## wakes) and display names, and where Markdown deliverables go. The description is made
## when the tools are, so a session reads its profiles again on every turn.
def tools(
  roster: Fn[List[Profile]],
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  trusted: List[String] = [],
  resuming: Optional[ATS[String, Bool]] = none,
) -> List[Spec.Tool]
  gate = resuming.unwrap_or(ATS.new())
  [
    tool(
      AGENT,
      agent_description(roster),
      JSON.schema(AgentArgs),
      ->(ctx: Spec.Context, input: JSON.Value) {
        run_all(ctx, input, roster, limits, turns, wakes, names, locks, saving, gate)
      },
      &agent_target,
    ),
    tool(
      SEND,
      "Send a follow-up message to one of the session's subagents, or resume a retained one with its prior " +
      "context: `agent_list` lists them. Sent while the child runs, it queues into its running turn and steers " +
      "it at its next step boundary. It answers at once with the id, and the child's next answer wakes this " +
      "session later as a message of its own (the part of it there is when `FINN_SUBAGENT_TIMEOUT_MS` stops its " +
      "turn); do not wait or poll for it. With `deliverable: true` it also saves the answer as a Markdown " +
      "deliverable in this session: the wake carries the reference, read back with `read_tool_output`.",
      JSON.schema(SendArgs),
      ->(ctx: Spec.Context, input: JSON.Value) {
        run_send(ctx, input, limits, turns, wakes, names, locks, saving, trusted, gate)
      },
      &send_target,
    ),
    tool(
      STOP,
      "Stop the turn of one of the session's subagents: `stopped`, or `idle` when no turn runs.",
      JSON.schema(StopArgs),
      ->(ctx: Spec.Context, input: JSON.Value) { run_stop(ctx, input) },
      &stop_target,
    ),
    tool(
      LIST,
      "List the session's retained subagents, oldest first: one line per child with its id, state (`idle`, " +
      "`running`, or `interrupted (REASON)` when its last turn did not end as asked), provider/model, profile " +
      "and folder (a managed worktree with its branch, or nothing for the session's own). Retained children " +
      "stay after a server restart; without one the list is empty.",
      JSON.schema(ListArgs),
      ->(ctx: Spec.Context, input: JSON.Value) { run_list(ctx, input) },
      &list_target,
    ),
    tool(
      DELETE,
      "Delete one of the session's subagents: its turn stops first and its conversation and artifacts go, " +
      "while its worktree or folder, when it has one of its own, is left in place for cleanup by hand. " +
      "Deleting the session deletes its subagents the same way. Only the session's own children are deleted.",
      JSON.schema(DeleteArgs),
      ->(ctx: Spec.Context, input: JSON.Value) { run_delete(ctx, input, turns, wakes, names, saving) },
      &delete_target,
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
## The most characters of the error that a wake names.
MAX_WHY_CHARS = 500
## Lock key serializing slot checks and reservations in `locks` (never matches a session id).
CAP_LOCK = "$cap"
## The largest Int (64-bit): a deadline computed from it saturates here instead of overflowing.
INT_MAX = 9223372036854775807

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
  ## `agent_delete` or the session's own delete removes it. Without it the child is not listed after a restart.
  retain: Optional[Bool] = none
  ## Save the child's whole answer as a Markdown deliverable in this session: the result carries a stable
  ## `[deliverable: ID]` reference with a bounded preview, read back with `read_tool_output`, also after the child
  ## is gone. Without it the answer comes back cut at 8000 characters with no reference.
  deliverable: Optional[Bool] = none
end

struct AgentArgs
  tasks: List[AgentTask]
end

struct SendArgs
  id: String
  text: String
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
    "the answer names. Every subagent runs in the background: `agent` answers at once with their ids, one per " +
    "line (each with its worktree path and branch when it has one), and each answer wakes this session later as " +
    "a message of its own, under `NAME (provider/model): reason` and cut at 8000 characters; do not wait or poll " +
    "for it. A task with `retain: true` keeps its child as a retained subagent: `agent_list` lists it, " +
    "`agent_send` resumes it with its prior context (also after a server restart), and `agent_delete` removes it. " +
    "Every child stays open for `agent_send` after its answer: delete one you no longer need with `agent_delete`. " +
    "A task " +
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

## The `id` of the decoded `input`, or `fallback` (the tool's name) when it does not decode.
def id_target[T](input: JSON.Value, codec: Codec[T], fallback: String, id_of: Fn[T, String]) -> String
  case Spec.args(input, codec)
    ok(args) -> id_of.call(args)
    error(_) -> fallback
  end
end

def send_target(input: JSON.Value) -> String = id_target(input, SendArgs.codec, SEND, ->(args) { args.id })

def stop_target(input: JSON.Value) -> String = id_target(input, StopArgs.codec, STOP, ->(args) { args.id })

def delete_target(input: JSON.Value) -> String = id_target(input, DeleteArgs.codec, DELETE, ->(args) { args.id })

## The listed children have no name to show: the tool's own name, whatever the input.
def list_target(_input: JSON.Value) -> String = LIST

## One of the subagent tools: it never asks, and its shown target is `target_of` of the input.
def tool(
  name: String,
  description: String,
  input_schema: JSON.Value,
  run: Fn[Spec.Context, JSON.Value, Result[String]],
  target_of: Fn[JSON.Value, String],
) -> Spec.Tool
  Spec.Tool(
    name: name,
    description: description,
    input_schema: input_schema,
    asks: false,
    run: run,
    target: ->(_ctx: Spec.Context, input: JSON.Value) { ok(target_of.call(input)) },
  )
end

def run_all(
  ctx: Spec.Context,
  input: JSON.Value,
  roster: Fn[List[Profile]],
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  resuming: ATS[String, Bool],
) -> Result[String]
  try background_only(input, AGENT)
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
  run_async(host, own, parent, args.tasks, limits, turns, wakes, names, locks, store, ctx.root, ctx.env, resuming)
end

def run_send(
  ctx: Spec.Context,
  input: JSON.Value,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  trusted: List[String],
  resuming: ATS[String, Bool],
) -> Result[String]
  try background_only(input, SEND)
  args = try Spec.args(input, SendArgs.codec)
  return error("agent_send needs some text") if args.text.strip.empty?

  host = try need_host(ctx, SEND)
  own = try need_session(ctx, SEND)
  return error("agent_send takes a subagent id, not the session's own") if args.id == own

  retained = (try host.retained.call()).include?(args.id)
  if retained
    # `false` blocks a second send to the same child while this one is admitted, without claiming a cap slot
    # before `resume_allowed`.
    if not resuming.put_new(args.id, false)
      return error("another agent_send to subagent #{args.id} is in flight; wait for its answer or stop it")
    end

    case resume_allowed(host, own, args.id, trusted)
      ok(_) -> nil
      error(e) ->
        resuming.delete(args.id)
        return error(e)
    end
  end

  # A running child takes the text into its turn and needs no cap slot. The steer itself says whether a turn ran,
  # so a turn that ends meanwhile never lets the send start an uncapped one: only an idle child claims a slot and
  # starts a turn.
  store = gated(ctx, saving)
  steered = try steer_async(host, own, args, limits, turns, wakes, names, locks, store, retained, resuming)
  for id in option_list(steered)
    return ok(id)
  end

  if retained
    try claim_resume_slot(host, args.id, limits, turns, wakes, locks, saving, resuming)
  end

  held = retained or try claim_followup_slot(host, args.id, limits, turns, wakes, locks, saving, resuming)
  send_async(host, own, args, limits, turns, wakes, names, locks, store, held, resuming)
end

# `wait` is gone: every subagent runs in the background, so a call that still sends it is refused before any child
# starts or resumes, with what to do instead.
def background_only(input: JSON.Value, tool: String) -> Result[Void]
  case JSON.node(input)
    JSON.Node.Object(fields) if fields.keys.include?("wait") ->
      error(
        "#{tool} takes no `wait`: every subagent runs in the background and its answer wakes this session; drop it",
      )
    _ -> ok()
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
  forget(turns, wakes, saving, args.id)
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

## Whether `agent_send` may send to the retained child `id`: its folder must still exist, and it must not escape the
## parent's current confinement or trust. Anything else is refused before any message is sent: no folder is
## recreated, no turn is restarted, and no unfinished tool call is replayed. A running child is admitted: the send
## queues into its turn like a user message mid-turn, delivered at its next step boundary without cancelling it;
## one live admission at a time (the caller's `resuming` claim) keeps two concurrent sends from racing one child. A
## child gone since, a stranger's id and the session itself are refused exactly as the handle refuses them.
def resume_allowed(host: Spec.Host, own: String, id: String, trusted: List[String]) -> Result[Void]
  child = try retained_child(host, id)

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

# The async wake this call owes for `child`, owed before its send runs, with any stale entry overwritten: the
# entry it overwrote, if any, which `abandon_wake` puts back when the send never runs.
def claim_wake(child: String, own: String, wakes: ATS[String, String]) -> Optional[String]
  prior = case wakes.get(child)
    ok(owed) -> some(owed)
    error(_) -> none
  end

  wakes.put(child, own)
  prior
end

# Take back what the claim added when the send never ran: only the owed wake (restoring any earlier entry, which
# names the same session anyway), never another generation's turn.
def abandon_wake(wakes: ATS[String, String], child: String, prior: Optional[String]) -> Void
  case prior
    some(owed) -> wakes.put(child, owed)
    none -> wakes.delete(child)
  end
end

# Forget what this call's send recorded when the child is gone since: the turn only while it is still the accepted
# one, and the owed wake. A live turn of another generation is left alone.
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
  saving: Saving,
) -> Optional[String]
  claim_lock(locks, child)
  claimed = claim_wake_held(child, turn, turns, wakes)
  if claimed.some?
    for table in option_list(saving.claimed)
      table.put(child, turn)
    end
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
def send_turn(
  sending: Fn[String, String, Result[Protocol.MessageAccepted]],
  child: String,
  text: String,
) -> Result[String]
  case sending.call(child, text)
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
# fails.
def reconcile_async(
  host: Spec.Host,
  child: String,
  own: String,
  accepted: String,
  prior: Optional[String],
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Result[Void]
  if not accepted.empty?
    mark_tracked(saving, child, accepted)
    turns.put(child, accepted)
  end

  case host.snapshot.call(child)
    ok(session) ->
      case session.turn_id
        some(running) if running != accepted ->
          # The live turn stays recorded while it runs.
          mark_tracked(saving, child, running)
          turns.put(child, running)
          ok()
        some(_) -> ok()
        none ->
          # Idle: the accepted turn already ended. Whoever of this call and the racing watcher claims the
          # still-owed wake delivers it; the wake itself runs past the claim, never under the lock.
          case take_wake(locks, child, accepted, turns, wakes, saving)
            some(_) ->
              end_timer(saving, child, accepted)
              wake_now(host, own, child, accepted, names, saving, "ended")
              ok()
            none ->
              forget_turn_if(turns, child, accepted)
              ok()
          end
      end

    error(e) ->
      forget_own(turns, wakes, child, accepted, prior)
      saving.wanted.delete(child)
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
        cleanup_started(host, started, turns, wakes, names, saving)
        return error(e.message)
      ok(_) -> nil
    end

    child = created.unwrap_or("")
    started = started.push(child)
    names.put(child, name)
    kept = kept.put(child, task.retain.unwrap_or(false))
    place = place_of(host, child, home, task.worktree.some?, env)
    shown = shown.put(child, suffixed(place))
    # The wake is owed before the send runs.
    prior = claim_wake(child, own, wakes)
    case ensure_watch(host, child, limits, turns, wakes, names, locks, saving)
      error(e) ->
        release_slots(resuming, slots)
        unstarted(host, child, place, turns, wakes, names, saving, env)
        cleanup_started(host, started, turns, wakes, names, saving)
        return error(e.message)
      ok(_) -> nil
    end

    want(saving, child, task.deliverable)
    case send_turn(host.send, child, task.prompt)
      error(e) ->
        release_slots(resuming, slots)
        unstarted(host, child, place, turns, wakes, names, saving, env)
        cleanup_started(host, started, turns, wakes, names, saving)
        return error(e.message)
      ok(accepted) ->
        reconciled = reconcile_async(host, child, own, accepted, prior, turns, wakes, names, locks, saving)
        if index < slots.size
          resuming.delete(slots[index])
        end

        case reconciled
          ok(_) -> nil
          error(e) ->
            release_slots(resuming, slots)
            cleanup_started(host, started, turns, wakes, names, saving)
            return error(e.message)
        end
    end

    index = index + 1
  end

  ok(started.map { |id| id + shown.get(id).unwrap_or("") + kept_suffix(kept, id) }.join("\n"))
end

# The timeout of a child's turn: past `limits.timeout_ms` from when this session first tracked it that turn
# is stopped and wakes with the part of its answer there is. One timer per turn, armed by the watcher when the
# turn starts: a follow-up queued into the running turn keeps that turn's deadline, a later turn has its own,
# and a turn that ends first ends its timer (`end_timer`). The timer runs as a task of the watcher that
# dispatched the start, so neither the end of the parent turn that sent the child nor a stop of it ends the
# timer: the deadline is the child's. Tracking is when a send records the turn (its reconcile, moments after
# its start) or a steer adopts a turn nobody sent this session with: the timeout counts from there, as the
# docs promise for taken-over turns, never from a start this session did not track.
def time_turn(
  host: Spec.Host,
  child: String,
  turn: String,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Void
  return if limits.timeout_ms <= 0 or turn.empty?

  # Registered here, before the task spawns: an end of the turn landing before the task first runs already
  # finds the timer (and signals its channel, ahead of that first run), and ending every timer of a child
  # sees it among `timers`. With no timeout there is no registration at all, so nothing is left to clear.
  key = timer_key(child, turn)
  ended: Channel[Bool] = Channel.new(1)
  return if not saving.timers.put_new(key, ended.address)

  armed_at = Time.monotonic_ms()
  _ = Task.spawn do timer(host, child, turn, ended, armed_at, limits, turns, wakes, names, locks, saving) end
end

# Waits out `turn`'s timeout unless its end comes first. A turn that already has a timer keeps it. A turn that
# this session is owed no wake for is tracked only when a steer adopts it: until then, poll for that record in
# slices, even past the arm deadline, so an adopted turn never loses its timeout silently.
# Past the arm deadline an untracked turn is backstopped by snapshot, at most once a second: a child that
# went away (`KIND_SESSION_NOT_FOUND`) or a turn that ended unseen ends this timer instead of polling
# forever, while any other snapshot error is transient and only delays the next look, so a turn adopted
# afterwards keeps its timeout. The deadline counts from the tracking moment (`tracked_at`, the arm time
# when no record landed). Every wait is sliced (at most 250 ms), so no single receive ever waits out a
# whole, however large, timeout, and adoption is still noticed within one slice between snapshots. Another
# tracked turn does not end this timer: a reconciling send records its accepted turn again for a moment, after the
# watcher moved on to this one.
def timer(
  host: Spec.Host,
  child: String,
  turn: String,
  ended: Channel[Bool],
  armed_at: Int,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Void
  key = timer_key(child, turn)
  arm_due = saturating_after(armed_at, limits.timeout_ms)
  due_at: Optional[Int] = none
  untracked_slices = 3
  while true
    found = turns.get(child).unwrap_or("")
    if found == turn
      if due_at.none?
        at = tracked_at_of(saving, key).unwrap_or(armed_at)
        due_at = some(saturating_after(at, limits.timeout_ms))
      end

      now = Time.monotonic_ms()
      if now >= due_at.unwrap!
        forget_timer(saving, key)
        timed_out(host, child, turn, limits, turns, wakes, names, locks, saving)
        return
      end

      if ended.recv([due_at.unwrap! - now, 250].min.unwrap!).ok?
        forget_timer(saving, key)
        return
      end
    elsif Time.monotonic_ms() < arm_due
      if ended.recv(250).ok?
        forget_timer(saving, key)
        return
      end
    elsif untracked_slices < 3
      untracked_slices = untracked_slices + 1
      if ended.recv(250).ok?
        forget_timer(saving, key)
        return
      end
    else
      untracked_slices = 0
      gone = false
      over = false
      case host.snapshot.call(child)
        error(e) if e.kind == Protocol.KIND_SESSION_NOT_FOUND -> gone = true
        error(_) -> nil
        ok(session) -> over = session.turn_id.unwrap_or("") != turn
      end

      if gone or over
        forget_timer(saving, key)
        return
      end

      if ended.recv(250).ok?
        forget_timer(saving, key)
        return
      end
    end
  end
end

# Records when `turn` of `child` first became the tracked turn, before the caller records it in `turns`, so a
# timer that observes the turn tracked already finds its moment. The first record stands: a follow-up queued
# into the running turn records it again and keeps its deadline. Only a registered timer gets a moment: with
# no timeout, or after the timer already exited, recording one would leave it behind with nothing to clear
# it (and the timer then counts from its arm time, which is when it registered).
def mark_tracked(saving: Saving, child: String, turn: String) -> Void
  key = timer_key(child, turn)
  case saving.timers.get(key)
    ok(_) -> nil
    error(_) -> return
  end

  for table in option_list(saving.tracked_at)
    _ = table.put_new(key, Time.monotonic_ms())
  end
end

def tracked_at_of(saving: Saving, key: String) -> Optional[Int]
  for table in option_list(saving.tracked_at)
    case table.get(key)
      ok(at) -> return some(at)
      error(_) -> nil
    end
  end

  none
end

# Clears every per-turn timer record of `key`: its timers entry and its tracking moment. Only the timer
# itself calls this, on its way out, so no other task's registration for the key can be cleared by it.
def forget_timer(saving: Saving, key: String) -> Void
  saving.timers.delete(key)
  for table in option_list(saving.tracked_at)
    table.delete(key)
  end
end

# `now + ms` at the largest Int, for a positive `ms`: Int addition past the 64-bit range is a runtime error,
# and a configured timeout can be as large as the range allows.
def saturating_after(now: Int, ms: Int) -> Int
  return INT_MAX if now > INT_MAX - ms

  now + ms
end

def timer_key(child: String, turn: String) -> String = "#{child}\n#{turn}"

# Ends the timer of `turn`, or of every turn of `child` when `turn` is empty: its turn ended or is no longer
# owed. A registered timer is signalled (its channel holds the signal ahead of its first run) and removes
# its own entry as it exits; with no registered timer -- no timeout configured, or the timer already
# exited -- nothing is recorded, so no state outlives it. The tracking moment goes with the signal. Ending
# every turn of a child sweeps all of its tracking moments, so none outlives the child.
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

    for table in option_list(saving.tracked_at)
      table.delete(key)
    end
  end

  if turn.empty?
    prefix = timer_key(child, "")
    for table in option_list(saving.tracked_at)
      for key in table.keys().select { |k| k.start_with?(prefix) }
        table.delete(key)
      end
    end
  end
end

# The deadline of `turn`. Whoever of this timer and the watcher claims the owed wake delivers it, so it wakes once: a
# turn still running is stopped (that
# turn only) and wakes with the timeout, and a turn that already ended, whose finish never came, wakes as `ended`.
def timed_out(
  host: Spec.Host,
  child: String,
  turn: String,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Void
  running = case host.snapshot.call(child)
    ok(session) -> some(session.turn_id.unwrap_or(""))
    error(_) -> none
  end

  for now in option_list(running)
    return if not now.empty? and now != turn

    for own in option_list(take_wake(locks, child, turn, turns, wakes, saving))
      reason = "ended"
      if now == turn
        reason = stopped_reason(host, child, turn, limits, turns)
      end

      wake_now(host, own, child, turn, names, saving, reason)
    end
  end
end

# Stops `turn` alone, so a turn that started since is never stopped: the timeout, or `ended` when the turn ended
# first, or the timeout with why the stop failed.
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

# Steers `args` into the child's running turn, decided under the claim lock before the text goes: the turn this
# session owes a wake for, or one it does not track (a job's note or a message started it), which it adopts as a send
# would, with the wake owed, a timer and no cap slot. A turn whose wake this session claimed, or a tracked turn that
# ended for a later one, is ending: refused, with nothing sent. The child queues the text only while it still runs
# that turn; otherwise nothing was sent or owed, `resuming` is kept, and the answer is none.
def steer_async(
  host: Spec.Host,
  own: String,
  args: SendArgs,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  held: Bool,
  resuming: ATS[String, Bool],
) -> Result[Optional[String]]
  id = args.id
  return ok(none) if host.steer.none?

  running = case host.snapshot.call(id)
    ok(session) -> session.turn_id.unwrap_or("")
    error(_) -> ""
  end

  return ok(none) if running.empty?

  case ensure_watch(host, id, limits, turns, wakes, names, locks, saving)
    error(e) ->
      if held
        resuming.delete(id)
      end

      return error(e.message)
    ok(_) -> nil
  end

  claim_lock(locks, id)
  tracked = turns.get(id).unwrap_or("")
  owed = wakes.get(id).ok?
  ending = claimed_turn(saving, id) == running or (owed and not tracked.empty? and tracked != running)
  busy = owed and tracked.empty?
  prior: Optional[String] = none
  if not ending and not busy
    # A tracked turn that owes no wake is stale: the running turn is adopted in its place.
    if not owed
      forget_turn_if(turns, id, tracked)
    end

    prior = claim_wake(id, own, wakes)
    for table in option_list(saving.steered)
      table.put(id, running)
    end
  end

  release_lock(locks, id)
  if ending or busy
    if held
      resuming.delete(id)
    end

    if ending
      return error("subagent #{id}'s turn is ending (its answer is on its way); send again once it wakes this session")
    end

    return error("another send to subagent #{id} is in flight; send again in a moment")
  end

  idle = ->(_id: String, _text: String, _turn: String) { ok(Protocol.MessageAccepted(turn_id: "")) }
  case host.steer.unwrap_or(idle).call(id, args.text, running)
    ok(accepted) if not accepted.turn_id.empty? ->
      # A timeout or stop that claimed the turn's wake meanwhile ends it: the text may never be read.
      if not still_owed(locks, wakes, saving, id, own, accepted.turn_id)
        unmark(locks, saving, id, running)
        if held
          resuming.delete(id)
        end

        return error("subagent #{id}'s turn is ending; the message may not be read")
      end

      want(saving, id, args.deliverable)
      reconciled = reconcile_async(host, id, own, accepted.turn_id, prior, turns, wakes, names, locks, saving)
      if held
        resuming.delete(id)
      end

      try reconciled
      ok(some(id))
    ok(_) ->
      unsteer(locks, wakes, saving, id, running, prior)
      ok(none)
    error(e) ->
      unsteer(locks, wakes, saving, id, running, prior)
      if held
        resuming.delete(id)
      end

      error(e.message)
  end
end

# Whether this session still owes the wake of the child's steered `turn`: no claim took it since the steer decided.
def still_owed(
  locks: ATS[String, Bool],
  wakes: ATS[String, String],
  saving: Saving,
  child: String,
  own: String,
  turn: String,
) -> Bool
  claim_lock(locks, child)
  owed = wakes.get(child).unwrap_or("") == own and claimed_turn(saving, child) != turn
  release_lock(locks, child)
  owed
end

def claimed_turn(saving: Saving, child: String) -> String
  saving.claimed.map { |table| table.get(child).unwrap_or("") }.unwrap_or("")
end

# Takes back a steer that queued nothing: the wake it owed (unless the turn's own finish already claimed it) and its
# steered mark.
def unsteer(
  locks: ATS[String, Bool],
  wakes: ATS[String, String],
  saving: Saving,
  child: String,
  turn: String,
  prior: Optional[String],
) -> Void
  claim_lock(locks, child)
  if wakes.get(child).ok?
    abandon_wake(wakes, child, prior)
  end

  release_lock(locks, child)
  unmark(locks, saving, child, turn)
end

# Drops the child's steered mark while it is still `turn`, under the claim lock.
def unmark(locks: ATS[String, Bool], saving: Saving, child: String, turn: String) -> Void
  claim_lock(locks, child)
  for table in option_list(saving.steered)
    if table.get(child).unwrap_or("") == turn
      table.delete(child)
    end
  end

  release_lock(locks, child)
end

# Sends `args`, starting a turn of the idle child: the child's id once its turn is tracked.
def send_async(
  host: Spec.Host,
  own: String,
  args: SendArgs,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  held: Bool,
  resuming: ATS[String, Bool],
) -> Result[String]
  id = args.id
  # The wake is owed before the send runs.
  prior = claim_wake(id, own, wakes)
  case ensure_watch(host, id, limits, turns, wakes, names, locks, saving)
    error(e) ->
      if held
        resuming.delete(id)
      end

      abandon_wake(wakes, id, prior)

      return error(e.message)
    ok(_) -> nil
  end

  # Wanted before the send runs: the turn can finish, and wake, before the send answers.
  wanted = saving.wanted.get(id).ok?
  want(saving, id, args.deliverable)
  sent = send_turn(host.send, id, args.text)
  if sent.unwrap_or("").empty? and not wanted
    saving.wanted.delete(id)
  end

  case sent
    error(e) ->
      if held
        resuming.delete(id)
      end

      abandon_wake(wakes, id, prior)

      error(e.message)
    ok(accepted) if accepted.empty? ->
      if held
        resuming.delete(id)
      end

      abandon_wake(wakes, id, prior)
      error("subagent #{id} took the message into no turn; send it again")
    ok(accepted) ->
      reconciled = reconcile_async(host, id, own, accepted, prior, turns, wakes, names, locks, saving)
      if held
        resuming.delete(id)
      end

      case reconciled
        ok(_) -> ok(id)
        error(e) -> error(e.message)
      end
  end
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
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
  env: Fn[String, Result[String]],
) -> Void
  cleanup_one(host, child, turns, wakes, names, saving)
  for branch in option_list(place.branch)
    Worktree.release(place.root, branch, env)
  end
end

# The one watcher of a child: later watches of the same names keep this first handler by the `Watch` contract,
# so every call registers through it. It wakes the parent when the turn owes it a wake. The handler reads who to wake
# from the tables, never from what the registering call captured. A turn id it does not expect is stale and dropped,
# so no duplicate or misdirected wake ever runs.
def ensure_watch(
  host: Spec.Host,
  child: String,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Result[Void]
  host.watch.call(
    child,
    ["turn_finished", "turn_started"],
    ->(seen: Spec.Seen) { dispatch(host, child, limits, turns, wakes, names, locks, saving, seen) },
  )
end

def dispatch(
  host: Spec.Host,
  child: String,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  seen: Spec.Seen,
) -> Void
  turn = turn_of(seen)
  reason = reason_of(seen)
  # A started turn arms its timeout here, in the watcher task: a timer armed by the sending turn would die
  # with it when that turn is stopped or cancelled, and the deadline must outlive the parent turn.
  if seen.name == "turn_started"
    track_started(child, turn, turns, wakes, locks)
    time_turn(host, child, turn, limits, turns, wakes, names, locks, saving)
    return
  end

  case turns.get(child)
    ok(expected) if turn != "" and turn != expected ->
      end_timer(saving, child, turn)
      return
    ok(_) -> nil
    # No expected turn: neither its start nor a send recorded it. Nothing is delivered: an owed wake stays owed for its
    # send to reconcile, so a late or duplicate turn can neither wake nor hide the live turn. The turn is over
    # either way, so its timer goes too, tracked or never tracked.
    error(_) ->
      end_timer(saving, child, turn)
      return
  end

  # The turn's wake: of this arm and the reconciling send racing the same finish, exactly one claims the still-owed
  # wake and delivers it, so a second event for the turn finds nothing and never wakes twice. Only the delivered
  # turn's entry goes, so a newer turn stays tracked. The wake itself runs past the claim, never under the lock.
  case wakes.get(child)
    ok(_) ->
      return if moved_on(host, child, limits, turn, turns, wakes, names, locks, saving)

      for own in option_list(take_wake(locks, child, turn, turns, wakes, saving))
        end_timer(saving, child, turn)
        wake_now(host, own, child, turn, names, saving, reason)
      end

    error(_) ->
      # A turn nobody is owed a wake for: stale or idle, never a wake. Its entry goes so the cap never counts a
      # turn nobody owns, with a deliverable nobody will collect.
      turns.delete(child)
      saving.wanted.delete(child)
      end_timer(saving, child, "")
  end
end

# Records a started turn that this session owes a wake for and no send has recorded yet. A stop of the parent can
# cancel the sending call before it reconciles: the turn still has its timeout, and its answer still wakes the parent.
def track_started(
  child: String,
  turn: String,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  locks: ATS[String, Bool],
) -> Void
  return if turn.empty?

  claim_lock(locks, child)
  if wakes.get(child).ok?
    _ = turns.put_new(child, turn)
  end

  release_lock(locks, child)
end

# Whether the child already runs a turn after `turn`, which a message that landed as `turn` ended started (a steer
# whose turn read no more messages): the owed wake moves to that turn, with a timer of its own, so its answer wakes
# once and the cap counts it. Only when this session steered into `turn` (a later turn that a job's note or a wake
# started takes nothing), and only while `turn` is still the expected one, under the claim lock. The steer's own
# message is not followed: when `turn` read it and something else started the next turn, that turn still takes the
# wake.
def moved_on(
  host: Spec.Host,
  child: String,
  limits: Limits,
  turn: String,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
) -> Bool
  later = case host.snapshot.call(child)
    ok(session) -> session.turn_id.unwrap_or(turn)
    error(_) -> turn
  end

  return false if later == turn

  steered = saving.steered.map { |table| table.get(child).unwrap_or("") }.unwrap_or("")
  return false if steered != turn

  claim_lock(locks, child)
  moved = turns.get(child).unwrap_or("") == turn and wakes.get(child).ok?
  if moved
    mark_tracked(saving, child, later)
    turns.put(child, later)
    for table in option_list(saving.steered)
      if table.get(child).unwrap_or("") == turn
        table.delete(child)
      end
    end
  end

  release_lock(locks, child)
  return false if not moved

  end_timer(saving, child, turn)
  time_turn(host, child, later, limits, turns, wakes, names, locks, saving)
  true
end

# The wake of an answer: the answer the child's snapshot holds now, under its headed line; a child gone since is no
# wake. The wake names the child (`child:ID`), so the disconnect rule knows a subagent's answer. A send that
# reconciles an already-ended turn wakes with `ended` for the reason the deferred finish carried. The deliverable
# flag is consumed up front: `take_wake` claimed this turn, so no newer flag for this child can exist at this point.
def wake_now(
  host: Spec.Host,
  own: String,
  child: String,
  turn: String,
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

    text = ([head(display, session.provider, session.model, reason)] + unfinished(session, turn) + [body]).join("\n")
    # The answer names its child's id for `agent_send` and `agent_delete`, since two children of one profile share
    # a head; a retained child's id also stays for `agent_list` after a restart.
    kept: List[String] = host.retained.call().unwrap_or([])
    tag = "subagent"
    if kept.include?(child)
      tag = "retained as"
    end

    text = "#{text}\n[#{tag} #{child}]"

    _ = answer_with(host, own, child, turn, text)
  end
end

# What the wake of `turn` says before the child's last text when that turn did not end as asked, since the text alone
# reads as progress of a child that still works: why it ended, and that nothing more comes by itself. The history
# decides: the reason of a wake is only `ended` when the turn was over before its send returned.
def unfinished(session: Protocol.Session, turn: String) -> List[String]
  for message in session.history.reverse
    for stop in option_list(message.stop)
      return [] if stop.turn_id != turn

      why = message.failure.map { |f| " (#{f.kind}: #{shortened(f.message)})" }.unwrap_or("")
      now = "The subagent is idle and sends nothing more by itself: use agent_send, or give the task to another."
      if session.turn_id.some?
        now = "The subagent runs a later turn now."
      end

      return ["The turn ended before the task was done#{why}. #{now} Its last text, not a final report:"]
    end
  end

  []
end

def shortened(why: String) -> String
  return why if why.length <= MAX_WHY_CHARS

  "#{why.slice(0, MAX_WHY_CHARS)}…"
end

# The parent's wake with a child's answer, through the most specific door the handle has.
def answer_with(
  host: Spec.Host,
  own: String,
  child: String,
  turn: String,
  text: String,
) -> Result[Protocol.MessageAccepted]
  for answer in option_list(host.answer)
    return answer.call(own, child, turn, text)
  end

  case host.wake
    some(wake) -> wake.call(own, text, "child:#{child}")
    none -> host.send.call(own, text)
  end
end

def cleanup_one(
  host: Spec.Host,
  child: String,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
) -> Void
  forget(turns, wakes, saving, child)
  names.delete(child)
  _ = host.delete.call(child)
end

def cleanup_started(
  host: Spec.Host,
  started: List[String],
  turns: ATS[String, String],
  wakes: ATS[String, String],
  names: ATS[String, String],
  saving: Saving,
) -> Void
  for child in started
    cleanup_one(host, child, turns, wakes, names, saving)
  end
end

def forget(turns: ATS[String, String], wakes: ATS[String, String], saving: Saving, child: String) -> Void
  turns.delete(child)
  wakes.delete(child)
  saving.wanted.delete(child)
  for steered in option_list(saving.steered)
    steered.delete(child)
  end

  for claimed in option_list(saving.claimed)
    claimed.delete(child)
  end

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

# The cap slot of a follow-up that starts a turn on an open child that is not retained, as a resume takes one: the
# caller found the child idle (a steer into a running turn needs none), and a child that is not this session's fails
# at the send. `true` when the slot is held in `resuming`, which the send gives back once its turn is tracked.
def claim_followup_slot(
  host: Spec.Host,
  id: String,
  limits: Limits,
  turns: ATS[String, String],
  wakes: ATS[String, String],
  locks: ATS[String, Bool],
  saving: Saving,
  resuming: ATS[String, Bool],
) -> Result[Bool]
  return ok(false) if limits.max == 0
  if not resuming.put_new(id, false)
    return error("subagent #{id} is starting a turn; wait for its answer or stop it with agent_stop")
  end

  try claim_resume_slot(host, id, limits, turns, wakes, locks, saving, resuming)
  ok(true)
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

def release_slots(resuming: ATS[String, Bool], slots: List[String]) -> Void
  for slot in slots
    resuming.delete(slot)
  end
end

# Inspect `turns` outside `CAP_LOCK`: a child whose turn has ended since (`agent_stop` stopped it, or its answer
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

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end
