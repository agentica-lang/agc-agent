## The sessions of the server: a registry actor that lists the session files and creates, finds, loads and deletes
## sessions, and the calls on one session by its id (`actor.agc` is the session itself).
##
## The sessions live in `sessions/` of the data folder (0700), one file each (`Store`). At start the registry reads only
## the first line of each file, for the list; a session is loaded from its file on its first request, in a task of its
## own, so a big file never holds up the requests of other sessions.

import Actor from "std/actor"
import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Agent from "../agent/agent"
import Approval from "../approval/approval"
import Catalog from "../providers/catalog"
import Images from "../providers/images"
import Config from "../config/config"
import Agents from "../ext/agents"
import Commands from "../ext/commands"
import Profiles from "../config/profiles"
import Skills from "../ext/skills"
import Logins from "../providers/logins"
import Providers from "../providers/providers"
import Extensions from "../config/registry"
import Jobs from "../tools/jobs"
import Sandbox from "../tools/sandbox"
import Spec from "../tools/spec"
import Tools from "../tools/tools"
import Worktree from "../tools/worktree"
import SessionActor from "actor"
import Folder from "folder"
import Prompt from "prompt"
import Store from "store"
import Logger from "std/logger"

SESSIONS_DIR = "sessions"
## What the message of a refused session folder starts with: the writes of another API tell it from other refusals.
CWD_ERROR = "cwd: "
CALL_MS = 5000
## A request for a session that is not loaded yet waits for its load.
LOAD_MS = 60_000
## A session whose file names a model API this server does not have; its 503 says so.
KIND_UNKNOWN_API = "core.unknown_api"
## The requests that may wait for one load; past them a request answers 503.
MAX_WAITING = 64
## The first line the offset footer of a `job` reply starts with (see `without_footer`).
JOB_FOOTER = "[output offset: "
## The start of the source of a wake with the note of a job, before its id.
JOB_SOURCE = "job:"
## How long a stop of a job waits for its process group to end.
KILL_WAIT_MS = 3000

## The registry, which owns the sessions.
struct Sessions
  media_index: ATS[String, Bool]
  registry: Actor.Ref[Registry, Msg]
  options: Config.Options
  dir: String
  ## One token: a reload holds it, so two reloads do not run at once.
  reloading: Channel[Bool]
  ## How long a reload waits for the one that runs.
  reload_wait_ms: Int
  ## Closing it ends the disconnect sweep task (`start`); none when the rule is disabled.
  sweep_stop: Optional[Channel[Bool]] = none
  ## The disconnect sweep task, joined at `stop` so no sweep outlives the registry.
  sweep_task: Optional[Task[Void]] = none
end

## A loaded top-level session with its loaded children, for the disconnect sweep: the sweep prunes each session's
## presence and stops a past-the-grace one's children, all outside the registry actor, so a slow session never holds
## it.
struct Unattended
  parent: Address[SessionActor.Msg]
  children: List[LoadedChild]
end

## A loaded child: its id, which the parent's exemptions name, and its actor.
struct LoadedChild
  id: String
  address: Address[SessionActor.Msg]
end

## How many sessions the server has, how many of them work now (a turn or a shell command; only a loaded session can),
## and how many of those wait for something else than the user (an approval, a question).
struct Activity
  sessions: Int
  running: Int
  busy: Int
end

## What waits for the user in a loaded session of its own, with the session's folder: the approvals, a child's included,
## and the questions.
struct Waiting
  session: String
  folder: String
  requests: List[Protocol.ApprovalRequested]
  questions: List[Protocol.QuestionAsked]
end

## One skill discovered in a folder, as a compat listener reads it without importing `ext`: its name, description,
## the path of its SKILL.md (the built-in skill's folder, which has no file), its body (for the built-in one,
## the index of its pages) and whether the model may load it.
struct SkillListing
  name: String
  description: String
  path: String
  content: String
  autoinvoke: Bool
end

## What the branch records say of its compactions: how many there were, how many of the first user turns a
## reader that only wants the context after the last one leaves out (the turn that was running then counts
## as kept, with the messages after the fold), and what the counted model calls after the last compaction add
## up to in input and cache tokens and cache misses (every call after the first whose cache read is under
## half its prompt) — all read in the one pass over the records.
struct ContextFacts
  count: Int
  drop_turns: Int = 0
  usage_input: Int = 0
  usage_cache_read: Int = 0
  usage_cache_write: Int = 0
  usage_misses: Int = 0
end

## One background job with the session it belongs to and that session's folder, with the times the jobs port
## keeps (`ended_ms` when it ended, `lost_ms` when a restart found it running).
struct JobEntry
  session: String
  folder: String
  id: String
  command: String
  state: String
  status: String
  started_ms: Int
  ended_ms: Optional[Int] = none
  lost_ms: Optional[Int] = none
end

## The folder of the session files.
def folder(options: Config.Options) -> String = "#{options.data_dir}/#{SESSIONS_DIR}"

## Starts the registry, which lists the session files of `options` in `store` (on disk when none), and the holder of
## the providers.
def start(given: Config.Options, store: Optional[Store.Port] = none) -> Sessions
  observers = given.observers + given.registry.map { |served| Extensions.observe(served.registry) }.unwrap_or([])
  jobs_dir = "#{folder(given)}/jobs"
  changed = ->(session: String, root: String, job: Spec.JobInfo) {
    Extensions.publish(observers, job_seen(session, root, job))
  }

  jobs_ref = Jobs.start(jobs_dir, Jobs.GRACE_MS, given.job_told, some(changed))
  jobs = Jobs.handle(jobs_ref, jobs_dir)
  options = given.with(
    logins: some(Logins.start(given.providers, given.login)),
    observers: observers,
    jobs: some(jobs),
  )

  warn_profiles(options)
  port = store.unwrap_or(Store.disk())
  init = -> {
    inbox: Channel[Msg] = Actor.inbox()
    Registry(options: options, store: port, sessions: load_sessions(options, port), address: inbox.address)
  }

  registry = Actor.start(Actor.Behaviour(init: init, handle: &handle, terminate: some(&terminate)))
  # The jobs' startup replay tells the sessions that ended a job unnotified, through this registry.
  Jobs.attach(jobs_ref) do |session, id, text|
    address = try find_owner(registry.address, some(jobs), session, id)
    woke = SessionActor.wake(address, text, "#{JOB_SOURCE}#{id}")
    case woke
      ok(_) -> ok()
      error(e) -> error(e.message, kind: e.kind)
    end
  end

  gate: Channel[Bool] = Channel.new(1)
  _ = gate.send(true, 0)
  # The disconnect sweep: a task of the registry start asks for the sessions with loaded children every tick (a
  # fraction of the grace), checks and stops them outside the registry actor, and closing `sweep_stop` ends it
  # with the registry. No task when the rule is disabled (grace 0).
  sweep_stop: Optional[Channel[Bool]] = none
  sweep_task: Optional[Task[Void]] = none
  if options.disconnect_grace_ms > 0
    stop_sweep: Channel[Bool] = Channel.new(1)
    tick = [[options.disconnect_grace_ms / 4, 25].max.unwrap!, 1000].min.unwrap!
    sweep_task = some(Task.spawn(-> { sweep(registry.address, stop_sweep, tick) }))
    sweep_stop = some(stop_sweep)
  end

  media_index: ATS[String, Bool] = ATS.new()
  Sessions(
    media_index: media_index,
    registry: registry,
    options: options,
    dir: folder(options),
    reloading: gate,
    reload_wait_ms: options.reload_wait_ms,
    sweep_stop: sweep_stop,
    sweep_task: sweep_task,
  )
end

# Sweeps every `tick_ms` until `stop` closes `stopping`, or the registry no longer answers. The registry only names
# the sessions; the checks and stops run here, one after another, so neither the registry actor nor a passing tick
# waits on them, and a close ends the sweep between two groups.
def sweep(at: Address[Msg], stopping: Channel[Bool], tick_ms: Int) -> Void
  while true
    _ = stopping.recv(tick_ms)
    return if stopping.closed?

    replied: Result[List[Unattended]] = Actor.call(at, CALL_MS) do |reply| Msg.Unattended(reply) end
    case replied
      ok(groups) ->
        for group in groups
          return if stopping.closed?

          stop_unattended(group, stopping)
        end

      error(_) -> return
    end
  end
end

# Prunes the group's session presence, which is how the grace learns when its last client left, and stops its
# children while it stays past the disconnect grace, but for those that detached work started. The parent is asked
# again before each stop, so a client that reconnects between two stops ends the group at once; one that reconnects
# between that answer and the stop still loses that child's turn. An idle child is left alone, and a close of
# `stopping` ends the group between two children.
def stop_unattended(group: Unattended, stopping: Channel[Bool]) -> Void
  return if not SessionActor.beyond_grace(group.parent)

  for child in group.children
    return if stopping.closed?
    next if not running?(child.address)

    if SessionActor.beyond_grace(group.parent, some(child.id))
      _ = SessionActor.stop(child.address, none)
    end
  end
end

# Whether the session runs a turn or a shell command now; a session that does not answer is taken as idle.
def running?(address: Address[SessionActor.Msg]) -> Bool
  case SessionActor.load(address)
    ok(load) -> load.running
    error(_) -> false
  end
end

## Stops the registry and the sessions it runs.
def stop(sessions: Sessions) -> Void
  for stopping in option_list(sessions.sweep_stop)
    stopping.close
  end

  _ = Actor.stop(sessions.registry, CALL_MS)
  for task in option_list(sessions.sweep_task)
    Task.await(task)
  end

  Extensions.stop_observers(sessions.options.observers)
  for holder in option_list(sessions.options.logins)
    Logins.stop(holder)
  end
end

## The providers a session may use, each with the models of the config file, then the server's model for its own
## provider, then those of the catalog that call tools.
def providers(sessions: Sessions) -> Protocol.ProviderList
  options = Config.listed(sessions.options)
  infos = options.providers.keys.sort.map do |name| provider_info(options, name) end

  Protocol.ProviderList(provider: Config.now(sessions.options).provider, providers: infos)
end

## An id that `make` gives and `taken` does not hold in any case (a client's id is its own, and two ids that differ
## only in case are one file on some systems); `make` takes the number of the sessions, and one more for each id it
## gave that was taken.
def unused_id(taken: List[String], make: Fn[Int, String]) -> String
  folded = taken.map { |id| id.downcase }
  count = taken.size
  id = make.call(count)
  while folded.include?(id.downcase)
    count = count + 1
    id = make.call(count)
  end

  id
end

## A new session: its id. A request that names the id of a session that exists finds it, and changes nothing but
## answers `session.exists` when the request names another profile than the session has or the id is a child's.
def create(sessions: Sessions, request: Protocol.NewSession) -> Result[Made]
  created_at(sessions.registry.address, sessions.options, request, none, false)
end

## The slash commands of a session: the user's and a trusted project's, and those that do not load.
def commands(sessions: Sessions, id: String) -> Result[Protocol.CommandList]
  place = place_of(Config.now(sessions.options), (try snapshot(sessions, id)).cwd)
  loaded = Commands.load(Commands.user_folder(sessions.options.env), place.root, place.trusted)
  skills = Skills.discover(
    place.root,
    place.home,
    place.trusted,
    place.docs,
    place.skill_user,
    place.skill_project,
  ).skills.map { |s| s.name }

  notes = loaded.warnings + Commands.clashes(loaded, skills)
  listed = loaded.commands.map do |c|
    warnings = notes.select { |n| n.name == c.name }.map { |n| n.text }
    Protocol.CommandInfo(name: c.name, source: c.source, description: c.description, warnings: warnings)
  end

  broken = loaded.broken.keys.map { |name|
    Protocol.CommandInfo(name: name, source: "", warnings: [loaded.broken[name]])
  }

  ok(Protocol.CommandList(commands: (listed + broken).sort_by { |c| c.name }))
end

## The skills discovered in `root`, with the same place a session there declares (its home, its trust and its
## configured skill paths), as listings for a compat listener: the bodies are the SKILL.md bodies, read now.
def skills_of(sessions: Sessions, root: String) -> List[SkillListing]
  place = place_of(Config.now(sessions.options), root)
  found = Skills.discover(place.root, place.home, place.trusted, place.docs, place.skill_user, place.skill_project)
  found.skills.map do |skill|
    path = skill.location
    if path.empty?
      path = skill.dir
    end

    SkillListing(
      name: skill.name,
      description: skill.description,
      path: path,
      content: Skills.body_of(skill),
      autoinvoke: skill.for_model,
    )
  end
end

## The slash commands a session in `root` may run, as listings for a compat listener: the user's and a trusted
## project's that load, by name. The broken ones are left out (they have no prompt to offer), as are the
## warnings `commands` reports about clashes.
def commands_of(sessions: Sessions, root: String) -> List[Protocol.CommandInfo]
  place = place_of(Config.now(sessions.options), root)
  loaded = Commands.load(Commands.user_folder(sessions.options.env), place.root, place.trusted)
  listed = loaded.commands.map do |command|
    Protocol.CommandInfo(name: command.name, source: command.source, description: command.description)
  end

  listed.sort_by { |command| command.name }
end

## The profiles a session may take: the built-in ones, the user's and a trusted project's, and those that do not load.
def profiles(sessions: Sessions, id: String) -> Result[Protocol.ProfileList]
  loaded = profiles_of(sessions.options, (try snapshot(sessions, id)).cwd)
  shown = loaded.profiles.map do |p|
    warnings = Profiles.warnings_of(loaded, p, Profiles.known_tools())
    Protocol.Profile(name: p.name, source: p.source, description: p.description, warnings: warnings)
  end

  broken = loaded.broken.keys.map { |name| Protocol.Profile(name: name, source: "", warnings: [loaded.broken[name]]) }
  ok(Protocol.ProfileList(profiles: (shown + broken).sort_by { |p| p.name }))
end

## The innermost session folder that contains an absolute path, without loading or listing session files.
def containing_folder(sessions: Sessions, path: String, real: String) -> Result[String]
  roots = (try entries(sessions)).map { |entry| entry.summary.cwd }.uniq
  root = try roots.sort_by { |dir| -dir.length }.find { |dir| Sandbox.inside?(dir, path) }
  return error("outside session") if not Sandbox.inside?(try Path.real(root), real)

  ok(root)
end

def by_id(summaries: List[Protocol.SessionSummary]) -> Map[String, Protocol.SessionSummary]
  index: Map[String, Protocol.SessionSummary] = {}
  for summary in summaries
    index = index.put(summary.id, summary)
  end

  index
end

def summaries_by_id(sessions: Sessions) -> Result[Map[String, Protocol.SessionSummary]]
  all = try entries(sessions)
  ok(by_id(all.map { |item| item.summary }))
end

def root_folder(index: Map[String, Protocol.SessionSummary], parent: Optional[String], cwd: String) -> String
  current = parent
  remaining = index.size
  while current.some? and remaining > 0
    case index.get(current.unwrap!)
      none -> return cwd
      some(found) ->
        return found.cwd if found.parent.none?

        current = found.parent
        remaining = remaining - 1
    end
  end

  cwd
end

## The folder of the session `id`, from the registry: the session is not loaded for it.
def folder_of(sessions: Sessions, id: String) -> Result[String]
  found = (try entries(sessions)).select { |entry| entry.summary.id == id }
  return error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND) if found.empty?

  ok(found[0].summary.cwd)
end

## The MCP servers of the user and the project servers of the folder `root` (none when it is empty), with their states.
def mcp(sessions: Sessions, root: String) -> Result[Protocol.McpStatus]
  for control in option_list(sessions.options.mcp)
    return ok(Protocol.McpStatus(servers: try control.status.call(root)))
  end

  ok(Protocol.McpStatus(servers: []))
end

## The last `count` lines of the log of the MCP server `name` (the user's, else of the folder `root`).
def mcp_log(sessions: Sessions, root: String, name: String, count: Int) -> Result[Protocol.McpLog]
  for control in option_list(sessions.options.mcp)
    return ok(Protocol.McpLog(lines: try control.log.call(root, name, count)))
  end

  error("no MCP server named #{name}", kind: Protocol.KIND_MCP_NOT_FOUND)
end

## Starts the MCP server `name` again, among those of the user or of the folder `root`.
def mcp_reconnect(sessions: Sessions, root: String, name: String) -> Result[Protocol.McpServer]
  for control in option_list(sessions.options.mcp)
    return control.reconnect.call(root, name)
  end

  error("no MCP server named #{name}", kind: Protocol.KIND_MCP_NOT_FOUND)
end

## The sessions, the last changed first, by default without child sessions.
def list(sessions: Sessions, children: Bool = false) -> Result[List[Protocol.SessionSummary]]
  registry = sessions.registry.address
  all = try entries(sessions)
  read = all.select { |entry| children or entry.header.parent.none? }.map { |entry| cached(entry) }
  _ = Actor.cast(registry, Msg.Listed(read), CALL_MS)
  ok(read.map { |found| summary_now(found) }.sort_by { |s| -s.updated_s })
end

def activity(sessions: Sessions) -> Result[Activity]
  all = try entries(sessions)
  running = 0
  busy = 0
  for session in loaded(all)
    case SessionActor.load(session)
      ok(load) if load.running ->
        running = running + 1
        if not load.asking
          busy = busy + 1
        end

      _ -> nil
    end
  end

  ok(Activity(sessions: all.size, running: running, busy: busy))
end

## The ids of the loaded sessions whose turn or shell command runs now: the same loaded-only scan as
## `activity`, because a running turn implies its actor is loaded, and no session is loaded for this.
def running_ids(sessions: Sessions) -> Result[List[String]]
  all = try entries(sessions)
  ids: List[String] = []
  for entry in all
    for session in option_list(entry.session)
      case SessionActor.load(session.address)
        ok(load) if load.running -> ids = ids.push(entry.summary.id)
        _ -> nil
      end
    end
  end

  ok(ids)
end

## Stops the running turn or shell command of every session: how many ran.
def cancel_turns(sessions: Sessions) -> Result[Int]
  stopped = 0
  for session in loaded(try entries(sessions))
    if SessionActor.stop(session, none) == ok(true)
      stopped = stopped + 1
    end
  end

  ok(stopped)
end

## Reads the config file, the MCP servers, the skills and the project instructions again. The sessions that run read
## their system prompt and approval again for their next turn (a turn that runs keeps what it started with), the others
## when they load. A config file that does not read stays as it was, said in the answer. One reload runs at a time.
def reload(sessions: Sessions) -> Result[Protocol.Reloaded]
  token = sessions.reloading.recv(sessions.reload_wait_ms)
  return error("another reload is running", kind: Protocol.KIND_RELOAD_BUSY) if not token.ok?

  done = reloaded(sessions)
  _ = sessions.reloading.send(true, 0)
  done
end

## Deletes a session and its file, refused while a turn runs.
def delete(sessions: Sessions, id: String) -> Result[Void]
  deleted: Result[Result[Void]] = Actor.call(sessions.registry.address, CALL_MS) do |reply| Msg.Delete(id, reply) end
  inner = try deleted
  inner
end

## Whether a call always asks, whatever the session was told before (a change under `.git/` or `.finn/`): an answer
## that allows it for the session allows nothing.
def always_asks?(tool: String, target: String) -> Bool = Approval.protected?(tool, target)

def snapshot(sessions: Sessions, id: String) -> Result[Protocol.Session]
  own = try SessionActor.snapshot(try find(sessions, id))
  for message in own.history
    for image in message.images
      for digest in option_list(image.digest)
        ATS.put(sessions.media_index, "#{digest}:#{id}", true)
      end
    end
  end

  ok(own.with(pending_approvals: own.pending_approvals + children_pending(sessions, id)))
end

## When a session's file last changed, child sessions included; 0 when there is no such session. The stored
## summary never carries the time, so it is the listing's, as `list` shows it.
def updated_s(sessions: Sessions, id: String) -> Int
  case entries(sessions)
    ok(all) ->
      for entry in all
        return summary_now(cached(entry)).updated_s if entry.summary.id == id
      end

      0

    error(_) -> 0
  end
end

## When a session began, from its file header; 0 when there is no such session.
def created_ms(sessions: Sessions, id: String) -> Int
  case entries(sessions)
    ok(all) ->
      for entry in all
        return entry.header.created_ms if entry.summary.id == id
      end

      0

    error(_) -> 0
  end
end

## The approvals and questions that wait now, by session of its own: they only wait in a loaded session.
def waiting(sessions: Sessions) -> Result[List[Waiting]]
  found: List[Waiting] = []
  for entry in try entries(sessions)
    next if entry.header.parent.some? or entry.session.none?

    case snapshot(sessions, entry.summary.id)
      ok(seen) if not (seen.pending_approvals.empty? and seen.pending_questions.empty?) ->
        found = found.push(
          Waiting(
            session: entry.summary.id,
            folder: entry.summary.cwd,
            requests: seen.pending_approvals,
            questions: seen.pending_questions,
          ),
        )

      _ -> nil
    end
  end

  ok(found)
end

## The pending approvals of the loaded children of `id`, each stamped with its owner, so a client that attaches
## while a child asks recovers it from the snapshot with its provenance (the replay shows the same events).
def children_pending(sessions: Sessions, id: String) -> List[Protocol.ApprovalRequested]
  all: List[Entry] = entries(sessions).unwrap_or([])
  pending: List[Protocol.ApprovalRequested] = []
  for child in children(all, id)
    for session in option_list(child.session)
      case SessionActor.snapshot(session.address)
        ok(seen) ->
          for request in seen.pending_approvals
            pending = pending.push(request.with(session: some(child.summary.id)))
          end

        error(_) -> nil
      end
    end
  end

  pending
end

## The events of a session from after `last` (from its last event when none).
def subscribe(sessions: Sessions, id: String, last: Optional[Int]) -> Result[Channel[Bytes]]
  SessionActor.subscribe(try find(sessions, id), last)
end

## Starts a turn or queues the message into the running one; `detached` marks it as detached work (`detach`).
def send(
  sessions: Sessions,
  id: String,
  text: String,
  detached: Bool = false,
  message_id: Optional[String] = none,
  images: List[Protocol.ImageInput] = [],
) -> Result[Protocol.MessageAccepted]
  for given in option_list(message_id)
    return error("not a message id: #{given}", kind: Protocol.KIND_INVALID) if not Protocol.valid_message_id?(given)
  end

  options = Config.applied(sessions.options)
  attached = try Images.read(options.image_limits.unwrap_or(Images.Limits()), images)

  sent = try SessionActor.send(try find(sessions, id), text, detached, message_id, attached)
  for image in attached
    for given in option_list(Images.digest(image.part))
      ATS.put(sessions.media_index, "#{given}:#{id}", true)
    end
  end

  ok(sent)
end

## Index only the owner, not a second copy of the bytes. Reading a session rebuilds its index after restart.
def media(sessions: Sessions, digest: String) -> Result[LLM.ImagePart]
  for entry in try entries(sessions)
    key = "#{digest}:#{entry.summary.id}"
    next if ATS.get(sessions.media_index, key) != ok(true)

    case Store.user_image(entry.file, digest)
      ok(image) -> return ok(image)
      # The branch was rewritten under the index: evict the stale key so later requests 404 at once.
      error(_) -> ATS.delete(sessions.media_index, key)
    end
  end

  error("image not found")
end

def update(sessions: Sessions, id: String, change: Protocol.UpdateSession) -> Result[Void]
  SessionActor.update(try find(sessions, id), change)
end

## Folds the history now; a fold that happens logs in the session, this logs the attempts that fold nothing
## (the history is short, the session is busy, the summary failed), which would otherwise leave no trace.
def compact(sessions: Sessions, id: String) -> Result[Bool]
  found = find(sessions, id)
  result = case found
    ok(address) -> SessionActor.compact_now(address)
    error(e) -> error(e.message, kind: e.kind, cause: e)
  end

  if result == ok(false)
    Logger.info("compact of session #{id}: nothing to fold")
  end

  case result
    error(e) -> Logger.info("compact of session #{id} refused: #{e.message}")
    ok(_) -> nil
  end

  result
end

## Stops the running turn or shell command of a session; with `turn_id`, only that turn while it runs. A
## background child's turn has its own lifecycle and keeps running: it ends by finishing, by `agent_stop`, by
## `agent_delete` or its session going away, or by its timeout, never because this session's turn stopped; it
## stays open either way, and its wake arrives as its own message when it ends.
def stop_turn(sessions: Sessions, id: String, turn_id: Optional[String]) -> Result[Bool]
  SessionActor.stop(try find(sessions, id), turn_id)
end

## The jobs actor keeps older running jobs even when they fall outside the tool's recent list.
def list_jobs(sessions: Sessions, id: String) -> Result[Protocol.JobList]
  port = try jobs_of(sessions, id)
  listed = try port.list.call(id)
  jobs = (listed.older_running + listed.infos).map do |job|
    command = job.command
    if command.length > Jobs.COMMAND_MAX
      command = "#{command.slice(0, Jobs.COMMAND_MAX)}…"
    end

    Protocol.JobSummary(id: job.id, command: command, state: job.state, status: job.status)
  end

  ok(Protocol.JobList(jobs: jobs, total: listed.total))
end

## The background jobs of one session (`id` as Finn knows it) or of every session in the registry (none), with
## their times, for a compat listener. With `descendants`, the children of that session and theirs are included
## too. A session the registry does not know is the not-found error of `folder_of`.
def session_jobs(sessions: Sessions, id: Optional[String], descendants: Bool) -> Result[List[JobEntry]]
  all = try entries(sessions)
  targets: List[Entry] = []
  for given in option_list(id)
    found = all.select { |entry| entry.summary.id == given }
    return error("no session #{given}", kind: Protocol.KIND_SESSION_NOT_FOUND) if found.empty?

    targets = found
    if descendants
      seen = [given]
      frontier = [given]
      while not frontier.empty?
        next_frontier: List[String] = []
        for parent in frontier
          for child in children(all, parent)
            if not seen.include?(child.summary.id)
              seen = seen.push(child.summary.id)
              next_frontier = next_frontier.push(child.summary.id)
              targets = targets.push(child)
            end
          end
        end

        frontier = next_frontier
      end
    end
  end

  if id.none?
    targets = all
  end

  # The port comes from the options, with the entries already known: no folder is re-resolved per session.
  # A listing's `all` (when the port fills it) enumerates every job once; the port's recent window
  # (`older_running` + `infos`, at most `LIST_MAX` recent) is only the fallback for a port that leaves it out.
  return error("background jobs unavailable") if id.some? and sessions.options.jobs.none?

  out: List[JobEntry] = []
  for entry in targets
    for port in option_list(sessions.options.jobs)
      # Enumerating sessions (all of them, or descendants) skips one whose port fails; asking for one
      # session alone propagates its failure.
      listed: Optional[Spec.JobListing] = none
      case port.list.call(entry.summary.id)
        ok(found) -> listed = some(found)
        error(e) -> return error(e.message, kind: e.kind) if id.some? and not descendants
      end

      for jobs in option_list(listed)
        every = jobs.all
        if every.empty?
          every = jobs.older_running + jobs.infos
        end

        for job in every
          out = out.push(job_entry(entry.summary.id, entry.summary.cwd, job))
        end
      end
    end
  end

  ok(out)
end

## The window that the config sets for `model` on `provider`.
def set_window(sessions: Sessions, provider: String, model: String) -> Optional[Int]
  for limits in option_list(sessions.options.model_limits.get("#{provider}/#{model}"))
    return some(limits.context_window) if limits.context_window > 0
  end

  none
end

## The window the catalog gives `model` on the provider `provider` (as Finn names it), after the short wait a
## turn takes for a catalog that still loads: none when the server has no catalog, the provider is not offered
## or the catalog does not know the model (or its window).
def model_window(sessions: Sessions, provider: String, model: String) -> Optional[Int]
  # The providers of the login holder ride in the applied options, as everywhere a session is read.
  now = Config.now(sessions.options)
  for found in option_list(now.providers.get(provider))
    for catalog in option_list(now.catalog)
      _ = Catalog.wait(catalog, now.catalog_wait_ms)
      for listed in option_list(Catalog.find(catalog, catalog_of(now, found), model))
        return listed.window
      end
    end
  end

  none
end

def job_output(sessions: Sessions, id: String, job: String) -> Result[Protocol.JobText]
  port = try jobs_of(sessions, id)
  ok(Protocol.JobText(text: without_footer(try port.output.call(id, job, none))))
end

## The offset footer of a `job` reply tells the model where to read on; the panel always reads the whole tail, so it
## goes, with the line it starts.
def without_footer(text: String) -> String
  lines = text.split("\n")
  return text if lines.size < 2

  last = lines.last
  return text if not last.start_with?(JOB_FOOTER) or not last.end_with?("]") or last.length == JOB_FOOTER.length + 1

  lines.take(lines.size - 1).join("\n")
end

def kill_job(sessions: Sessions, id: String, job: String) -> Result[Protocol.JobText]
  port = try jobs_of(sessions, id)
  ok(Protocol.JobText(text: try port.kill.call(id, job)))
end

## One background job of a session, also one that `session_jobs` no longer lists.
def session_job(sessions: Sessions, id: String, job: String) -> Result[JobEntry]
  folder = try folder_of(sessions, id)
  port = try sessions.options.jobs.to_result("background jobs unavailable")
  ok(job_entry(id, folder, try port.info.call(id, job)))
end

## Kills a job and waits a little for its end, so that a list read after it does not show the job running.
def end_job(sessions: Sessions, id: String, job: String) -> Result[Void]
  port = try jobs_of(sessions, id)
  _ = try port.kill.call(id, job)
  _ = port.wait.call(id, job, KILL_WAIT_MS)
  ok()
end

## The page of at most `limit` bytes from the byte `cursor` of a job's output.
def job_page(sessions: Sessions, job: JobEntry, cursor: Int, limit: Int) -> Result[Spec.JobPage]
  port = try sessions.options.jobs.to_result("background jobs unavailable")
  port.page.call(job.session, job.id, Spec.PageRead(cursor: cursor, limit: limit, ended: job.state != "running"))
end

## Lists the direct child subagents of `id`, oldest first, including both retained and ephemeral children.
def list_agents(sessions: Sessions, id: String) -> Result[Protocol.AgentList]
  all = try entries(sessions)
  found = all.find { |e| e.summary.id == id }
  return error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND) if not found.ok?

  parent = found.unwrap!
  kids = children(all, id).sort_by { |e| e.header.created_ms }
  listed: List[Protocol.AgentSummary] = []
  for child in kids
    listed = listed.push(agent_summary(sessions, parent.summary.cwd, child))
  end

  ok(Protocol.AgentList(agents: listed))
end

## Stops the running turn of direct child `child` of `id`, leaving it open for follow-up.
def stop_agent(sessions: Sessions, id: String, child: String) -> Result[Bool]
  all = try entries(sessions)
  return error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND) if not all.any? { |e| e.summary.id == id }

  case all.find { |e| e.summary.id == child and e.header.parent == some(id) }
    error(_) -> error("no subagent #{child}", kind: Protocol.KIND_SESSION_NOT_FOUND)
    ok(entry) ->
      case entry.session
        some(actor) -> SessionActor.stop(actor.address, none)
        none -> ok(false)
      end
  end
end

## The files of the session's folder that its rules do not hide, read in the caller's task.
def files(sessions: Sessions, id: String) -> Result[Protocol.FileList]
  place = try SessionActor.place(try find(sessions, id))
  now = Config.applied(sessions.options)
  ok(Folder.listed(place.root, place.hidden, now.files_command, now.env))
end

## Whether a path (absolute) that a client lists under the folder `root` is hidden by a deny rule of `read_file`, as
## `files` hides it for a session there. The rule is asked on the path as spelled and on its real path too (against
## the real root), and on every folder above it: a rule that names a folder (`secrets`) hides what is under it, not
## only the folder. The caller supplies both spellings (the path as listed and its real path, computed once for the
## folder it lists), so a link does not unhide what it names. The compat folder list also asks about the folder the
## client named itself; the location itself is never hidden by this check.
def hiding(sessions: Sessions, root: String) -> Result[Fn[String, Bool]]
  rule = try hidden_rule(sessions, root)
  real_root = Path.real(root).unwrap_or(root)
  ok(->(path: String) { rule.map { |hidden| hidden_at(hidden, root, real_root, path) }.unwrap_or(false) })
end

## Whether a deny rule of `read_file` hides a file, given as spelled and by its real path, from a client that names it
## from `location`: the rules of that folder and those of every session folder that holds the file, since the OpenCode
## app names an absolute path from the folder it is in, where the rules of the project do not reach.
def denied?(sessions: Sessions, location: String, path: String, real: String) -> Result[Bool]
  folders = (try entries(sessions))
    .map { |entry| entry.summary.cwd }
    .uniq
    .select { |folder| Sandbox.inside?(folder, path) or Sandbox.inside?(Path.real(folder).unwrap_or(folder), real) }

  for folder in [location] + folders
    hidden = try hiding(sessions, folder)
    return ok(true) if hidden.call(path) or hidden.call(real)
  end

  ok(false)
end

## Whether `hidden` denies `path` or a folder above it, under `root` or under the real root. The root itself is
## never denied here: what is under it is judged child by child.
def hidden_at(hidden: Fn[String, Bool], root: String, real_root: String, path: String) -> Bool
  return false if path == root or path == real_root
  return true if hidden_under(hidden, Sandbox.relative(root, path))
  return false if real_root == root

  hidden_under(hidden, Sandbox.relative(real_root, path))
end

## Whether `hidden` denies `relative` or any folder above it (each prefix of it, as written). The root (`.`) is not
## denied: a catch-all rule must not turn the location into a missing folder.
def hidden_under(hidden: Fn[String, Bool], relative: String) -> Bool
  return false if relative.empty? or relative == "."

  prefix = ""
  if relative.start_with?("/")
    prefix = "/"
  end

  for part in relative.split("/")
    next if part.empty?

    if prefix.empty?
      prefix = part
    elsif prefix == "/"
      prefix = "/#{part}"
    else
      prefix = "#{prefix}/#{part}"
    end

    return true if hidden.call(prefix)
  end

  false
end

## The folders (and the files, with `with_files`) under `root` that its rules do not hide, read in the caller's task.
def walk(sessions: Sessions, root: String, with_files: Bool) -> Result[Folder.Tree]
  ok(Folder.tree(root, try hidden_rule(sessions, root), with_files))
end

def answer(sessions: Sessions, id: String, approval_id: String, decision: Protocol.Decision) -> Result[Void]
  address = try find(sessions, id)
  case SessionActor.answer(address, approval_id, decision)
    ok(_) -> ok()
    error(e) if e.kind != Protocol.KIND_APPROVAL_NOT_FOUND -> error(e)
    error(_) ->
      # A bare id never routes to a child: only the session itself answers it. A full `OWNER:local` id routes
      # directly to its owner when that is a child of this session; anything else stays not found. IDs are opaque
      # beyond that split: no first-match over pending lists, and no need for a client to watch the parent.
      for full in option_list(aliased(address, approval_id))
        case SessionActor.answer(address, full, decision)
          ok(_) -> return ok()
          error(e) if e.kind != Protocol.KIND_APPROVAL_NOT_FOUND -> return error(e)
          error(_) -> nil
        end
      end

      route_owner(sessions, id, approval_id, decision)
  end
end

## Answers or dismisses the questions `question_id` of the session.
def answer_question(
  sessions: Sessions,
  id: String,
  question_id: String,
  request: Protocol.AnswerQuestion,
) -> Result[Void]
  SessionActor.answer_question(try find(sessions, id), question_id, request)
end

## The full id of a bare `approval_id` on its own session, for a client that answers without the owner part (`aN`
## for `SESSION:aN`); none when the session has no such pending ask. A session of its own needs no alias: its ids
## are bare already.
def aliased(address: Address[SessionActor.Msg], approval_id: String) -> Optional[String]
  return none if approval_id.include?(":")
  case SessionActor.snapshot(address)
    ok(seen) ->
      for request in seen.pending_approvals
        parts = request.approval_id.split(":")
        local = parts[parts.size - 1]
        return some(request.approval_id) if local == approval_id and request.approval_id != approval_id
      end

      none
    error(_) -> none
  end
end

## An answer on the parent's route with a child's full approval id goes directly to that child. Only a child of
## that session counts: an approval of any other session stays not found. A child that resolved the approval since
## answers `approval.resolved`, like the session itself would.
def route_owner(sessions: Sessions, id: String, approval_id: String, decision: Protocol.Decision) -> Result[Void]
  parts = approval_id.split(":")
  return error("approval #{approval_id} is not waiting", kind: Protocol.KIND_APPROVAL_NOT_FOUND) if parts.size != 2

  owner = parts[0]
  return error("approval #{approval_id} is not waiting", kind: Protocol.KIND_APPROVAL_NOT_FOUND) if owner == id

  all = try entries(sessions)
  owned = all.select { |entry| entry.summary.id == owner and entry.header.parent == some(id) }
  return error("approval #{approval_id} is not waiting", kind: Protocol.KIND_APPROVAL_NOT_FOUND) if owned.empty?

  address = try child_address(sessions, owned[0])
  case SessionActor.answer(address, approval_id, decision)
    ok(_) -> ok()
    error(e) -> error(e.message, kind: e.kind)
  end
end

def child_address(sessions: Sessions, child: Entry) -> Result[Address[SessionActor.Msg]]
  for session in option_list(child.session)
    return ok(session.address)
  end

  find(sessions, child.summary.id)
end

def shell(sessions: Sessions, id: String, request: Protocol.RunShell) -> Result[Protocol.ShellAccepted]
  SessionActor.shell(try find(sessions, id), request)
end

def tree(sessions: Sessions, id: String) -> Result[Protocol.SessionTree] = SessionActor.tree(try find(sessions, id))

def exported(sessions: Sessions, id: String) -> Result[Protocol.SessionExport]
  SessionActor.exported(try find(sessions, id))
end

## The compaction facts of the branch `id` is on, from its records: the display history a snapshot shows is
## never folded (only the history the model reads is), so the records are where a compaction is still visible.
## A `queued` record is a message sent into a running turn, not a user turn of its own, so it never counts as
## one here. What follows the last fold decides the drop: a fold with nothing after it (a manual one between
## turns) folded everything before it, as does one the next user turn follows; any other following record
## belongs to the turn that was running, which is kept.
def context_facts(sessions: Sessions, id: String) -> Result[ContextFacts]
  records = try Store.branch_records(try file_of(sessions, id))
  kinds = records.map { |json| record_kind(json) }
  count = 0
  last_at = -1
  position = 0
  for kind in kinds
    if kind == "compaction"
      count = count + 1
      last_at = position
    end

    position = position + 1
  end

  drop_turns = 0
  if last_at >= 0
    users_before = kinds.take(last_at).count { |kind| kind == "user" }
    drop_turns = users_before
    names = records.map { |json| JSON.string(JSON.get(json, "name").unwrap_or(JSON.null())).unwrap_or("") }
    for at in ((last_at + 1)...kinds.size).to_a
      kind = kinds[at]
      # Queued messages and records that show nothing belong to the turn that was running; skip to the first shown
      # one. The `compaction_finished` event belongs to the fold itself, never to the turn that follows it.
      next if kind == "queued" or not shown_kind?(kind) or names[at] == "compaction_finished"

      if kind != "user" and users_before > 0
        drop_turns = users_before - 1
      end

      break
    end
  end

  # In the same pass over the records: every counted call after the last compaction (each usage event as the
  # replay decodes it), of this session's own calls and with a measured prompt. The snapshot keeps only the
  # last call's usage; the records keep them all.
  facts = ContextFacts(count: count, drop_turns: drop_turns)
  seen = false
  for json in records.drop(last_at + 1)
    for usage in option_list(usage_of_record(json))
      if usage.context > 0
        facts = facts.with(
          usage_input: facts.usage_input + usage.input,
          usage_cache_read: facts.usage_cache_read + usage.cache_read,
          usage_cache_write: facts.usage_cache_write + usage.cache_write,
          usage_misses: facts.usage_misses + miss_of(seen, usage),
        )

        seen = true
      end
    end
  end

  ok(facts)
end

def miss_of(seen: Bool, usage: Protocol.Usage) -> Int
  if seen and usage.cache_read * 2 < usage.context
    1
  else
    0
  end
end

## The usage a record carries, when it is one of this session's own calls (a child's calls are priced in the
## parent's stream under its id and are not this session's).
def usage_of_record(json: JSON.Value) -> Optional[Protocol.Usage]
  return none if record_kind(json) != "event"
  return none if JSON.string(JSON.get(json, "name").unwrap_or(JSON.null())).unwrap_or("") != "usage"

  data = JSON.encode(JSON.get(json, "data").unwrap_or(JSON.null()))
  case Protocol.decode_event("usage", data)
    ok(Protocol.Event.Usage(usage)) ->
      if usage.session.none?
        some(usage)
      else
        none
      end

    _ -> none
  end
end

def record_kind(json: JSON.Value) -> String = JSON.string(JSON.get(json, "type").unwrap_or(JSON.null())).unwrap_or("")

def shown_kind?(kind: String) -> Bool = ["user", "answer", "compaction", "event"].include?(kind)

def branch(sessions: Sessions, id: String, entry: Int) -> Result[Protocol.Branched]
  SessionActor.branch(try find(sessions, id), entry)
end

## A new session with the history of session `id` up to `entry` of its tree, all of it when none. It keeps the
## session's folder, system prompt, model API, model, thinking level and confinement of the file tools.
def fork(sessions: Sessions, id: String, entry: Optional[Int]) -> Result[Protocol.Branched]
  address = try find(sessions, id)
  registry = sessions.registry.address
  entries: Result[List[Entry]] = Actor.call(registry, CALL_MS) do |reply| Msg.List(reply) end
  listed = try entries
  source = try listed.find { |e| e.summary.id == id }
  # A fork is a session of its own, even of a child: it keeps neither the parent nor what the parent gave
  # the child (its retained marker and its tool ceiling).
  header = source.header.with(
    id: unused_id(listed.map { |e| e.summary.id }, &new_id),
    created_ms: Time.now_ms,
    parent: none,
    retained: false,
    ceiling: none,
  )

  copied = try SessionActor.copy(address, entry, SessionActor.Copying(header: header, dir: sessions.dir))
  adopted: Result[Bool] = Actor.call(registry, CALL_MS) do |reply| Msg.Adopt(header, copied.file, reply) end
  if not adopted.ok?
    _ = Store.remove(copied.file)
  end

  _ = try adopted
  # The confinement of the file tools is a setting of the session that the file does not keep.
  confined = (try SessionActor.snapshot(address)).confine
  if confined != sessions.options.confine_files
    case update(sessions, header.id, Protocol.UpdateSession(confine: some(confined)))
      ok(_) -> nil
      error(e) ->
        # A fork that is not as confined as its source must not stay.
        _ = delete(sessions, header.id)
        return error(e.message, kind: e.kind)
    end
  end

  ok(Protocol.Branched(id: header.id, text: copied.text))
end

# A session on another provider or API than the server's takes that API's model, when it names one; else the server's
# model on the server's provider, and `default` on another. A provider (or the server's) that is not offered any
# more, or an API it does not have, takes `default` too: a session that still loads with it answers, never crashes.
def default_model(options: Config.Options, provider: String, api: String) -> String
  if not options.providers.has_key?(provider) or not options.providers.has_key?(options.provider)
    return Config.DEFAULT_MODEL
  end

  own = options.providers[options.provider]
  return Config.DEFAULT_MODEL if not own.apis.has_key?(own.api)

  if (options.model_unset or options.model == Config.DEFAULT_MODEL) and provider == options.provider
    # The provider of the last choice has no model of its own: the first model it lists, which the clients show too,
    # so a catalog that still loads is waited for.
    for catalog in option_list(options.catalog)
      _ = Catalog.wait(catalog, options.catalog_wait_ms)
    end

    listed = provider_info(options, provider).models.select { |m| m != Config.DEFAULT_MODEL }
    return listed[0] if not listed.empty?
  end

  return options.model if provider == options.provider and api == own.api

  return Config.DEFAULT_MODEL if not options.providers[provider].apis.has_key?(api)

  model = options.providers[provider].apis[api].model
  return model if model != ""
  return Config.DEFAULT_MODEL if provider != options.provider or own.apis[own.api].model != ""

  options.model
end

private

TITLE_CHARS = 200

## The session that a create answers: `existed` when the id it named was a session already, which a create changes
## nothing of.
struct Made
  id: String
  existed: Bool = false
end

## The per-child tables a session keeps for its subagents: the expected turns, the wakes, the display names, the
## claim locks and the tracked-at moments, with the tables `Agents.Saving` reads.
struct AgentTables
  turns: ATS[String, String]
  wakes: ATS[String, String]
  names: ATS[String, String]
  locks: ATS[String, Bool]
  resuming: ATS[String, Bool]
  wanted: ATS[String, Bool]
  timers: ATS[String, Address[Bool]]
  steered: ATS[String, String]
  claimed: ATS[String, String]
  tracked_at: ATS[String, Int]
end

struct Entry
  summary: Protocol.SessionSummary
  header: Store.Header
  file: Store.Ref
  ## None until the session is first used.
  session: Optional[Actor.Ref[SessionActor.State, SessionActor.Msg]]
  ## The requests that wait while the session loads; a load runs while it is not empty.
  waiting: List[Channel[Result[Address[SessionActor.Msg]]]] = []
  listed: Optional[Cached] = none
end

# A session's provider and model API by name.
struct Chosen
  provider: String
  api: String
end

# The context of a session and its approval.
# What a session's handle reaches: the registry, and the session itself.
struct Reach
  at: Address[Msg]
  session: String
  jobs: Optional[Spec.Jobs]
  ## The session that started this one; none for a session of its own. A child wakes it with its answers.
  parent: Optional[String] = none
end

struct Opened
  context: Tools.Context
  approver: Optional[Extensions.Approver]
  registry: Address[Msg]
end

## What the task that loads a session read from its file.
struct Loaded
  saved: Store.Saved
  opened: Opened
end

struct Listed
  file: Store.Ref
  header: Store.Header
end

struct Registry
  options: Config.Options
  store: Store.Port
  sessions: List[Entry] = []
  address: Address[Msg]
end

## A load to run in its own task; it tells `registry` what it read.
struct Load
  options: Config.Options
  entry: Entry
  registry: Address[Msg]
end

## What `Find` gives: the session, or the channel that gets it once it loads.
enum Found
  Ready(Address[SessionActor.Msg])
  Loading(Channel[Result[Address[SessionActor.Msg]]])
end

enum Msg
  ## A new session, started by the session of the id when one is given (whose actor is `parent_at`), with the
  ## ceiling of its tools (the parent's effective profile then; none without a parent). The ceiling is a snapshot:
  ## a later change of the parent's profile leaves the child's tools alone. `retain` keeps a child's conversation
  ## on disk as a retained subagent of its parent; without it a child's file lives in memory.
  Create(Protocol.NewSession, Optional[String], Optional[String], Optional[Address[SessionActor.Msg]], Bool, Actor.Reply[Result[Made]])
  Find(String, Actor.Reply[Result[Found]])
  ## The address of a child `id` of the session `parent`; the session itself and any other session are not found.
  FindChild(String, String, Actor.Reply[Result[Found]])
  Delete(String, Actor.Reply[Result[Void]])
  ## Deletes a child `id` of the session `parent`, stopping a loaded turn first without loading an unloaded child.
  DeleteChild(String, String, Actor.Reply[Result[Void]])
  List(Actor.Reply[List[Entry]])
  Load(String, Result[Loaded])
  ## What a list read of session files, kept for the next list.
  Listed(List[Cached])
  ## A session file written outside the registry (a fork), to list.
  Adopt(Store.Header, Store.Ref, Actor.Reply[Bool])
  ## The loaded top-level sessions, with their children's addresses: one tick of the disconnect sweep asks for them
  ## and does its own per-session calls, so the registry actor never waits on a session.
  Unattended(Actor.Reply[List[Unattended]])
end

## What a list read of one session file, valid while its size and time of change stay.
struct Cached
  id: String
  summary: Protocol.SessionSummary
  size: Int
  modified_s: Int
  listing: Store.Listing
end

## Empty `AgentTables`, one new table each.
def live_tables() -> AgentTables
  AgentTables(
    turns: ATS.new(),
    wakes: ATS.new(),
    names: ATS.new(),
    locks: ATS.new(),
    resuming: ATS.new(),
    wanted: ATS.new(),
    timers: ATS.new(),
    steered: ATS.new(),
    claimed: ATS.new(),
    tracked_at: ATS.new(),
  )
end

def agent_summary(sessions: Sessions, parent_cwd: String, child: Entry) -> Protocol.AgentSummary
  snapped = case child.session
    some(actor) -> SessionActor.snapshot(actor.address)
    none -> snapshot(sessions, child.summary.id)
  end

  case snapped
    ok(snap) ->
      Protocol.AgentSummary(
        id: snap.id,
        state: Agents.child_state(snap),
        provider: snap.provider,
        model: snap.model,
        profile: snap.profile.map { |p| p.name }.unwrap_or(Profiles.DEFAULT),
        cwd: snap.cwd,
        retained: child.header.retained,
        worktree: Agents.worktree_branch(parent_cwd, snap.cwd, sessions.options.env),
        running_ms: running_ms(child, snap),
      )
    error(e) ->
      state = "idle"
      if e.kind == Protocol.KIND_SESSION_UNAVAILABLE
        state = "gone"
      end

      Protocol.AgentSummary(
        id: child.summary.id,
        state: state,
        provider: child.summary.provider.unwrap_or(child.header.provider.unwrap_or("")),
        model: child.summary.model,
        profile: child.header.profile.unwrap_or(Profiles.DEFAULT),
        cwd: child.summary.cwd,
        retained: child.header.retained,
        worktree: Agents.worktree_branch(parent_cwd, child.summary.cwd, sessions.options.env),
      )
  end
end

def running_ms(child: Entry, snap: Protocol.Session) -> Optional[Int]
  return none if snap.turn_id.none?

  for actor in option_list(child.session)
    case SessionActor.load(actor.address)
      ok(load) -> return load.turn_ms
      error(_) -> return none
    end
  end

  none
end

def terminate(registry: Registry) -> Void
  for jobs in option_list(registry.options.jobs)
    jobs.stop_all.call()
  end

  watching: List[Extensions.Observer] = []
  for entry in registry.sessions
    for session in option_list(entry.session)
      watching = watching + SessionActor.watchers(session.address).unwrap_or([])
      _ = Actor.stop(session, CALL_MS)
      Extensions.publish(registry.options.observers, ended_seen(entry, "stopping"))
    end
  end

  Extensions.stop_observers(watching)
end

# `session_started` and `session_ended` reach only the observers: no session stream exists before or after them.
def lifecycle(header: Store.Header, name: String, data: Map[String, JSON.Value]) -> Extensions.Seen
  Extensions.Seen(
    session: header.id,
    root: header.cwd,
    name: name,
    data: JSON.object(data.put("id", JSON.from(header.id))),
    parent: header.parent,
  )
end

# The answer of a load that waiters hold a channel of: one value, then the close.
def settle[T](waiter: Channel[T], value: T) -> Void
  _ = waiter.send(value, 0)
  waiter.close
end

def job_entry(session: String, folder: String, job: Spec.JobInfo) -> JobEntry
  JobEntry(
    session: session,
    folder: folder,
    id: job.id,
    command: job.command,
    state: job.state,
    status: job.status,
    started_ms: job.started_ms,
    ended_ms: job.ended_ms,
    lost_ms: job.lost_ms,
  )
end

def job_seen(session: String, root: String, job: Spec.JobInfo) -> Extensions.Seen
  data = JobEntry.codec.from(job_entry(session, root, job))
  Extensions.Seen(session: session, root: root, name: "job_changed", data: data)
end

def ended_seen(entry: Entry, reason: String) -> Extensions.Seen
  lifecycle(entry.header, "session_ended", {"reason": JSON.from(reason)})
end

# The sessions without a deleted one and its children, whose turns stop first. What a load still running reads finds
# no entry, and is dropped.
def without_session(registry: Registry, entry: Entry, reason: String) -> List[Entry]
  id = entry.summary.id
  for waiting in entry.waiting
    settle(waiting, error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND))
  end

  Extensions.publish(registry.options.observers, ended_seen(entry, reason))
  sessions = registry.sessions.select { |e| e.summary.id != id }
  for child in children(sessions, id)
    case child_ended(child)
      ok(gone) -> sessions = without_session(registry.with(sessions: sessions), gone, "parent_ended")
      error(e) -> Logger.warning("session #{child.summary.id} is not deleted with its parent: #{e.message}")
    end
  end

  sessions
end

# A child's turn stops first: a session with a running turn is not deleted.
def child_ended(child: Entry) -> Result[Entry]
  for session in option_list(child.session)
    _ = SessionActor.stop(session.address, none)
  end

  gone = try ended(child)
  try Store.remove(gone.file)
  ok(gone)
end

def handle(registry: Registry, msg: Msg) -> Actor.Step[Registry]
  case msg
    Msg.Create(request, parent, ceiling, parent_at, retain, reply) ->
      for id in option_list(parent)
        if not registry.sessions.any? { |entry| entry.summary.id == id }
          Actor.reply(reply, error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND))
          return Actor.continue(registry)
        end
      end

      for given in option_list(request.id)
        if not Protocol.valid_session_id?(given)
          Actor.reply(reply, error("not a session id: #{given}", kind: Protocol.KIND_INVALID))
          return Actor.continue(registry)
        end

        # The registry takes one create at a time, so two of the same id find one session, and a session already
        # there is answered as it is. A child's id is not the client's to take, and an id that differs from another
        # only in case would be the same file on some systems.
        for there in registry.sessions.select { |entry| entry.summary.id.downcase == given.downcase }
          if there.header.parent.some? or there.summary.id != given
            Actor.reply(reply, error("session id #{given} is in use", kind: Protocol.KIND_SESSION_EXISTS))
          else
            Actor.reply(reply, ok(Made(id: given, existed: true)))
          end

          return Actor.continue(registry)
        end
      end

      case open_session(registry, request, parent, ceiling, parent_at, retain)
        ok(entry) ->
          Actor.reply(reply, ok(Made(id: entry.summary.id)))
          Actor.continue(registry.with(sessions: registry.sessions.push(entry)))
        error(e) ->
          Actor.reply(reply, error(e))
          Actor.continue(registry)
      end

    Msg.Find(id, reply) -> find_session(registry, id, reply)
    Msg.FindChild(parent, id, reply) ->
      known = registry.sessions.any? { |entry| entry.summary.id == id and entry.header.parent == some(parent) }

      if not known
        Actor.reply(reply, error("no child session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND))
        return Actor.continue(registry)
      end

      find_session(registry, id, reply)

    Msg.Load(id, read) -> Actor.continue(registered(registry, id, read))

    Msg.Unattended(reply) ->
      Actor.reply(reply, unattended(registry))
      Actor.continue(registry)

    Msg.Delete(id, reply) ->
      found = registry.sessions.select { |entry| entry.summary.id == id }
      if found.empty?
        Actor.reply(reply, error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND))
        return Actor.continue(registry)
      end

      delete_entry(registry, found[0], reply)

    Msg.DeleteChild(parent, id, reply) ->
      found = registry.sessions.select { |entry| entry.summary.id == id and entry.header.parent == some(parent) }
      if found.empty?
        Actor.reply(reply, error("no child session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND))
        return Actor.continue(registry)
      end

      for session in option_list(found[0].session)
        _ = SessionActor.stop(session.address, none)
      end

      delete_entry(registry, found[0], reply)

    Msg.Listed(read) ->
      sessions = registry.sessions.map { |entry| with_listed(entry, read) }

      Actor.continue(registry.with(sessions: sessions))
    Msg.List(reply) ->
      Actor.reply(reply, registry.sessions)
      Actor.continue(registry)
    Msg.Adopt(header, file, reply) ->
      Actor.reply(reply, true)
      adopted = Entry(summary: summary_of(registry.options, header), header: header, file: file, session: none)
      Actor.continue(registry.with(sessions: registry.sessions.push(adopted)))
  end
end

# A child can work until it is stopped, so the family starts no job from the first one forgotten on.
def delete_entry(registry: Registry, target: Entry, reply: Actor.Reply[Result[Void]]) -> Actor.Step[Registry]
  family = family_of(registry, target).map { |entry| entry.summary.id }
  for jobs in option_list(registry.options.jobs)
    jobs.close.call(family)
  end

  step = delete_closed(registry, target, reply)
  for jobs in option_list(registry.options.jobs)
    jobs.reopen.call(family)
  end

  step
end

def delete_closed(registry: Registry, target: Entry, reply: Actor.Reply[Result[Void]]) -> Actor.Step[Registry]
  case ended(target)
    ok(entry) ->
      # The jobs of the session and its children go first: if they cannot be removed the delete fails, the
      # session (and its file) stays, and the registry keeps the entry `ended` left (unloaded; it loads again
      # on its next use). A delete never reports success with output retained behind it.
      case forget_jobs(registry, family_of(registry, entry))
        ok(_) ->
          removed = Store.remove(entry.file)
          sessions = registry.sessions.map { |e| replaced(e, entry) }
          if removed.ok?
            sessions = without_session(registry.with(sessions: sessions), entry, "deleted")
          end

          Actor.reply(reply, removed)
          Actor.continue(registry.with(sessions: sessions))
        error(e) ->
          Actor.reply(reply, error(e.message, kind: e.kind))
          Actor.continue(registry.with(sessions: registry.sessions.map { |en| replaced(en, entry) }))
      end

    error(e) ->
      Actor.reply(reply, error(e))
      Actor.continue(registry)
  end
end

# The entry and its descendants, whose jobs a delete takes with it (`without_session` removes them together).
def family_of(registry: Registry, entry: Entry) -> List[Entry]
  family = [entry]
  for child in children(registry.sessions, entry.summary.id)
    family = family + family_of(registry, child)
  end

  family
end

def jobs_of(sessions: Sessions, id: String) -> Result[Spec.Jobs]
  _ = try folder_of(sessions, id)
  sessions.options.jobs.to_result("background jobs unavailable")
end

# Forgets the jobs of every entry of a delete, in order; the first failure stops the delete.
def forget_jobs(registry: Registry, family: List[Entry]) -> Result[Void]
  for jobs in option_list(registry.options.jobs)
    for entry in family
      try jobs.forget.call(entry.summary.id)
    end
  end

  ok()
end

# The address of a loaded session, or the channel that gets it once its load ends.
def find_session(registry: Registry, id: String, reply: Actor.Reply[Result[Found]]) -> Actor.Step[Registry]
  found = registry.sessions.select { |entry| entry.summary.id == id }
  if found.empty?
    Actor.reply(reply, error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND))
    return Actor.continue(registry)
  end

  listed = found[0]
  for session in option_list(listed.session)
    Actor.reply(reply, ok(Found.Ready(session.address)))
    return Actor.continue(registry)
  end

  if listed.waiting.size >= MAX_WAITING
    message = "session #{id} is loading for too many requests"
    Actor.reply(reply, error(message, kind: Protocol.KIND_SESSION_UNAVAILABLE))
    return Actor.continue(registry)
  end

  if listed.waiting.empty?
    _ = Task.spawn(&load, Load(options: registry.options, entry: listed, registry: registry.address))
  end

  loaded: Channel[Result[Address[SessionActor.Msg]]] = Channel.new(1)
  Actor.reply(reply, ok(Found.Loading(loaded)))
  waiting = listed.with(waiting: listed.waiting.push(loaded))
  Actor.continue(registry.with(sessions: registry.sessions.map { |e| replaced(e, waiting) }))
end

def with_listed(entry: Entry, read: List[Cached]) -> Entry
  fresh = read.select { |c| c.id == entry.summary.id }
  return entry if fresh.empty?

  entry.with(listed: some(fresh[0]))
end

# The listing of a session file, read again only when its size or time of change moved. A file that cannot be read
# keeps what its header said.
def cached(entry: Entry) -> Cached
  size = 0
  modified = 0
  case Store.changed(entry.file)
    ok(info) ->
      size = info.size
      modified = info.modified
    error(_) -> nil
  end

  for old in option_list(entry.listed)
    return old.with(summary: entry.summary) if old.size == size and old.modified_s == modified
  end

  listing = Store.listing(entry.file).unwrap_or(Store.Listing())
  Cached(id: entry.summary.id, summary: entry.summary, size: size, modified_s: modified, listing: listing)
end

# A session with its model now (a `PATCH` changes it after the header), when it last changed and its first message
# without control or bidi characters.
def summary_now(found: Cached) -> Protocol.SessionSummary
  title = found.listing.named.unwrap_or(found.listing.title)
  cut = title.slice(0, [title.length, TITLE_CHARS].min.unwrap!)
  found.summary.with(
    model: found.listing.model.unwrap_or(found.summary.model),
    provider: found.listing.provider.map { |p| some(p) }.unwrap_or(found.summary.provider),
    api: found.listing.api.unwrap_or(found.summary.api),
    updated_s: found.modified_s,
    title: cut.split("").map { |c| Folder.printable(c) }.join(""),
    empty: found.listing.empty,
    archived_ms: found.listing.archived_ms,
  )
end

def open_session(
  registry: Registry,
  request: Protocol.NewSession,
  parent: Optional[String],
  ceiling: Optional[String],
  parent_at: Optional[Address[SessionActor.Msg]],
  retain: Bool,
) -> Result[Entry]
  options = Config.now(registry.options)
  ctx = case Tools.context(
    request.cwd,
    options.env,
    options.confine_files,
    options.tools,
    late_of(options),
    options.diff,
    wrap_of(options),
  )
    ok(ctx) -> ok(ctx)
    error(e) -> error("#{CWD_ERROR}#{e.message}", kind: Protocol.KIND_INVALID)
  end

  context = try ctx
  approver = try approver_of(options, context.root)
  case Profiles.find(profiles_of(options, context.root), request.profile.unwrap_or(Profiles.DEFAULT))
    error(e) -> return error(e.message, kind: Protocol.KIND_INVALID)
    ok(_) -> nil
  end

  provider = request.provider.unwrap_or(provider_of_api(options, request.api))
  if not options.providers.has_key?(provider)
    names = options.providers.keys.join(", ")
    return error("unknown provider #{provider.inspect}: one of #{names}", kind: Protocol.KIND_INVALID)
  end

  apis = options.providers[provider].apis
  api = request.api.unwrap_or(options.providers[provider].api)
  if not apis.has_key?(api)
    return error("unknown api #{api.inspect}: one of #{apis.keys.join(", ")}", kind: Protocol.KIND_INVALID)
  end

  model = ""
  case request.model
    some(named) -> model = named
    none -> model = default_model(options, provider, api)
  end

  tables = live_tables()

  header = Store.Header(
    id: request.id.unwrap_or(unused_id(registry.sessions.map { |entry| entry.summary.id }, &new_id)),
    cwd: context.root,
    model: model,
    created_ms: Time.now_ms,
    prompt: some(new_prompt(options, context.root)),
    api: some(api),
    provider: some(provider),
    profile: request.profile,
    parent: parent,
    retained: retain,
    ceiling: ceiling,
  )

  # An ephemeral child's file lives on a memory port: it is gone with the server, so no orphan stays. A retained
  # child's file lives on disk under its parent's id, so it stays after a server restart without appearing in the
  # session list.
  port = registry.store
  if parent.some? and not retain
    port = Store.memory([folder(options)])
  end

  made = Store.create(port, folder(options), header)
  case made
    error(e) -> return refused_create(header.id, e)
    ok(_) -> nil
  end

  file = try made

  saving = Agents.saving(none, tables.wanted, tables.timers, tables.steered, tables.claimed, tables.tracked_at)

  if parent.none?
    saving = Agents.saving(
      some(Store.artifacts(file)),
      tables.wanted,
      tables.timers,
      tables.steered,
      tables.claimed,
      tables.tracked_at,
    )
  end

  context = context.with(
    late: agents_late(context.late, options, context.root, provider, model, parent, tables, saving),
  )

  project = header.cwd
  if parent.some?
    project = root_folder(by_id(registry.sessions.map { |item| item.summary }), parent, header.cwd)
  end

  ready = opened(context, approver, registry.address)
  entry(options, header, ready, file, none, ceiling, parent_at, some(project))
end

# A file that a session id names and the registry does not know: its path stays out of the answer.
def refused_create(id: String, e: Error) -> Result[Entry]
  return error("session id #{id} is in use", kind: Protocol.KIND_SESSION_EXISTS) if e.kind == "io.exists"

  error(e)
end

def new_id(count: Int) -> String = "s#{count + 1}-#{OpenSSL.Random.hex(4)}"

# The entry with its session ended, refused while a turn runs; it loads again on its next use.
def ended(listed: Entry) -> Result[Entry]
  for session in option_list(listed.session)
    try SessionActor.end_session(session.address)
    _ = Task.await(session.task, CALL_MS)
  end

  ok(listed.with(session: none))
end

def replaced(entry: Entry, by: Entry) -> Entry
  return by if entry.summary.id == by.summary.id

  entry
end

# The load always reports, even when it crashes, so the requests that wait for it get an answer.
def load(job: Load) -> Void
  reading = Task.spawn do read(job.options, job.entry, job.registry) end
  loaded = Msg.Load(job.entry.summary.id, Task.await(reading))
  while true
    case Actor.cast(job.registry, loaded, CALL_MS)
      error(e) if e.kind == "channel.timeout" -> next
      _ -> break
    end
  end

  for hook in option_list(job.options.after_load)
    hook.call(job.entry.summary.id)
  end
end

def read(options: Config.Options, listed: Entry, at: Address[Msg]) -> Result[Loaded]
  for hook in option_list(options.before_load)
    hook.call(listed.summary.id)
  end

  saved = try Store.load(listed.file)
  if saved.skipped > 0
    Logger.warning("session #{saved.header.id}: #{saved.skipped} records skipped")
  end

  base = try Tools.context(
    saved.header.cwd,
    options.env,
    options.confine_files,
    options.tools,
    late_of(options),
    options.diff,
    wrap_of(options),
  )

  provider = saved.header.provider.unwrap_or(provider_of_api(options, saved.header.api))
  tables = live_tables()
  saving = Agents.saving(none, tables.wanted, tables.timers, tables.steered, tables.claimed, tables.tracked_at)

  if saved.header.parent.none?
    saving = Agents.saving(
      some(Store.artifacts(listed.file)),
      tables.wanted,
      tables.timers,
      tables.steered,
      tables.claimed,
      tables.tracked_at,
    )
  end

  context = base.with(
    late: agents_late(
      base.late,
      options,
      base.root,
      provider,
      saved.header.model,
      saved.header.parent,
      tables,
      saving,
    ),
  )

  ok(Loaded(saved: saved, opened: opened(context, try approver_of(options, context.root), at)))
end

# Starts the session that a load read, and answers the requests that waited for it. A load of a session deleted since
# it began is dropped. A child keeps the ceiling its creation saved, so a later change of the parent's profile
# never widens it, also across a restart; a file made before the ceiling was saved falls back to the parent's
# header profile.
def registered(registry: Registry, id: String, read: Result[Loaded]) -> Registry
  found = registry.sessions.select { |entry| entry.summary.id == id and not entry.waiting.empty? }
  return registry if found.empty?

  listed = found[0]
  ceiling = listed.header.ceiling
  if ceiling.none? and listed.header.parent.some?
    ceiling = ceiling_of(registry.sessions, listed.header.parent)
  end

  case started(registry.options, listed, read, ceiling)
    ok(entry) ->
      for waiting in listed.waiting
        settle(waiting, entry.session.map { |session| session.address }.to_result("not started"))
      end

      registry.with(sessions: registry.sessions.map { |e| replaced(e, entry) })
    error(e) ->
      Logger.warning("session #{id} cannot be loaded now: #{e.message}")
      message = "session #{id} cannot be loaded now"
      if e.kind == KIND_UNKNOWN_API
        message = "#{message}: #{e.message}"
      end

      for waiting in listed.waiting
        settle(waiting, error(message, kind: Protocol.KIND_SESSION_UNAVAILABLE))
      end

      registry.with(sessions: registry.sessions.map { |other| replaced(other, listed.with(waiting: [])) })
  end
end

def started(options: Config.Options, listed: Entry, read: Result[Loaded], ceiling: Optional[String]) -> Result[Entry]
  loaded = try read
  if loaded.saved.open_end
    try Store.reopen(listed.file)
  end

  entry(Config.now(options), loaded.saved.header, loaded.opened, listed.file, some(loaded.saved), ceiling)
end

def entry(
  options: Config.Options,
  header: Store.Header,
  opened: Opened,
  file: Store.Ref,
  saved: Optional[Store.Saved],
  ceiling: Optional[String],
  parent_at: Optional[Address[SessionActor.Msg]] = none,
  project: Optional[String] = none,
) -> Result[Entry]
  chosen = chosen_of(options, header)
  api = chosen.api
  provider = chosen.provider
  profile = header.profile.unwrap_or(Profiles.DEFAULT)
  for settings in option_list(saved)
    api = settings.api.unwrap_or(api)
    provider = settings.provider.unwrap_or(provider)
    profile = settings.profile.unwrap_or(profile)
  end

  endpoint = try loaded_endpoint(options, provider, api)
  context = opened.context
  prompt = header.prompt.unwrap_or(Store.Prompt())
  skill_config = skill_config(options, context.root)
  if header.prompt.none?
    prompt = new_prompt(options, context.root)
    try Store.save_prompt(file, prompt)
  elsif prompt.skill_config != skill_config
    prompt = prompt.with(catalog: skill_catalog(options, context.root), skill_config: skill_config)
    try Store.save_prompt(file, prompt)
  end

  system = assembled(prompt)
  builtins = builtins_of(options, context.root, prompt.catalog)
  jobs = options.jobs
  if header.parent.some? and not header.retained
    jobs = none
  end

  for warning in builtins.flat_map { |b| b.warnings }
    Logger.warning(warning)
  end

  base = SessionActor.Setup(
    id: header.id,
    cwd: context.root,
    model: header.model,
    provider: endpoint.provider,
    system: system,
    base_system: system,
    prompt: some(prompt),
    ctx: context.with(
      read_roots: Extensions.read_roots(builtins),
      before: before_of(options, header),
      session: some(header.id),
      host: some(host_of(opened.registry, options, header)),
      jobs: jobs,
    ),
    builtins: builtins,
    keep_events: options.keep_events,
    approval_timeout_ms: options.approval_timeout_ms,
    file: file,
    window: options.context_window.unwrap_or(0),
    compact_at: options.compact_at,
    compact_percent: options.compact_percent,
    model_limits: options.model_limits,
    code_mode: options.code_mode,
    questions: options.questions,
    max_tokens: options.max_tokens,
    catalog: options.catalog,
    take_ms: options.take_ms,
    max_rounds: options.max_rounds.unwrap_or(Agent.MAX_ROUNDS),
    catalog_wait_ms: options.catalog_wait_ms,
    image_limits: options.image_limits,
    approver: opened.approver,
    registry: options.registry.map { |served| served.registry },
    observers: options.observers,
    origin: "#{chosen.provider}/#{chosen.api}",
    endpoint: some(->(name: String, now: String) { switched_endpoint(Config.now(options), name, now) }),
    routed: some(->(name: String, model: String) { routed_endpoint(Config.now(options), name, model) }),
    profiles: some(-> { profiles_of(options, context.root) }),
    reopen: some(-> { reopened(options, context.root) }),
    skills: skill_names(options, context.root, prompt.catalog),
    parent: header.parent,
    parent_at: parent_at,
    ceiling: ceiling,
    wakes_max: options.wakes_max,
    disconnect_grace_ms: options.disconnect_grace_ms,
  )

  setup = SessionActor.switched(base, endpoint).with(model: header.model, refused: refusal(options, provider))
  setup = SessionActor.applied(setup, profiles_of(options, context.root), profile)

  # Before the actor starts: a restore can end a cut turn with events of its own.
  started = lifecycle(header, "session_started", {"new": JSON.from(saved.none?), "parent": JSON.from(header.parent)})
  Extensions.publish(options.observers, started.with(project_root: project))

  ok(
    Entry(
      summary: summary_of(options, header),
      header: header,
      file: file,
      session: some(SessionActor.start(setup, saved)),
    ),
  )
end

# The provider and API of a session's header. A file made before providers names none: its API's built-in provider
# (`local`, or `anthropic`), never the server's default, which may be a remote one; one made before the API choice
# names neither and takes the API of the server's built-in provider.
def chosen_of(options: Config.Options, header: Store.Header) -> Chosen
  for provider in option_list(header.provider)
    own = options.providers.get(provider).map { |p| p.api }.unwrap_or("")
    return Chosen(provider: provider, api: header.api.unwrap_or(own))
  end

  for api in option_list(header.api)
    return Chosen(provider: builtin_of(api), api: api)
  end

  builtin = Providers.LOCAL
  if options.provider == Providers.ANTHROPIC
    builtin = Providers.ANTHROPIC
  end

  Chosen(provider: builtin, api: options.providers.get(builtin).map { |p| p.api }.unwrap_or(""))
end

def builtin_of(api: String) -> String
  return Providers.ANTHROPIC if api == "anthropic"

  Providers.LOCAL
end

# The provider of a session that names none: the server's, unless it does not speak `api`; then the first built-in that
# does (`--api anthropic` on a server of a local model).
def provider_of_api(options: Config.Options, api: Optional[String]) -> String
  for name in [options.provider, Providers.LOCAL, Providers.ANTHROPIC]
    found = (
      options.providers.has_key?(name) and
      api.map { |a| options.providers[name].apis.has_key?(a) } != some(false)
    )

    return name if found
  end

  options.provider
end

# The models of a provider: those of the config file, the server's on its own, and those of its catalog entry that call
# tools. A local server serves what it loaded, so `local` lists the catalog only for `FINN_MODELS_PROVIDER`. `images`
# are the models that are known to take images, as far as the catalog has loaded.
def provider_info(options: Config.Options, name: String) -> Protocol.ProviderInfo
  found = options.providers[name]
  models = found.models
  if name == options.provider
    models = models.push(options.model)
  end

  listed = catalog_of(options, found)
  if name == Providers.LOCAL
    listed = options.models_provider
  end

  for catalog in option_list(options.catalog)
    if not listed.empty?
      models = models + Catalog.models(catalog, listed, found.routed)
    end
  end

  known = found.images + options.image_models
  for catalog in option_list(options.catalog)
    known = known + Catalog.images(catalog, Images.catalog_id(catalog_of(options, found)))
  end

  all = models.uniq
  images = all.select { |model| known.include?(model) }
  Protocol.ProviderInfo(name: name, api: found.api, models: all, images: images)
end

# The models.dev id of a provider.
def catalog_of(options: Config.Options, found: Config.Provider) -> String
  return found.catalog if not found.catalog.empty?

  catalog_provider(options.models_provider, found.apis[found.api].provider)
end

# A session on a provider the server no longer offers (its key is unset) loads with it, on the server's endpoint, and
# refuses a turn until a `PATCH` picks another provider.
def loaded_endpoint(options: Config.Options, provider: String, api: String) -> Result[SessionActor.Endpoint]
  return endpoint_of(options, provider, api) if options.providers.has_key?(provider)

  fallback = try endpoint_of(options, options.provider, options.providers[options.provider].api)
  ok(fallback.with(name: provider, api: api))
end

def refusal(options: Config.Options, provider: String) -> String
  return "" if options.providers.has_key?(provider)

  key = options.key_envs.get(provider).unwrap_or("")
  return "provider #{provider} is not offered" if key.empty?

  "provider #{provider} is not offered (is #{key} set?)"
end

# What a session on `provider` and `api` takes from them; an unknown one is an API error.
def endpoint_of(options: Config.Options, provider: String, api: String) -> Result[SessionActor.Endpoint]
  return error("unknown provider #{provider}", kind: KIND_UNKNOWN_API) if not options.providers.has_key?(provider)

  found = options.providers[provider]
  return error("unknown API #{api}", kind: KIND_UNKNOWN_API) if not found.apis.has_key?(api)

  model_api = found.apis[api]
  compact = ""
  if provider == options.provider and api == found.api
    compact = options.compact_model
  end

  ok(
    SessionActor.Endpoint(
      name: provider,
      api: api,
      model: default_model(options, provider, api),
      provider: model_api.provider,
      extra: model_api.extra,
      cache: model_api.cache,
      headers: model_api.headers,
      refresh: refresh_of(model_api),
      props_url: if_local(model_api, options.props_url),
      api_key: if_local(model_api, options.api_key),
      compact_model: compact,
      catalog_provider: catalog_of(options, found),
      image_models: found.images + options.image_models,
    ),
  )
end

# The endpoint of the API that the catalog gives `model` on a provider that routes its models (`opencode-go`). A model
# of another API than chat completions is called at the URL the catalog gives it when that is on the provider's host;
# chat completions keep the provider's URL. None on another provider, and for a model the catalog does not know (it
# stays on the provider's own API); an error for a model whose API Finn does not speak.
def routed_endpoint(
  options: Config.Options,
  provider: String,
  model: String,
) -> Result[Optional[SessionActor.Endpoint]]
  for found in option_list(options.providers.get(provider))
    next if not found.routed

    for catalog in option_list(options.catalog)
      _ = Catalog.wait(catalog, options.catalog_wait_ms)
      for listed in option_list(Catalog.find(catalog, found.catalog, model))
        if listed.api.empty? or not found.apis.has_key?(listed.api)
          return error("model #{model} uses an API Finn does not speak", kind: Protocol.KIND_INVALID)
        end

        endpoint = try endpoint_of(options, provider, listed.api)
        url = found.base_url
        if listed.api != "openai"
          url = Providers.model_url(found.base_url, listed.api_url)
        end

        for make in option_list(found.at)
          next if url == found.base_url

          endpoint = endpoint.with(provider: make.call(listed.api, url).provider)
        end

        return ok(some(endpoint))
      end
    end
  end

  ok(none)
end

# A `PATCH` to `provider` keeps the model API in use when the provider speaks it, else takes the provider's own.
def switched_endpoint(options: Config.Options, provider: String, now: String) -> Result[SessionActor.Endpoint]
  if not options.providers.has_key?(provider)
    return error("unknown provider #{provider}: one of #{options.providers.keys.join(", ")}")
  end

  found = options.providers[provider]
  api = found.api
  if found.apis.has_key?(now)
    api = now
  end

  endpoint_of(options, provider, api)
end

# A session's own refresh when the API makes one per session, else the API's.
def refresh_of(api: Config.ModelApi) -> Optional[Fn[Result[LLM.Provider]]]
  for make in option_list(api.renewer)
    return some(make.call())
  end

  api.refresh
end

def if_local(api: Config.ModelApi, url: String) -> String
  return "" if not api.local

  url
end

def summary_of(options: Config.Options, header: Store.Header) -> Protocol.SessionSummary
  chosen = chosen_of(options, header)
  Protocol.SessionSummary(
    id: header.id,
    parent: header.parent,
    cwd: header.cwd,
    model: header.model,
    api: chosen.api,
    provider: some(chosen.provider),
  )
end

# In the order they were made, not loaded yet. A file whose first line is not a session is left out, with a warning.
def load_sessions(options: Config.Options, store: Store.Port) -> List[Entry]
  files: List[Store.Ref] = []
  case Store.all(store, folder(options))
    ok(found) -> files = found
    error(e) -> Logger.warning("sessions not listed: #{e.message}")
  end

  listed: List[Listed] = []
  for file in files
    case Store.header(file)
      ok(header) -> listed = listed.push(Listed(file: file, header: header))
      error(e) -> Logger.warning("session #{file.path.split("/").last} not listed: #{e.message}")
    end
  end

  ids = listed.map { |one| one.header.id }
  kept: List[Listed] = []
  for one in listed
    orphan = false
    for parent in option_list(one.header.parent)
      if not ids.include?(parent)
        orphan = true
        Logger.warning("orphan child session #{one.header.id} (parent #{parent} is gone): removing")
        case Store.remove(one.file)
          ok(_) -> nil
          error(e) -> Logger.warning("orphan child session #{one.header.id} was not removed: #{e.message}")
        end
      end
    end

    if not orphan
      kept = kept.push(one)
    end
  end

  sorted = kept.sort_by { |one| one.header.id }.sort_by { |one| one.header.created_ms }
  sorted.map { |one|
    Entry(summary: summary_of(options, one.header), header: one.header, file: one.file, session: none)
  }
end

# `AGENTS.md` goes to the model only when it is a regular file inside the folder: a link out of it could be any file.
def system_of(options: Config.Options, root: String) -> String
  system = Prompt.system_prompt(root)
  options.registry.map { |served| Extensions.prompt(served.registry, system) }.unwrap_or(system)
end

def before_of(options: Config.Options, header: Store.Header) -> Optional[Spec.Before]
  for served in option_list(options.registry)
    return Extensions.before(served.registry, header.id, header.parent)
  end

  none
end

def wrap_of(options: Config.Options) -> Optional[Fn[String, Spec.Run, Spec.Run]]
  for served in option_list(options.registry)
    return Extensions.wrap(served.registry)
  end

  none
end

# The profiles of a session in `root`: the built-in ones, the user's, and a trusted project's.
def profiles_of(options: Config.Options, root: String) -> Profiles.Loaded
  Profiles.load(Profiles.user_folder(options.env), root, trusted?(options, root))
end

# The problems of the user's profiles, once at the start: the files skipped and those that do not load.
def warn_profiles(options: Config.Options) -> Void
  loaded = Profiles.load(Profiles.user_folder(options.env), "", false)
  for warning in loaded.warnings
    Logger.warning(warning.text)
  end

  for name in loaded.broken.keys.sort
    Logger.warning(loaded.broken[name])
  end
end

def new_prompt(options: Config.Options, root: String) -> Store.Prompt
  Store.Prompt(
    base: system_of(options, root),
    catalog: skill_catalog(options, root),
    skill_config: skill_config(options, root),
  )
end

def skill_catalog(options: Config.Options, root: String) -> String
  options.registry.map { |r| Extensions.skill_catalog(r, place_of(options, root)) }.unwrap_or("")
end

def assembled(prompt: Store.Prompt) -> String
  return prompt.base if prompt.catalog.empty?

  "#{prompt.base}\n#{prompt.catalog}"
end

# The file of the session `id`, from the registry entries.
def file_of(sessions: Sessions, id: String) -> Result[Store.Ref]
  found = (try entries(sessions)).select { |entry| entry.summary.id == id }
  return error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND) if found.empty?

  ok(found[0].file)
end

# The names of the skills a session with `catalog` has.
def skill_names(options: Config.Options, root: String, catalog: String) -> List[String]
  place = place_of(options, root)
  found = Skills.discover(place.root, place.home, place.trusted, place.docs, place.skill_user, place.skill_project)
  Skills.restrict(found.skills, catalog).map { |skill| skill.name }
end

def skill_config(options: Config.Options, root: String) -> String
  place = place_of(options, root)
  JSON.encode(
    JSON.array([
      JSON.from(place.home),
      JSON.from(place.trusted),
      JSON.from(place.skill_user),
      JSON.from(place.skill_project),
    ]),
  )
end

# What a reload gives the session in `root`: the system prompt of a new session there (`AGENTS.md` and the skills read
# again) with its extensions and its approval, under the options of now.
def reopened(options: Config.Options, root: String) -> Result[SessionActor.Reopened]
  now = Config.now(options)
  prompt = new_prompt(now, root)
  approver = try approver_of(now, root)
  builtins = builtins_of(now, root, prompt.catalog)
  warnings = builtins.flat_map { |b| b.warnings }

  ok(
    SessionActor.Reopened(
      system: assembled(prompt),
      prompt: prompt,
      builtins: builtins,
      approver: approver,
      skills: skill_names(now, root, prompt.catalog),
      warnings: warnings,
    ),
  )
end

def builtins_of(options: Config.Options, root: String, catalog: String) -> List[Extensions.Opened]
  options.registry.map { |r| Extensions.open(r, place_of(options, root), catalog) }.unwrap_or([])
end

def late_of(options: Config.Options) -> Optional[Fn[String, List[Tools.Tool]]]
  for registry in option_list(options.registry)
    return Extensions.late_tools(registry)
  end

  none
end

# The tools that come later, with the subagents of a session in `root` on `provider` with `model` after them: read
# again on every turn, past the tools that come later. A child has no children, so it keeps only the tools it had.
# A deliverable a child saves goes to the parent session's artifact store (`saving`), the same store
# `read_tool_output` reads back from.
def agents_late(
  existing: Optional[Fn[String, List[Tools.Tool]]],
  options: Config.Options,
  root: String,
  provider: String,
  model: String,
  parent: Optional[String],
  tables: AgentTables,
  saving: Agents.Saving,
) -> Optional[Fn[String, List[Tools.Tool]]]
  for _ in option_list(parent)
    return existing
  end

  roster = -> { agent_roster(options, root, provider, model) }
  limits = Agents.Limits(max: options.subagents_max, timeout_ms: options.subagent_timeout_ms)
  with_agents = ->(_root: String) {
    Agents.tools(
      roster,
      limits,
      tables.turns,
      tables.wakes,
      tables.names,
      tables.locks,
      saving,
      options.trusted,
      some(tables.resuming),
    )
  }

  case existing
    some(given) -> some(->(dir: String) { given.call(dir) + with_agents.call(dir) })
    none -> some(with_agents)
  end
end

# The profiles a subagent of a session on `provider` with `model` in `root` may run: those whose provider is set up,
# with the provider and model they would take (a project's never crosses providers, as `profiled` keeps it). The
# others are left out with a warning.
def agent_roster(options: Config.Options, root: String, provider: String, model: String) -> List[Agents.Profile]
  out: List[Agents.Profile] = []
  for profile in profiles_of(options, root).profiles
    endpoint = agent_endpoint(profile, provider, model)
    if options.providers.has_key?(endpoint.provider)
      out = out.push(endpoint)
    else
      Logger.warning("subagents: the profile #{profile.name} needs #{endpoint.provider}, which is not set up")
    end
  end

  out
end

# The provider and model of `profile` on a session on `provider` with `model`, as `profiled` in actor.agc applies
# them: `PROVIDER/NAME` moves to that provider when the profile may cross providers, else the whole text is the model
# on the session's.
def agent_endpoint(profile: Profiles.Profile, provider: String, model: String) -> Agents.Profile
  name = provider
  decided = model
  if not profile.model.empty?
    decided = profile.model
    for at in option_list(profile.model.index_of("/"))
      if profile.source != Profiles.PROJECT
        name = profile.model.slice(0, at)
        decided = profile.model.slice(at + 1, profile.model.length - at - 1)
      end
    end
  end

  Agents.Profile(name: profile.name, description: profile.description, provider: name, model: decided)
end

def place_of(options: Config.Options, root: String) -> Extensions.Place
  Extensions.Place(
    root: root,
    home: options.home,
    trusted: trusted?(options, root),
    docs: options.docs,
    skill_user: options.skill_user,
    skill_project: options.skill_project,
  )
end

# A session folder under a trusted folder (`Config.trusted_folders`), whose own skills and all of whose rules count
# (elsewhere only the project's deny rules).
def trusted?(options: Config.Options, root: String) -> Bool = Sandbox.trusted?(options.trusted, root)

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end

# The deny rules of `read_file` for a session in `root`, on paths relative to it.
def hidden_rule(sessions: Sessions, root: String) -> Result[Optional[Fn[String, Bool]]]
  found = try approver_of(Config.applied(sessions.options), root)
  ok(found.map { |approver| approver.hidden })
end

# The approval of a session in `root`, when the server has one; one that cannot open (a broken project file) is an
# invalid request.
def approver_of(options: Config.Options, root: String) -> Result[Optional[Extensions.Approver]]
  for served in option_list(options.registry)
    case Extensions.approver(served, place_of(options, root))
      ok(approver) -> return ok(approver)
      error(e) -> return error(e.message, kind: Protocol.KIND_INVALID)
    end
  end

  ok(none)
end

# A deny rule of `read_file` hides its files from `glob` and `grep` too.
def opened(context: Tools.Context, approver: Optional[Extensions.Approver], at: Address[Msg]) -> Opened
  case approver
    some(a) -> Opened(context: context.with(hidden: some(a.hidden)), approver: approver, registry: at)
    none -> Opened(context: context, approver: none, registry: at)
  end
end

def catalog_provider(given: String, provider: LLM.Provider) -> String
  return given if not given.empty?
  return "anthropic" if provider.name == "anthropic"

  "openai"
end

def entries(sessions: Sessions) -> Result[List[Entry]]
  Actor.call(sessions.registry.address, CALL_MS) do |reply| Msg.List(reply) end
end

# The addresses of the sessions that are loaded.
def loaded(all: List[Entry]) -> List[Address[SessionActor.Msg]]
  all.flat_map { |entry| option_list(entry.session).map { |session| session.address } }
end

# The loaded top-level sessions that have loaded children, with those children: the disconnect sweep asks for them
# and then prunes and stops them itself, so the registry never calls a session. One pass over the sessions finds
# the children of all.
def unattended(registry: Registry) -> List[Unattended]
  kids: Map[String, List[LoadedChild]] = {}
  for entry in registry.sessions
    for parent in option_list(entry.header.parent)
      for session in option_list(entry.session)
        found = LoadedChild(id: entry.summary.id, address: session.address)
        kids = kids.put(parent, kids.get(parent).unwrap_or([]).push(found))
      end
    end
  end

  groups: List[Unattended] = []
  for entry in registry.sessions
    for session in option_list(entry.session)
      for children in option_list(kids.get(entry.summary.id))
        groups = groups.push(Unattended(parent: session.address, children: children))
      end
    end
  end

  groups
end

def find(sessions: Sessions, id: String) -> Result[Address[SessionActor.Msg]] = find_at(sessions.registry.address, id)

def find_at(at: Address[Msg], id: String) -> Result[Address[SessionActor.Msg]]
  found: Result[Result[Found]] = Actor.call(at, CALL_MS) do |reply| Msg.Find(id, reply) end
  resolve_found(found, id)
end

## The address of the session that started `job`, for its note. The record of the job is read after the address: a delete
## forgets the jobs first, so a record that is still there says that no later session took the id.
def find_owner(
  at: Address[Msg],
  jobs: Optional[Spec.Jobs],
  id: String,
  job: String,
) -> Result[Address[SessionActor.Msg]]
  port = try jobs.to_result("background jobs unavailable")
  address = try find_at(at, id)
  _ = try port.info.call(id, job)
  ok(address)
end

## The address `found` resolved to: ready at once, or the channel that gets it once its load ends.
def resolve_found(found: Result[Result[Found]], id: String) -> Result[Address[SessionActor.Msg]]
  case try try found
    Found.Ready(address) -> ok(address)
    Found.Loading(loaded) ->
      case loaded.recv(LOAD_MS)
        ok(address) -> address
        error(_) -> error("session #{id} is still loading", kind: Protocol.KIND_SESSION_UNAVAILABLE)
      end
  end
end

def created_at(
  at: Address[Msg],
  options: Config.Options,
  request: Protocol.NewSession,
  parent: Optional[String],
  profile_wins: Bool,
  ceiling: Optional[String] = none,
  parent_at: Optional[Address[SessionActor.Msg]] = none,
  retain: Bool = false,
) -> Result[Made]
  created: Result[Result[Made]] = Actor.call(at, CALL_MS) do |reply|
    Msg.Create(request, parent, ceiling, parent_at, retain, reply)
  end

  made = try try created
  id = made.id
  if made.existed
    # A session that exists is not changed, and one with another profile than the request names is refused, so
    # no one gets a wider tool set than they asked for.
    for name in option_list(request.profile)
      current = (try SessionActor.snapshot(try find_at(at, id))).profile.map { |p| p.name }
      if current != some(name)
        return error("session #{id} exists with another profile", kind: Protocol.KIND_SESSION_EXISTS)
      end
    end

    return ok(made)
  end

  for name in option_list(request.profile)
    address = try find_at(at, id)
    found = try Profiles.find(profiles_of(options, (try SessionActor.snapshot(address)).cwd), name)
    if not found.model.empty? or not found.thinking.empty?
      # A model or provider of the request wins over the profile's, unless it is what the parent gave: then the
      # profile decides.
      change = Protocol.UpdateSession(profile: some(name), provider: request.provider, model: request.model)
      if profile_wins
        change = Protocol.UpdateSession(profile: some(name))
      end

      try SessionActor.update(address, change)
    end
  end

  ok(made)
end

# The children of the session `id`.
def children(all: List[Entry], id: String) -> List[Entry] = all.select { |entry| entry.header.parent == some(id) }

# The profile stored in the header of the session `parent`, for the ceiling of a child that loads from its file.
# New children do not use it: `child_created` passes the parent's effective profile at creation (a `PATCH` before
# then counts), and the ceiling stays a snapshot afterwards. A parent that is gone leaves no ceiling, which cannot
# happen for a live child: its delete takes its children.
def ceiling_of(sessions: List[Entry], parent: Optional[String]) -> Optional[String]
  for id in option_list(parent)
    for entry in sessions.select { |e| e.summary.id == id }
      return entry.header.profile
    end
  end

  none
end

# The handle of the session of `header` on itself and its children (`Core.Host`), through the registry at `at`.
def host_of(at: Address[Msg], options: Config.Options, header: Store.Header) -> Extensions.Host
  reach = Reach(at: at, session: header.id, jobs: options.jobs, parent: header.parent)
  Extensions.Host(
    create: ->(child: Extensions.NewChild) { child_created(at, options, header, child) },
    send: ->(id: String, text: String) { host_send(reach, id, text) },
    steer: some(
      ->(id: String, text: String, expected: String) {
        kept_by(reach, id, SessionActor.steer(try admitted_child(reach, id), text, expected))
      },
    ),
    stop: ->(id: String) { host_stop(reach, id, none) },
    stop_turn: some(->(id: String, turn: String) { host_stop(reach, id, some(turn)) }),
    delete: ->(id: String) { host_delete(reach, id) },
    snapshot: ->(id: String) { host_snapshot(reach, id) },
    watch: ->(id: String, names: List[String], handler: Fn[Extensions.Seen, Void]) {
      host_watch(reach, id, names, handler)
    },
    retained: -> { retained_of(reach) },
    wake: some(->(id: String, text: String, source: String) { host_wake(reach, id, text, source) }),
    answer: some(
      ->(id: String, child: String, turn: String, text: String) { host_answer(reach, id, child, turn, text) },
    ),
  )
end

# A wake of the session itself or its parent, with the source it was given (a job's end note: `job:ID`); other ids
# are refused, as `host_send` refuses them.
def host_wake(reach: Reach, id: String, text: String, source: String) -> Result[Protocol.MessageAccepted]
  if id == reach.session
    if source.start_with?(JOB_SOURCE)
      job = source.slice(JOB_SOURCE.length, source.length - JOB_SOURCE.length)
      return SessionActor.wake(try find_owner(reach.at, reach.jobs, id, job), text, source)
    end

    return SessionActor.wake(try find_at(reach.at, id), text, source)
  end

  for parent in option_list(reach.parent)
    return SessionActor.wake(try find_at(reach.at, id), text, source) if id == parent
  end

  error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND)
end

# The answer of a child of this session, which wakes the session itself; other ids are refused as not found.
def host_answer(
  reach: Reach,
  id: String,
  child: String,
  turn: String,
  text: String,
) -> Result[Protocol.MessageAccepted]
  return error("no session #{id}", kind: Protocol.KIND_SESSION_NOT_FOUND) if id != reach.session

  SessionActor.child_answer(try find_at(reach.at, id), child, turn, text)
end

## The ids of the session's retained subagents, oldest first: the persisted children that stay after a restart.
## Any other session has none to list, as if it did not exist.
def retained_of(reach: Reach) -> Result[List[String]]
  all: Result[List[Entry]] = Actor.call(reach.at, CALL_MS) do |reply| Msg.List(reply) end
  ok(
    (try all)
      .select { |entry| entry.header.parent == some(reach.session) and entry.header.retained }
      .sort_by { |entry| entry.header.created_ms }
      .map { |entry| entry.summary.id },
  )
end

# A child on the parent's provider and model, unless the request names a provider; with no profile, on the
# parent's. It works in the parent's folder, in `cwd` when named, or in a managed worktree (`worktree`, never both);
# either choice never widens it past the parent (a confined parent keeps its folder, and an untrusted folder never
# moves under a trusted one). The ceiling is the parent's effective profile now (a `PATCH` before this call counts);
# it stays a snapshot, so a later change of the parent leaves this child alone. A child has no children.
def child_created(
  at: Address[Msg],
  options: Config.Options,
  header: Store.Header,
  child: Extensions.NewChild,
) -> Result[String]
  return error("a child session cannot start sessions", kind: Protocol.KIND_INVALID) if header.parent.some?

  try disconnect_check(at, header.id)
  parent = try SessionActor.snapshot(try find_at(at, header.id))
  profile = child.profile
  if profile.none?
    for shown in option_list(parent.profile)
      profile = some(shown.name)
    end
  end

  placed = try Worktree.resolve_child(
    options.trusted,
    header.cwd,
    parent.confine,
    header.id,
    child.cwd,
    child.worktree,
    options.env,
  )

  request = Protocol.NewSession(cwd: placed.root, model: child.model, provider: child.provider, profile: profile)
  if child.provider.none?
    request = request.with(provider: some(parent.provider), model: some(child.model.unwrap_or(parent.model)))
  end

  ceiling = some(parent.profile.map { |shown| shown.name }.unwrap_or(Profiles.DEFAULT))
  parent_address = try find_at(at, header.id)
  retain = child.retain.unwrap_or(false)
  id = (try created_at(at, options, request, some(header.id), true, ceiling, some(parent_address), retain)).id
  # The confinement of the file tools is a setting of the session, like the fork's: the child inherits the parent's
  # effective confinement now (a `PATCH` before this call counts), never the server's default, and a child that is
  # not as confined as its parent must not stay.
  if parent.confine != options.confine_files
    case SessionActor.update(try find_at(at, id), Protocol.UpdateSession(confine: some(parent.confine)))
      ok(_) -> nil
      error(e) ->
        deleted: Result[Result[Void]] = Actor.call(at, CALL_MS) do |reply| Msg.Delete(id, reply) end
        case deleted
          ok(inner) ->
            case inner
              ok(_) -> nil
              error(d) ->
                Logger.warning("child session #{id} is not deleted after a confinement update failure: #{d.message}")
            end

          error(d) ->
            Logger.warning("child session #{id} is not deleted after a confinement update failure: #{d.message}")
        end

        return error(e.message, kind: e.kind)
    end
  end

  ok(id)
end

# A message to the session itself wakes it, with `child:ID` when its host is a child's and `extension` otherwise;
# a child wakes its parent the same way, with its own id. One to a child is sent as a user's is.
def host_send(reach: Reach, id: String, text: String) -> Result[Protocol.MessageAccepted]
  if id == reach.session
    source = "extension"
    for _parent in option_list(reach.parent)
      source = "child:#{reach.session}"
    end

    return SessionActor.wake(try find_at(reach.at, id), text, source)
  end

  for parent in option_list(reach.parent)
    return SessionActor.wake(try find_at(reach.at, id), text, "child:#{reach.session}") if id == parent
  end

  kept_by(reach, id, SessionActor.send(try admitted_child(reach, id), text))
end

# The child `id` of this session, ready for a message: refused past the disconnect grace, running or idle (an idle
# child would start a turn, and the next sweep would stop a running one with the text), and confined as its parent
# is. The check runs first, so a refused send changes nothing.
def admitted_child(reach: Reach, id: String) -> Result[Address[SessionActor.Msg]]
  child = try child_at(reach, id)
  try disconnect_check(reach.at, reach.session)
  parent = try SessionActor.snapshot(try find_at(reach.at, reach.session))
  if parent.confine and not (try SessionActor.snapshot(child)).confine
    try SessionActor.update(child, Protocol.UpdateSession(confine: some(true)))
  end

  ok(child)
end

# What a send or steer to the child `id` answered; one that reached a turn of it keeps the child for the detached
# work that sent it, so a refused or failed one, or a steer the child refused, keeps nothing.
def kept_by(reach: Reach, id: String, sent: Result[Protocol.MessageAccepted]) -> Result[Protocol.MessageAccepted]
  accepted = try sent
  if not accepted.turn_id.empty?
    try SessionActor.detached_child(try find_at(reach.at, reach.session), id, accepted.turn_id)
  end

  ok(accepted)
end

## The disconnect refusal of starting or resuming a subagent of `id`: past the disconnect grace
## (`FINN_DISCONNECT_GRACE_MS`) no client has been attached to it, so no new subagent turn starts until one
## reconnects. A session that cannot be found is left to the caller's own refusal. The kind is the closest the
## protocol has (a client retrying now still finds no client attached); the message names the disconnect.
def disconnect_check(at: Address[Msg], id: String) -> Result[Void]
  case find_at(at, id)
    ok(address) ->
      if SessionActor.beyond_grace(address)
        error(
          "no client has been attached to this session past the disconnect grace " +
          "(FINN_DISCONNECT_GRACE_MS); reconnect to start a subagent or send to one",
          kind: Protocol.KIND_SESSION_BUSY,
        )
      else
        ok()
      end

    error(_) -> ok()
  end
end

def host_stop(reach: Reach, id: String, turn: Optional[String]) -> Result[Bool]
  SessionActor.stop(try child_at(reach, id), turn)
end

# A child's turn stops first: a session with a running turn is not deleted. An unloaded child is deleted directly
# without loading its actor, so a retained child whose folder is gone can still be removed.
def host_delete(reach: Reach, id: String) -> Result[Void]
  deleted: Result[Result[Void]] = Actor.call(reach.at, CALL_MS) do |reply|
    Msg.DeleteChild(reach.session, id, reply)
  end

  try try deleted
  case find_at(reach.at, reach.session)
    ok(parent) -> SessionActor.child_gone(parent, id)
    error(_) -> nil
  end

  ok()
end

def host_snapshot(reach: Reach, id: String) -> Result[Protocol.Session]
  SessionActor.snapshot(try own_or_child(reach, id))
end

def host_watch(reach: Reach, id: String, names: List[String], handler: Fn[Extensions.Seen, Void]) -> Result[Void]
  SessionActor.watch(try own_or_child(reach, id), names, handler)
end

def own_or_child(reach: Reach, id: String) -> Result[Address[SessionActor.Msg]]
  return find_at(reach.at, id) if id == reach.session

  child_at(reach, id)
end

# Another session than a child of the host's is not found, as if it did not exist. Reaching a child also
# re-attaches it to its parent: a restart drops the cached parent actor, so the reopened child forwards its
# events and approvals to the same parent identity and authority again before the call runs.
def child_at(reach: Reach, id: String) -> Result[Address[SessionActor.Msg]]
  child = try child_loaded(reach, id)

  # The parent is loaded whenever one of its tools reaches a child; a parent gone since leaves the child alone.
  case find_at(reach.at, reach.session)
    ok(parent) -> SessionActor.adopted(child, parent)
    error(_) -> nil
  end

  ok(child)
end

def child_loaded(reach: Reach, id: String) -> Result[Address[SessionActor.Msg]]
  found: Result[Result[Found]] = Actor.call(reach.at, CALL_MS) do |reply| Msg.FindChild(reach.session, id, reply) end
  resolve_found(found, id)
end

def reloaded(sessions: Sessions) -> Result[Protocol.Reloaded]
  config = Config.reload(sessions.options)
  extensions: List[String] = []
  warnings: List[String] = []
  for step in sessions.options.reloads
    case step.call()
      ok(said) if said != "" -> extensions = extensions.push(said)
      ok(_) -> nil
      error(e) -> warnings = warnings.push("extensions: #{e.message}")
    end
  end

  added: List[String] = []
  removed: List[String] = []
  running = loaded(try entries(sessions))
  for address in running
    case SessionActor.reload(address)
      ok(found) ->
        added = (added + found.added).uniq
        removed = (removed + found.removed).uniq
        warnings = (warnings + found.warnings).uniq
      error(e) -> warnings = (warnings + ["session: #{e.message}"]).uniq
    end
  end

  if config.config.start_with?("kept")
    warnings = warnings.push("config: #{config.config}")
  end

  for live in option_list(sessions.options.live)
    for found in option_list(Config.current(live))
      warnings = warnings + found.notes
    end
  end

  for warning in warnings
    Logger.warning("reload: #{warning}")
  end

  ok(
    Protocol.Reloaded(
      skills_added: added.sort,
      skills_removed: removed.sort,
      config: config.config,
      extensions: extensions,
      sessions: running.size,
      warnings: warnings,
      rules: config.rules,
      approvals: config.asking,
    ),
  )
end
