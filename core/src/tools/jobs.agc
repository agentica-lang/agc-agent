## Background jobs: a `bash` command started with `background: true` runs in its own process group, in the session
## folder, with its output in a file of the jobs folder (`<dir>/<session>/<job>.out`, beside a `<job>.json` record of
## it). One actor of the server owns them all, by session id: a job outlives the turn and the client that started it,
## and stopping the actor (the server stops) kills every running job's process group. A job a restart finds recorded
## as running is `lost`, its output kept. A watcher task owns each process and tells the session through the `notify`
## of its start when it ends; the actor only records the end and settles the waiters.
##
## The end of a job is told exactly once across restarts, by a persisted flag: the record a watcher completes says
## `notified: false` on disk, the wake marks it true, and a startup scan re-tells the `exited` ones still false (the
## session wakes it through the notifier `Sessions.start` attaches, in a task of its own). A wake refused while the
## session is busy goes to this actor's pending queue and is retried with backoff while it stays busy, so no
## restart is needed; a note refused for another reason is dropped (and logged) and stays unnotified for the next
## startup. The session deduplicates a repeated wake by job id, and the record of every acceptance (queued,
## parked, or the turn it starts) rebuilds that receipt on a load, so a retry or a startup re-tell after a crash
## still lands once.
##
## A command that leaves its process group (`setsid`) escapes `kill`, a timeout and the cleanup at its leader's exit,
## as it escapes a normal `bash` timeout: nothing can signal a group it is no longer in.

import Protocol from "pkg/protocol/protocol"
import Actor from "std/actor"
import Logger from "std/logger"
import Shell from "shell"
import Spec from "spec"

CALL_MS = 5000
## The characters one `output` call answers with at most: the budget `Spec.output` caps every tool result at. The
## payload budget reserves the offset footer's exact length first (see `job_output`), so the continuation offset
## is never cut away by that cap.
OUTPUT_BUDGET = Spec.MAX_OUTPUT_CHARS
CHUNK_BYTES = 65536
## The lines and bytes of a job's output that its end note and a finished `wait` carry.
NOTE_LINES = 10
NOTE_BYTES = 4000
WAIT_CHUNK_MS = 5000
## The grace the surviving members of a job's group get (a TERM, then the KILL) once its leader ended, before the
## end is recorded: bounded, and the settle the completion waits for.
GRACE_MS = 100
## Tries of the watcher to record its end and to deliver its note, and the pause between them.
NOTIFY_TRIES = 3
## Consecutive pending retries refused as unavailable before a note is dropped (busy retries stay unbounded).
UNAVAILABLE_TRIES = 5
RETRY_MS = 100
## The longest pause between pending-delivery retries.
MAX_BACKOFF_MS = 1000
## The completed records one session keeps resident (the oldest leave the index; their files stay, and `output`
## still reads them), the jobs one `list` shows, and the command characters one list line shows.
MAX_COMPLETED = 100
LIST_MAX = 50
COMMAND_MAX = 200
## The bytes one page of output holds at most.
PAGE_MAX = 1_048_576
## The bytes of a UTF-8 character that a cut can leave on one side, at most.
CUT_MAX = 3

NAME = "job"

## The input of the `job` tool: an action, and what it acts on.
struct JobArgs
  action: String
  id: Optional[String] = none
  offset: Optional[Int] = none
  timeout_ms: Optional[Int] = none
end

type Ref = Actor.Ref[Board, Msg]

## Starts the jobs actor over `dir`, marking the jobs a previous run left `running` as lost (their output files stay)
## and reserving the id of every `job-N` file found, meta or orphan output alike. `grace_ms` is the cleanup grace of
## a job's group after its leader ended (the server takes the default; a test widens it so its own kill is the only
## thing that can end the group), and `told` gets a session and a job id once that job's record is on disk as
## notified (a test watches the flag this way instead of polling the file). `changed` gets the session, its folder and
## the job when one starts and when it ends, also with its session; it runs in the actor, so it must not wait.
def start(
  dir: String,
  grace_ms: Int = GRACE_MS,
  told: Optional[Fn[String, String, Void]] = none,
  changed: Optional[Fn[String, String, Spec.JobInfo, Void]] = none,
) -> Ref
  found = scan(dir).with(grace_ms: grace_ms, told: told, changed: changed)
  Actor.start(Actor.Behaviour(init: -> { found }, handle: &handled, terminate: some(&terminate)))
end

## Gives the actor the notifier of a startup: `Fn[session, job id, text, Result]` wakes that session. Jobs found
## `exited` and not yet notified are told again, in a task of the actor's own (a wake may load a session, which
## must not hold the actor up), each once: a successful tell marks its record notified on disk.
def attach(ref: Ref, notifier: Fn[String, String, String, Result[Void]]) -> Void
  _ = Actor.cast(ref.address, Msg.Attach(notifier), CALL_MS)
end

## The port of `ref` over `dir`, as a session's context carries it. Every call checks its session id first: a bad
## one is refused here, before any path is built from it.
def handle(ref: Ref, dir: String) -> Spec.Jobs
  Spec.Jobs(
    start: ->(s: Spec.JobStart) { checked_start(ref, s) },
    list: ->(session: String) { checked_list(ref, session) },
    output: ->(session: String, id: String, offset: Optional[Int]) { job_output(dir, session, id, offset) },
    info: ->(session: String, id: String) { job_info(ref, dir, session, id) },
    page: ->(session: String, id: String, read: Spec.PageRead) { job_page(dir, session, id, read) },
    wait: ->(session: String, id: String, ms: Int) { checked_wait(ref, dir, session, id, ms) },
    kill: ->(session: String, id: String) { checked_kill(ref, session, id) },
    forget: ->(session: String) { checked_forget(ref, session) },
    close: ->(sessions: List[String]) { _ = Actor.cast(ref.address, Msg.Close(sessions), CALL_MS) },
    reopen: ->(sessions: List[String]) { _ = Actor.cast(ref.address, Msg.Reopen(sessions), CALL_MS) },
    stop_all: -> { stop(ref) },
  )
end

def stop(ref: Ref) -> Void
  _ = Actor.stop(ref, CALL_MS)
end

## The `job` tool: list a session's jobs, read one's output (its tail, or from a byte offset), wait for one to end
## (at most `timeout_ms`, with the limits of a normal `bash` call; timing out leaves it running), or kill one's whole
## process group.
def job(ctx: Spec.Context, input: JSON.Value) -> Result[String]
  args = try Spec.args(input, JobArgs.codec)
  jobs = try Spec.jobs_of(ctx)
  session = try Spec.session_of(ctx)

  case args.action
    "list" ->
      listed = try jobs.list.call(session)
      return ok("no background jobs") if listed.total == 0

      text = listed.infos.map { |info| line(info, Time.now_ms) }.join("\n")
      if listed.infos.size < listed.total
        return ok("#{text}\n[showing the most recent #{listed.infos.size} of #{listed.total} jobs]")
      end

      ok(text)
    "output" -> jobs.output.call(session, try need_id(args), args.offset)
    "wait" ->
      timeout_ms = args.timeout_ms.unwrap_or(Shell.DEFAULT_TIMEOUT_MS)
      if timeout_ms < 1 or timeout_ms > Shell.MAX_TIMEOUT_MS
        return error("timeout_ms must be from 1 to #{Shell.MAX_TIMEOUT_MS}")
      end

      jobs.wait.call(session, try need_id(args), timeout_ms)
    "kill" -> jobs.kill.call(session, try need_id(args))
    _ -> error("unknown action #{args.action.inspect}: use list, output, wait or kill")
  end
end

def job_target(_ctx: Spec.Context, input: JSON.Value) -> Result[String]
  args = try Spec.args(input, JobArgs.codec)
  ok(args.id.unwrap_or(args.action))
end

private

struct Meta
  id: String
  command: String
  state: String
  status: String
  started_ms: Int
  ended_ms: Int
  notified: Bool = false
  lost_ms: Int = 0
end

struct Record
  session: String
  ## The session folder, known only to the run that started the job.
  root: String = ""
  id: String
  command: String
  started_ms: Int
  state: String
  status: String
  ended_ms: Optional[Int] = none
  lost_ms: Optional[Int] = none
  timeout_ms: Optional[Int] = none
  notified: Bool = false
  kill_requested: Bool = false
  leader_gone: Bool = false
  ## The leader's pid (its process group's id), captured at the start: once the leader is reaped the process
  ## handle no longer signals its group, but the group is still addressable by this pid.
  pid: Int = 0
  process: Optional[Process] = none
  waiters: List[Waiter] = []
end

struct Waiter
  token: Int
  channel: Channel[Result[Spec.JobInfo]]
end

## What a `wait` registration answers with: the job if it already ended, else the channel its end comes on.
struct Seat
  info: Optional[Spec.JobInfo] = none
  token: Int = 0
  channel: Optional[Channel[Result[Spec.JobInfo]]] = none
end

struct Waited
  code: Int
  timed_out: Bool
end

struct Watch
  at: Address[Msg]
  dir: String
  grace_ms: Int
  session: String
  id: String
  process: Process
  pid: Int
  out_path: String
  started_mono: Int
  timeout_ms: Optional[Int]
  notify: Fn[String, String, Result[Void]]
end

struct Replay
  at: Address[Msg]
  dir: String
  records: List[Record]
  notifier: Fn[String, String, String, Result[Void]]
end

## A delivery that was refused (the session busy) and is retried by the actor until it is accepted: the note,
## and the notify that delivers it. Keyed by (session, id) in the queue, so it is never queued twice.
struct PendingNote
  session: String
  id: String
  text: String
  notify: Fn[String, String, Result[Void]]
  ## Consecutive pending retries refused as unavailable (reset by a busy refusal); at `UNAVAILABLE_TRIES`
  ## the note is dropped like a permanent refusal.
  unavailable: Int = 0
end

struct RetryAt
  at: Address[Msg]
  dir: String
end

## Key the resident records by session first: a footer poll reads only that session's history.
type SessionJobs = Map[String, Record]

struct OutputFile
  path: String
  size: Int
end

struct Board
  dir: String
  jobs: Map[String, SessionJobs] = {}
  counters: Map[String, Int] = {}
  totals: Map[String, Int] = {}
  next_waiter: Int = 0
  ## The `exited` records a scan found unnotified, kept whole however the bounded resident history treats them:
  ## the startup replay owes each of them a tell, evicted from the index or not.
  awaiting: List[Record] = []
  ## Deliveries refused and retried until accepted (see `PendingNote`); `retrying` while their task runs.
  pending_notes: List[PendingNote] = []
  retrying: Bool = false
  ## The cleanup grace of a job's group once its leader ended (see `GRACE_MS`).
  grace_ms: Int = GRACE_MS
  ## Told a session and a job id once that job's record is on disk as notified (see `start`).
  told: Optional[Fn[String, String, Void]] = none
  ## The sessions that are being deleted, which start no job.
  closed: List[String] = []
  ## Told a job that started or ended, with its session and folder (see `start`).
  changed: Optional[Fn[String, String, Spec.JobInfo, Void]] = none
end

enum Msg
  Start(Spec.JobStart, Actor.Reply[Result[String]])
  List(String, Actor.Reply[Result[Spec.JobListing]])
  Info(String, String, Actor.Reply[Result[Spec.JobInfo]])
  Take(String, String, Actor.Reply[Result[Seat]])
  Leave(String, String, Int)
  Kill(String, String, Actor.Reply[Result[String]])
  Done(String, String, Waited, Actor.Reply[Result[Spec.JobInfo]])
  LeaderGone(String, String)
  Notified(String, String)
  Undelivered(PendingNote)
  Refused(String, String, Bool)
  Delivered(String, String)
  Dropped(String, String)
  PendingList(Actor.Reply[Result[List[PendingNote]]])
  RetryStopped
  Attach(Fn[String, String, String, Result[Void]])
  Forget(String, Actor.Reply[Result[Void]])
  Close(List[String])
  Reopen(List[String])
end

def handled(board: Board, msg: Msg) -> Actor.Step[Board]
  case msg
    Msg.Start(s, reply) -> Actor.continue(started(board, s, reply))
    Msg.List(session, reply) ->
      Actor.reply(reply, ok(listed(board, session)))
      Actor.continue(board)
    Msg.Take(session, id, reply) -> Actor.continue(taken(board, session, id, reply))
    Msg.Leave(session, id, token) ->
      case jobs_of(board, session).get(id)
        some(record) ->
          waiting = record.waiters.select { |w| w.token != token }
          Actor.continue(stored(board, record.with(waiters: waiting)))
        none -> Actor.continue(board)
      end

    Msg.Info(session, id, reply) ->
      case find(board, session, id)
        ok(record) -> Actor.reply(reply, ok(info_of(record)))
        error(e) -> Actor.reply(reply, error(e.message, kind: e.kind))
      end

      Actor.continue(board)
    Msg.Kill(session, id, reply) -> Actor.continue(killed(board, session, id, reply))
    Msg.Done(session, id, waited, reply) -> Actor.continue(done(board, session, id, waited, reply))
    Msg.LeaderGone(session, id) -> Actor.continue(leader_gone(board, session, id))
    Msg.Notified(session, id) -> Actor.continue(mark_notified(board, session, id))
    Msg.Undelivered(note) -> Actor.continue(undelivered(board, note))
    Msg.Refused(session, id, unavailable) -> Actor.continue(refused(board, session, id, unavailable))
    Msg.Delivered(session, id) -> Actor.continue(delivered(board, session, id))
    Msg.Dropped(session, id) -> Actor.continue(dropped(board, session, id))
    Msg.PendingList(reply) ->
      Actor.reply(reply, ok(board.pending_notes))
      Actor.continue(board)
    Msg.RetryStopped -> Actor.continue(retry_stopped(board))
    Msg.Attach(_) if board.awaiting.empty? -> Actor.continue(board)
    Msg.Attach(notifier) ->
      inbox: Channel[Msg] = Actor.inbox
      _ = Task.spawn(&replay, Replay(at: inbox.address, dir: board.dir, records: board.awaiting, notifier: notifier))
      Actor.continue(board)
    Msg.Forget(session, reply) -> Actor.continue(forgotten(board, session, reply))
    Msg.Close(sessions) -> Actor.continue(board.with(closed: board.closed + sessions))
    Msg.Reopen(sessions) -> Actor.continue(board.with(closed: board.closed.select { |id| not sessions.include?(id) }))
  end
end

def terminate(board: Board) -> Void
  running = board.jobs.keys.flat_map { |session| records(board, session) }.select { |r| r.state == "running" }
  if not running.empty?
    Logger.warning("stopping the server stops #{running.size} background job(s); killing their process groups")
  end

  for record in running
    kill_group(record)
  end
end

def started(board: Board, s: Spec.JobStart, reply: Actor.Reply[Result[String]]) -> Board
  case check_session(s.session)
    ok(_) -> nil
    error(e) ->
      Actor.reply(reply, error(e.message, kind: e.kind))
      return board
  end

  if board.closed.include?(s.session)
    Actor.reply(reply, error("cannot start the background job: the session is being deleted"))
    return board
  end

  number = board.counters.get(s.session).unwrap_or(0) + 1
  counted = board.with(counters: board.counters.put(s.session, number))
  id = "job-#{number}"
  session_dir = "#{board.dir}/#{s.session}"
  case ensure_dir(board.dir)
    ok(_) -> nil
    error(e) ->
      Actor.reply(reply, error("cannot start the background job: #{e.message}"))
      return counted
  end

  case ensure_dir(session_dir)
    ok(_) -> nil
    error(e) ->
      Actor.reply(reply, error("cannot start the background job: #{e.message}"))
      return counted
  end

  out_path = "#{session_dir}/#{id}.out"
  if File.lstat(out_path).ok?
    Actor.reply(reply, error("cannot start the background job: output path already exists"))
    return counted
  end

  options = Process.Options(chdir: s.root, pgroup: true, out: out_path, err: out_path)
  case Process.spawn("/usr/bin/env", s.words, options)
    ok(process) ->
      pid = Process.pid(process).unwrap_or(0)
      _ = Process.close_stdin(process, 1000)
      record = Record(
        session: s.session,
        root: s.root,
        id: id,
        command: s.command,
        started_ms: Time.now_ms,
        state: "running",
        status: "",
        timeout_ms: s.timeout_ms,
        pid: pid,
        process: some(process),
      )

      # The record lands on disk before the watcher exists: a job whose meta cannot be written is killed here,
      # never left running untracked (a restart would neither list nor kill it).
      case write_meta(session_dir, record)
        ok(_) -> nil
        error(e) ->
          _ = Process.signal_group(process, System.Signal.Kill)
          Process.close(process)
          Actor.reply(reply, error("cannot record the background job: #{e.message}"))
          return counted
      end

      inbox: Channel[Msg] = Actor.inbox
      _ = Task.spawn_owning(
        &watch,
        Watch(
          at: inbox.address,
          dir: board.dir,
          grace_ms: board.grace_ms,
          session: s.session,
          id: id,
          process: process,
          pid: pid,
          out_path: out_path,
          started_mono: Time.monotonic_ms,
          timeout_ms: s.timeout_ms,
          notify: s.notify,
        ),
      )

      Actor.reply(reply, ok(id))
      tell_changed(board, record)
      stored(counted, record).with(
        totals: counted.totals.put(s.session, counted.totals.get(s.session).unwrap_or(0) + 1),
      )
    error(e) ->
      Actor.reply(reply, error("cannot start the background job: #{e.message}"))
      counted
  end
end

def taken(board: Board, session: String, id: String, reply: Actor.Reply[Result[Seat]]) -> Board
  case find(board, session, id)
    ok(record) ->
      if record.state != "running"
        Actor.reply(reply, ok(Seat(info: some(info_of(record)))))
        return board
      end

      token = board.next_waiter + 1
      channel: Channel[Result[Spec.JobInfo]] = Channel.new(1)
      waiting = record.waiters.push(Waiter(token: token, channel: channel))
      Actor.reply(reply, ok(Seat(token: token, channel: some(channel))))
      stored(board, record.with(waiters: waiting)).with(next_waiter: token)
    error(e) ->
      Actor.reply(reply, error(e.message, kind: e.kind))
      board
  end
end

def killed(board: Board, session: String, id: String, reply: Actor.Reply[Result[String]]) -> Board
  case find(board, session, id)
    ok(record) ->
      if record.state != "running"
        Actor.reply(reply, ok(line(info_of(record), Time.now_ms)))
        return board
      end

      kill_group(record)
      if record.leader_gone
        # The leader already ended on its own (the watcher is in its cleanup grace): this kill changes nothing
        # about how the end reads, and must not turn a voluntary exit into a kill.
        Actor.reply(reply, ok("job #{id} already ended; its process group is ending"))
        return board
      end

      Actor.reply(reply, ok("killed job #{id}; its process group is ending"))
      stored(board, record.with(kill_requested: true))
    error(e) ->
      Actor.reply(reply, error(e.message, kind: e.kind))
      board
  end
end

## Records the end of a job: exited, persisted unnotified first (so a crash before the wake is re-told at the next
## startup), then the waiters settle and the watcher is answered with the info its note is built from.
def done(board: Board, session: String, id: String, waited: Waited, reply: Actor.Reply[Result[Spec.JobInfo]]) -> Board
  if not safe_directory?("#{board.dir}/#{session}")
    Actor.reply(reply, error("job #{id} was forgotten with its session"))
    return board
  end

  case jobs_of(board, session).get(id)
    some(record) if record.state != "running" ->
      # The watcher asks again when the answer to its first call came late.
      Actor.reply(reply, ok(info_of(record)))
      board
    some(record) ->
      ended = record.with(
        state: "exited",
        status: status_text(waited.code, waited.timed_out, record.timeout_ms, record.kill_requested),
        ended_ms: some(Time.now_ms),
        process: none,
        waiters: [],
      )

      logged(write_meta("#{board.dir}/#{session}", ended), "record the end of job #{id}")
      info = info_of(ended)
      for waiter in record.waiters
        _ = waiter.channel.send(ok(info), 0)
        waiter.channel.close
      end

      Actor.reply(reply, ok(info))
      tell_changed(board, ended)
      evict(stored(board, ended), session)
    none ->
      Actor.reply(reply, error("no such job #{id}"))
      board
  end
end

def tell_changed(board: Board, record: Record) -> Void
  for changed in option_list(board.changed)
    changed.call(record.session, record.root, info_of(record))
  end
end

## The leader ended (the watcher is about to clean its group up): from here a kill no longer counts as asked
## for, so the end reads as the exit it was.
def leader_gone(board: Board, session: String, id: String) -> Board
  case jobs_of(board, session).get(id)
    some(record) -> stored(board, record.with(leader_gone: true))
    none -> board
  end
end

## Marks a job notified on disk: its resident record when it has one, else the awaiting copy a scan kept for a
## job the bounded history already evicted. Either way it leaves `awaiting`.
def mark_notified(board: Board, session: String, id: String) -> Board
  return board if not safe_directory?("#{board.dir}/#{session}")

  remaining = board.awaiting.select { |r| not (r.session == session and r.id == id) }
  case jobs_of(board, session).get(id)
    some(record) ->
      told = record.with(notified: true)
      write_notified(board, session, told)
      stored(board, told).with(awaiting: remaining)
    none ->
      for record in board.awaiting
        if record.session == session and record.id == id
          write_notified(board, session, record.with(notified: true))
        end
      end

      board.with(awaiting: remaining)
  end
end

# Writes a job's record as notified, and tells the observer of `start` once it is on disk.
def write_notified(board: Board, session: String, record: Record) -> Void
  written = write_meta("#{board.dir}/#{session}", record)
  logged(written, "mark job #{record.id} notified")
  return if not written.ok?

  for told in option_list(board.told)
    told.call(session, record.id)
  end
end

## Queues a refused delivery for backoff retry (once per job), starting the retry task when the queue was empty.
def undelivered(board: Board, note: PendingNote) -> Board
  return board if not job_present?(board.dir, note.session, note.id)

  queued = board.pending_notes.any? { |n| n.session == note.session and n.id == note.id }
  with_note = board
  if not queued
    with_note = board.with(pending_notes: board.pending_notes.push(note))
  end

  return with_note if with_note.retrying

  inbox: Channel[Msg] = Actor.inbox
  _ = Task.spawn(&retry_loop, RetryAt(at: inbox.address, dir: board.dir))
  with_note.with(retrying: true)
end

## A queued retry was refused: an unavailable refusal counts up (see `retry_loop` for the cap), any other
## retryable one (busy) resets the count, so only consecutive unavailable refusals are bounded.
def refused(board: Board, session: String, id: String, unavailable: Bool) -> Board
  notes: List[PendingNote] = []
  for note in board.pending_notes
    if note.session == session and note.id == id
      count = 0
      if unavailable
        count = note.unavailable + 1
      end

      notes = notes.push(note.with(unavailable: count))
    else
      notes = notes.push(note)
    end
  end

  board.with(pending_notes: notes)
end

## A queued delivery landed: its note leaves the queue and its record is marked notified.
def delivered(board: Board, session: String, id: String) -> Board
  return board if not safe_directory?("#{board.dir}/#{session}")

  marked = mark_notified(board, session, id)
  marked.with(pending_notes: marked.pending_notes.select { |n| not (n.session == session and n.id == id) })
end

## A queued delivery is dropped: its note leaves the queue, but its record stays unnotified, so the next
## startup tells it again rather than the drop claiming a delivery that never landed.
def dropped(board: Board, session: String, id: String) -> Board
  board.with(pending_notes: board.pending_notes.select { |n| not (n.session == session and n.id == id) })
end

## Whether a refused delivery is worth retrying: only a session too busy (or still loading) to take the note now
## refuses it for a moment; any other refusal would refuse it forever at the retry cadence.
def retryable?(kind: String) -> Bool = kind == Protocol.KIND_SESSION_BUSY or kind == Protocol.KIND_SESSION_UNAVAILABLE

def retry_stopped(board: Board) -> Board
  return board.with(retrying: false) if board.pending_notes.empty?

  inbox: Channel[Msg] = Actor.inbox
  _ = Task.spawn(&retry_loop, RetryAt(at: inbox.address, dir: board.dir))
  board.with(retrying: true)
end

## Retries the queued deliveries with a growing pause until the queue drains (then stops, clearing `retrying`)
## or the actor is gone. Each round re-reads the queue, so a delivery queued mid-round goes out next round.
def retry_loop(r: RetryAt) -> Void
  backoff = RETRY_MS
  while true
    listed: Result[Result[List[PendingNote]]] = Actor.call(r.at, CALL_MS) do |reply| Msg.PendingList(reply) end
    queued: List[PendingNote] = []
    case listed
      ok(ok(found)) -> queued = found
      error(e) ->
        return if e.kind != "channel.timeout"

        Task.sleep(backoff)
        next
      ok(error(_)) -> return
    end

    if queued.empty?
      _ = Actor.cast(r.at, Msg.RetryStopped, CALL_MS)
      return
    end

    for note in queued
      case retry_note(r, note)
        ok(_) -> _ = Actor.cast(r.at, Msg.Delivered(note.session, note.id), CALL_MS)
        error(e) if e.kind == Protocol.KIND_SESSION_UNAVAILABLE ->
          if note.unavailable + 1 >= UNAVAILABLE_TRIES
            Logger.warning("dropping the undelivered note of job #{note.id} of #{note.session}: #{e.message}")
            _ = Actor.cast(r.at, Msg.Dropped(note.session, note.id), CALL_MS)
          else
            _ = Actor.cast(r.at, Msg.Refused(note.session, note.id, true), CALL_MS)
          end

        error(e) if retryable?(e.kind) ->
          if note.unavailable > 0
            _ = Actor.cast(r.at, Msg.Refused(note.session, note.id, false), CALL_MS)
          end

        error(e) ->
          Logger.warning("dropping the undelivered note of job #{note.id} of #{note.session}: #{e.message}")
          _ = Actor.cast(r.at, Msg.Dropped(note.session, note.id), CALL_MS)
      end
    end

    Task.sleep(backoff)
    if backoff < MAX_BACKOFF_MS
      backoff = backoff * 2
      if backoff > MAX_BACKOFF_MS
        backoff = MAX_BACKOFF_MS
      end
    end
  end
end

def retry_note(r: RetryAt, note: PendingNote) -> Result[Void]
  return error("job session was forgotten") if not job_present?(r.dir, note.session, note.id)

  note.notify.call(note.id, note.text)
end

## Forgets a session's jobs: removes their files, then kills what runs and settles their waiters with an error (a
## `wait` on a forgotten job fails rather than hanging or reporting an end that never came), and only then
## replies — the reply carries the removal's error when there is one, and a failed removal leaves the board
## untouched, so a session kept for it still has its live jobs. A session with no jobs folder is already forgotten.
## The job counter stays: the watcher of a killed job tells its end later, and in a session made anew under the same id
## that end must not be taken for the one of a new job with the same number.
def forgotten(board: Board, session: String, reply: Actor.Reply[Result[Void]]) -> Board
  removed = Path.remove("#{board.dir}/#{session}", CALL_MS)
  case removed
    ok(_) -> nil
    error(e) if e.kind == "io.not_found" -> nil
    error(e) ->
      Actor.reply(reply, error(e.message, kind: e.kind))
      return board
  end

  for record in records(board, session)
    kill_group(record)
    if record.state == "running"
      tell_changed(board, record.with(state: "exited", status: "killed", ended_ms: some(Time.now_ms)))
    end

    for waiter in record.waiters
      _ = waiter.channel.send(error("job #{record.id} was forgotten with its session"), 0)
      waiter.channel.close
    end
  end

  Actor.reply(reply, ok())
  board.with(
    jobs: without(board.jobs, session),
    totals: without(board.totals, session),
    awaiting: board.awaiting.select { |r| r.session != session },
    pending_notes: board.pending_notes.select { |n| n.session != session },
  )
end

def without[T](map: Map[String, T], key: String) -> Map[String, T]
  kept: Map[String, T] = {}
  for name in map.keys
    if name != key
      kept = kept.put(name, map.get(name).unwrap!)
    end
  end

  kept
end

## The watcher: owns the process, enforces the time limit the start gave (killing the group), cleans up whatever
## the group still holds once the leader ended, records the end with the actor, then tells the session. A record
## the stopped actor refuses leaves the job unnotified on disk, for the next startup to settle.
def watch(w: Watch) -> Void
  deadline = w.timeout_ms.map { |ms| w.started_mono + ms }
  waited = awaited(w.process, deadline)
  _ = Actor.cast(w.at, Msg.LeaderGone(w.session, w.id), CALL_MS)
  cleanup_group(w.process, w.pid, w.grace_ms)
  Process.close(w.process)
  for info in option_list(record_done(w, waited))
    note = note_text(w.id, info, last_lines(w.out_path))
    if notify_tries(w, note)
      _ = Actor.cast(w.at, Msg.Notified(w.session, w.id), CALL_MS)
    else
      _ = Actor.cast(
        w.at,
        Msg.Undelivered(PendingNote(session: w.session, id: w.id, text: note, notify: w.notify)),
        CALL_MS,
      )
    end
  end
end

## TERM the group, a bounded grace, then KILL: the leader's exit does not end what it backgrounded, and the handle
## is released (and its group unaddressable) right after this. Once the leader is reaped the handle no longer
## signals its group, so the group is also signalled by its id (the captured leader pid) with `kill`.
def cleanup_group(process: Process, pid: Int, grace_ms: Int) -> Void
  _ = Process.signal_group(process, System.Signal.Term)
  signal_pgid(pid, "TERM")
  Task.sleep(grace_ms)
  _ = Process.signal_group(process, System.Signal.Kill)
  signal_pgid(pid, "KILL")
end

def signal_pgid(pid: Int, signal: String) -> Void
  return if pid < 1

  case Process.spawn("/usr/bin/env", ["kill", "-#{signal}", "--", "-#{pid}"])
    ok(kill) -> _ = Process.wait(kill, 5000)
    error(_) -> nil
  end
end

## Replies with the recorded info, retrying only a call that timed out (the actor busy): a stopped actor answers
## at once and forever, and retrying it would only outlive the server that is stopping.
def record_done(w: Watch, waited: Waited) -> Optional[Spec.JobInfo]
  for _try in 1..NOTIFY_TRIES
    called: Result[Result[Spec.JobInfo]] = Actor.call(w.at, CALL_MS) do |reply|
      Msg.Done(w.session, w.id, waited, reply)
    end

    case called
      ok(ok(info)) -> return some(info)
      ok(error(_)) -> return none
      error(e) if e.kind == "channel.timeout" -> Task.sleep(RETRY_MS)
      error(_) -> return none
    end
  end

  none
end

# The watcher's own tries of a note: each one checks that the job is still there, so a session removed while
# its job was ending is never woken (a wake loads a session, which would bring its file back); `retry_note` refuses
# a forgotten session the same way. A `false` leaves the record unnotified, for the next startup to tell again.
def notify_tries(w: Watch, note: String) -> Bool
  for _try in 1..NOTIFY_TRIES
    return false if not job_present?(w.dir, w.session, w.id)

    case w.notify.call(w.id, note)
      ok(_) -> return true
      error(_) -> Task.sleep(RETRY_MS)
    end
  end

  false
end

## The startup replay of `attach`: tells each job that ended unnotified, marks the told ones, and leaves the rest
## for the next startup. Runs in its own task, never in the actor.
def replay(r: Replay) -> Void
  for record in r.records
    note = note_text(record.id, info_of(record), last_lines("#{r.dir}/#{record.session}/#{record.id}.out"))
    case r.notifier.call(record.session, record.id, note)
      ok(_) -> _ = Actor.cast(r.at, Msg.Notified(record.session, record.id), CALL_MS)
      error(e) ->
        Logger.warning("job #{record.id} of #{record.session} is still unnotified: #{e.message}")
        _ = Actor.cast(
          r.at,
          Msg.Undelivered(
            PendingNote(
              session: record.session,
              id: record.id,
              text: note,
              notify: ->(job: String, body: String) { r.notifier.call(record.session, job, body) },
            ),
          ),
          CALL_MS,
        )
    end
  end
end

def awaited(process: Process, deadline: Optional[Int]) -> Waited
  timed_out = false
  while true
    chunk = WAIT_CHUNK_MS
    for limit in option_list(deadline)
      if not timed_out
        remaining = limit - Time.monotonic_ms
        if remaining < 1
          _ = Process.signal_group(process, System.Signal.Kill)
          timed_out = true
        elsif remaining < chunk
          chunk = remaining
        end
      end
    end

    case Process.wait(process, chunk)
      ok(code) -> return Waited(code: code, timed_out: timed_out)
      error(_) ->
        for limit in option_list(deadline)
          if not timed_out and Time.monotonic_ms >= limit
            _ = Process.signal_group(process, System.Signal.Kill)
            timed_out = true
          end
        end
    end
  end

  Waited(code: -1, timed_out: timed_out)
end

def kill_group(record: Record) -> Void
  for process in option_list(record.process)
    _ = Process.signal_group(process, System.Signal.Kill)
  end

  signal_pgid(record.pid, "KILL")
end

def checked_start(ref: Ref, s: Spec.JobStart) -> Result[String]
  try check_session(s.session)
  start_job(ref, s)
end

def checked_list(ref: Ref, session: String) -> Result[Spec.JobListing]
  try check_session(session)
  list_jobs(ref, session)
end

def checked_wait(ref: Ref, dir: String, session: String, id: String, ms: Int) -> Result[String]
  try check_session(session)
  wait_job(ref, dir, session, id, ms)
end

def checked_kill(ref: Ref, session: String, id: String) -> Result[String]
  try check_session(session)
  return error("invalid job id #{id.inspect}", kind: Protocol.KIND_INVALID) if not valid_id?(id)

  kill_job(ref, session, id)
end

def checked_forget(ref: Ref, session: String) -> Result[Void]
  try check_session(session)
  forget(ref, session)
end

def start_job(ref: Ref, s: Spec.JobStart) -> Result[String] = asked(ref) do |reply| Msg.Start(s, reply) end

def list_jobs(ref: Ref, session: String) -> Result[Spec.JobListing]
  asked(ref) do |reply| Msg.List(session, reply) end
end

def kill_job(ref: Ref, session: String, id: String) -> Result[String]
  asked(ref) do |reply| Msg.Kill(session, id, reply) end
end

def forget(ref: Ref, session: String) -> Result[Void] = asked(ref) do |reply| Msg.Forget(session, reply) end

def wait_job(ref: Ref, dir: String, session: String, id: String, timeout_ms: Int) -> Result[String]
  seat = try asked(ref) do |reply| Msg.Take(session, id, reply) end
  for info in option_list(seat.info)
    return ok(finished_text(dir, session, info))
  end

  channel = seat.channel.unwrap!
  case channel.recv(timeout_ms)
    ok(ok(info)) -> ok(finished_text(dir, session, info))
    ok(error(e)) -> error(e.message, kind: e.kind)
    error(_) ->
      _ = Actor.cast(ref.address, Msg.Leave(session, id, seat.token), CALL_MS)
      ok("job #{id} is still running after #{span(timeout_ms)} (the wait timed out); it keeps running")
  end
end

def asked[T](ref: Ref, make: Fn[Actor.Reply[Result[T]], Msg]) -> Result[T]
  called: Result[Result[T]] = Actor.call(ref.address, CALL_MS, make)
  case called
    ok(inner) -> inner
    error(e) -> error(e.message, kind: e.kind)
  end
end

def output_file(dir: String, session: String, id: String) -> Result[OutputFile]
  try check_session(session)
  return error("invalid job id #{id.inspect}", kind: Protocol.KIND_INVALID) if not valid_id?(id)

  path = "#{dir}/#{session}/#{id}.out"
  if safe_directory?(dir) and safe_directory?("#{dir}/#{session}") and regular_file?(path)
    case File.stat(path, CALL_MS)
      ok(info) -> return ok(OutputFile(path: path, size: info.size_bytes))
      error(_) -> nil
    end
  end

  error("no such job #{id}", kind: Protocol.KIND_JOB_NOT_FOUND)
end

# The page is read with the bytes around it, so that both its ends fall between characters: a cursor inside a whole
# character goes on after it, and a character that the end cuts is left for the next page, unless it is the first of
# this one. At
# the end of the file a cut character waits for its other bytes, unless the job ended and they never come.
def job_page(dir: String, session: String, id: String, read: Spec.PageRead) -> Result[Spec.JobPage]
  file = try output_file(dir, session, id)
  return ok(Spec.JobPage(text: "", cursor: file.size, size: file.size)) if read.cursor >= file.size

  return ok(Spec.JobPage(text: "", cursor: read.cursor, size: file.size)) if read.limit < 1

  limit = [read.limit, PAGE_MAX].min.unwrap!
  lead = [read.cursor, CUT_MAX].min.unwrap!
  start = read.cursor - lead
  data = try read_part(file.path, start, [lead + limit + CUT_MAX, file.size - start].min.unwrap!)
  from = character_end(data, lead)
  if data.take(from).incomplete_utf8_length > 0
    from = lead
  end

  until = page_end(data, from, [lead + limit, data.size].min.unwrap!, read.ended and start + data.size >= file.size)
  ok(Spec.JobPage(text: data.take(until).drop(from).scrub, cursor: start + until, size: file.size))
end

# Where the character that `at` falls inside ends, or `at` when it falls between two.
def character_end(data: Bytes, at: Int) -> Int
  ending = at
  while (
    ending < data.size and
    data.take(ending).incomplete_utf8_length > 0 and
    data[ending] >= 0x80 and
    data[ending] < 0xC0
  )
    ending = ending + 1
  end

  ending
end

# `last` when the file ends with `data` and nothing more comes.
def page_end(data: Bytes, from: Int, at: Int, last: Bool) -> Int
  return from if at <= from

  return at if last and at == data.size

  cut = data.take(at).incomplete_utf8_length
  return at if cut == 0

  return at - cut if at - cut > from

  ending = character_end(data, at)
  return from if ending == data.size and data.incomplete_utf8_length > 0 and not last

  ending
end

# The job as the index has it, or as its record on disk does once the index dropped it.
def job_info(ref: Ref, dir: String, session: String, id: String) -> Result[Spec.JobInfo]
  try check_session(session)
  found = asked(ref) do |reply| Msg.Info(session, id, reply) end
  case found
    ok(_) -> return found
    error(e) if e.kind == Protocol.KIND_JOB_NOT_FOUND -> nil
    error(_) -> return found
  end

  if valid_id?(id) and safe_directory?(dir)
    for record in option_list(read_meta("#{dir}/#{session}", session, id))
      return ok(info_of(record))
    end
  end

  error("no such job #{id}", kind: Protocol.KIND_JOB_NOT_FOUND)
end

def job_output(dir: String, session: String, id: String, offset: Optional[Int]) -> Result[String]
  file = try output_file(dir, session, id)
  path = file.path
  size = file.size
  # The cap `Spec.output` applies to this result is OUTPUT_BUDGET characters; the footer rides at its end, so
  # its exact length (from the final offset's digits, at most the file size's) is reserved before reading.
  reserve = 18 + digits(size) + 1
  limit = OUTPUT_BUDGET - reserve
  start_byte = 0
  if size > limit
    start_byte = size - limit
  end

  for given in option_list(offset)
    return error("offset must be at least 0") if given < 0

    return error("offset #{given} is past the end of the output (#{size} bytes)") if given > size

    start_byte = given
  end

  data = try read_part(path, start_byte, limit)
  next_offset = start_byte + data.size
  return ok("no new output\n[output offset: #{next_offset}]") if data.empty?

  text = data.scrub
  lead = ""
  if not text.end_with?("\n")
    lead = "\n"
  end

  ok("#{text}#{lead}[output offset: #{next_offset}]")
end

def read_part(path: String, start_byte: Int, limit: Int) -> Result[Bytes]
  file = try File.open(path, "read", CALL_MS)
  try File.seek(file, start_byte, CALL_MS)
  data = "".bytes
  while data.size < limit
    room = limit - data.size
    wanted = CHUNK_BYTES
    if room < CHUNK_BYTES
      wanted = room
    end

    chunk = try File.read_bytes(file, wanted, CALL_MS)
    break if chunk.empty?

    data = data + chunk
  end

  _ = File.close(file, CALL_MS)
  ok(data)
end

## Streams the jobs folder into a board: per session, completed records are admitted to a resident list capped
## at `MAX_COMPLETED` (admitting one past the cap drops the oldest from the index, a scan of at most that many,
## never a rebuild), running and lost records are always resident, totals count every record seen apart from
## the resident set, and every `exited` record still unnotified is collected whole into `awaiting` for the
## startup replay, resident or evicted alike.
def scan(dir: String) -> Board
  jobs: Map[String, SessionJobs] = {}
  counters: Map[String, Int] = {}
  totals: Map[String, Int] = {}
  awaiting: List[Record] = []
  if safe_directory?(dir)
    for session in names(dir)
      next if not valid_session?(session)
      next if not safe_directory?("#{dir}/#{session}")

      resident: SessionJobs = {}
      kept_completed: List[Record] = []
      for name in names("#{dir}/#{session}")
        for number in option_list(reserved_number(name))
          counters = counters.put(session, highest(counters.get(session).unwrap_or(0), number))
        end

        next if not name.end_with?(".json") or name.end_with?(".json.tmp")

        id = name.slice(0, name.length - 5)
        next if not valid_id?(id)

        for record in option_list(read_meta("#{dir}/#{session}", session, id))
          totals = totals.put(session, totals.get(session).unwrap_or(0) + 1)
          if record.state == "exited" and not record.notified
            awaiting = awaiting.push(record)
          end

          kept = record
          if record.state == "running"
            kept = record.with(state: "lost", status: "lost when the server restarted", lost_ms: some(Time.now_ms))
            logged(write_meta("#{dir}/#{session}", kept), "mark job #{id} lost")
          end

          resident = resident.put(id, kept)
          if kept.state == "exited"
            kept_completed = kept_completed.push(kept)
            if kept_completed.size > MAX_COMPLETED
              oldest = oldest_of(kept_completed)
              kept_completed = kept_completed.select { |r| r.id != oldest.id }
              resident = without(resident, oldest.id)
            end
          end
        end
      end

      jobs = jobs.put(session, resident)
    end
  end

  Board(dir: dir, jobs: jobs, counters: counters, totals: totals, awaiting: awaiting)
end

def oldest_of(records: List[Record]) -> Record
  oldest = records.first
  for record in records
    if ended_at(record) < ended_at(oldest)
      oldest = record
    end
  end

  oldest
end

def ended_at(record: Record) -> Int = record.ended_ms.unwrap_or(record.lost_ms.unwrap_or(record.started_ms))

## The number a `job-N` file name reserves, its meta, output or half-written meta alike; none for any other name.
def reserved_number(name: String) -> Optional[Int]
  stem = name
  if name.end_with?(".json.tmp")
    stem = name.slice(0, name.length - 9)
  elsif name.end_with?(".json")
    stem = name.slice(0, name.length - 5)
  elsif name.end_with?(".out")
    stem = name.slice(0, name.length - 4)
  end

  return none if not valid_id?(stem)

  some(number_of(stem, 0))
end

def names(dir: String) -> List[String]
  case Dir.list(dir, CALL_MS)
    ok(listed) -> listed
    error(_) -> []
  end
end

## The record `id.json` holds, only when the record it holds is that job: a meta naming another id (a planted or
## corrupted file) loads nothing and is never written back under the name it arrived with.
def read_meta(session_dir: String, session: String, id: String) -> Optional[Record]
  text = ""
  path = "#{session_dir}/#{id}.json"
  return none if not safe_directory?(session_dir) or not regular_file?(path)

  case File.read_text(path, CALL_MS)
    ok(found) -> text = found
    error(_) -> return none
  end

  meta: Optional[Meta] = none
  case JSON.parse(text)
    ok(value) ->
      case Meta.codec.decode(value)
        ok(found) -> meta = some(found)
        error(_) -> nil
      end

    error(_) -> nil
  end

  for found in option_list(meta)
    return some(record_of(found, session)) if found.id == id
  end

  none
end

def record_of(meta: Meta, session: String) -> Record
  Record(
    session: session,
    id: meta.id,
    command: meta.command,
    started_ms: meta.started_ms,
    state: meta.state,
    status: meta.status,
    ended_ms: ended_of(meta),
    lost_ms: lost_of(meta),
    notified: meta.notified,
  )
end

def write_meta(session_dir: String, record: Record) -> Result[Void]
  path = "#{session_dir}/#{record.id}.json"
  return error("job folder is not a real directory") if not safe_directory?(session_dir)
  return error("job metadata path is a link") if symlink?(path)
  return error("job metadata temp path is a link") if symlink?("#{path}.tmp")

  meta = Meta(
    id: record.id,
    command: record.command,
    state: record.state,
    status: record.status,
    started_ms: record.started_ms,
    ended_ms: record.ended_ms.unwrap_or(0),
    notified: record.notified,
    lost_ms: record.lost_ms.unwrap_or(0),
  )

  try File.write_text("#{path}.tmp", JSON.encode(JSON.from(meta)), CALL_MS)
  replaced = Path.replace("#{path}.tmp", path, CALL_MS)
  if not replaced.ok?
    _ = Path.remove("#{path}.tmp", CALL_MS)
  end

  try replaced
  ok()
end

def logged(result: Result[Void], what: String) -> Void
  case result
    ok(_) -> nil
    error(e) -> Logger.warning("cannot #{what}: #{e.message}")
  end
end

def ensure_dir(path: String) -> Result[Void]
  case Dir.mkdir(path)
    ok(_) ->
      return ok() if safe_directory?(path)
      error("#{path} is not a real directory")
    error(e) if e.kind == "io.exists" ->
      return ok() if safe_directory?(path)
      error("#{path} is not a real directory")
    error(e) -> error(e.message, kind: e.kind)
  end
end

# Whether the job that a note is for is still recorded: a removed session owns neither its jobs nor their folder, and
# nothing may wake it or write a path there. One made again under its id has other jobs, so it gets no note of the old.
def job_present?(dir: String, session: String, id: String) -> Bool
  return false if not safe_directory?(dir) or not safe_directory?("#{dir}/#{session}")

  regular_file?("#{dir}/#{session}/#{id}.json")
end

def safe_directory?(path: String) -> Bool
  case File.lstat(path)
    ok(info) if info.kind == "directory" -> true
    _ -> false
  end
end

def regular_file?(path: String) -> Bool
  case File.lstat(path)
    ok(info) if info.kind == "file" -> true
    _ -> false
  end
end

def symlink?(path: String) -> Bool
  case File.lstat(path)
    ok(info) -> info.kind == "link"
    _ -> false
  end
end

## The most recent jobs of a session (at most `LIST_MAX`, oldest first as read), with the session's total.
def listed(board: Board, session: String) -> Spec.JobListing
  all = records(board, session).map { |r| info_of(r) }.sort_by { |info| info.started_ms }
  recent = all
  if all.size > LIST_MAX
    recent = all.drop(all.size - LIST_MAX)
  end

  older = all.take(all.size - recent.size).select { |info| info.state == "running" }
  Spec.JobListing(infos: recent, older_running: older, total: board.totals.get(session).unwrap_or(all.size), all: all)
end

## Drops the oldest completed records of `session` past `MAX_COMPLETED` from the index. Their meta and output files
## stay on disk; `output` reads a job's file whether the index still holds it or not.
def evict(board: Board, session: String) -> Board
  completed = records(board, session)
    .select { |r| r.state != "running" }
    .sort_by { |r| r.ended_ms.unwrap_or(r.lost_ms.unwrap_or(r.started_ms)) }

  excess = completed.size - MAX_COMPLETED
  return board if excess < 1

  jobs = jobs_of(board, session)
  awaiting = board.awaiting
  for record in completed.take(excess)
    jobs = without(jobs, record.id)
    if (
      record.state == "exited" and
      not record.notified and
      not awaiting.any? { |r| r.session == session and r.id == record.id }
    )
      awaiting = awaiting.push(record)
    end
  end

  board.with(jobs: board.jobs.put(session, jobs), awaiting: awaiting)
end

def jobs_of(board: Board, session: String) -> SessionJobs = board.jobs.get(session).unwrap_or({})

def stored(board: Board, record: Record) -> Board
  jobs = jobs_of(board, record.session).put(record.id, record)
  board.with(jobs: board.jobs.put(record.session, jobs))
end

def records(board: Board, session: String) -> List[Record]
  jobs = jobs_of(board, session)
  jobs.keys.map { |id| jobs.get(id).unwrap! }
end

def find(board: Board, session: String, id: String) -> Result[Record]
  case jobs_of(board, session).get(id)
    some(record) -> ok(record)
    none -> error("no such job #{id}", kind: Protocol.KIND_JOB_NOT_FOUND)
  end
end

def info_of(record: Record) -> Spec.JobInfo
  Spec.JobInfo(
    id: record.id,
    command: record.command,
    state: record.state,
    status: record.status,
    started_ms: record.started_ms,
    ended_ms: record.ended_ms,
    lost_ms: record.lost_ms,
  )
end

def line(info: Spec.JobInfo, now_ms: Int) -> String
  status = ""
  if info.status != ""
    status = " (#{info.status})"
  end

  ended = info.ended_ms.unwrap_or(info.lost_ms.unwrap_or(now_ms))
  command = info.command
  if command.length > COMMAND_MAX
    command = "#{command.slice(0, COMMAND_MAX)}... [command truncated]"
  end

  (
    "#{info.id} #{info.state}#{status} started #{clock(info.started_ms)} ran #{span(ended - info.started_ms)}: #{command}"
  )
end

def finished_text(dir: String, session: String, info: Spec.JobInfo) -> String
  head = line(info, Time.now_ms)
  tail = last_lines("#{dir}/#{session}/#{info.id}.out")
  "#{head}\n#{tail}"
end

def note_text(id: String, info: Spec.JobInfo, tail: String) -> String
  ended = info.ended_ms.unwrap_or(info.lost_ms.unwrap_or(info.started_ms))
  "[background job #{id} finished] #{info.status} after #{span(ended - info.started_ms)}\nLast output:\n#{tail}"
end

def last_lines(path: String) -> String
  return "(no output)" if not regular_file?(path)

  text = ""
  case File.stat(path, CALL_MS)
    ok(info) ->
      start_byte = 0
      if info.size_bytes > NOTE_BYTES
        start_byte = info.size_bytes - NOTE_BYTES
      end

      case read_part(path, start_byte, NOTE_BYTES)
        ok(data) -> text = data.scrub
        error(_) -> nil
      end

    error(_) -> nil
  end

  lines = text.split("\n").select { |one| one != "" }
  return "(no output)" if lines.empty?

  from = 0
  if lines.size > NOTE_LINES
    from = lines.size - NOTE_LINES
  end

  lines.drop(from).join("\n")
end

## A job reads `killed` only when a kill was asked for (or its time limit killed it); a voluntary exit 137 is an exit.
def status_text(code: Int, timed_out: Bool, timeout_ms: Optional[Int], kill_requested: Bool) -> String
  if timed_out
    for ms in option_list(timeout_ms)
      return "timed out after #{span(ms)} and was killed"
    end

    return "timed out and was killed"
  end

  return "killed" if kill_requested and (code == 137 or code == -9)

  "exit #{code}"
end

def need_id(args: JobArgs) -> Result[String]
  case args.id
    some(id) -> ok(id)
    none -> error("an action on one job needs its `id`")
  end
end

def check_session(session: String) -> Result[Void]
  if valid_session?(session)
    ok()
  else
    error("invalid session id #{session.inspect}")
  end
end

## A session id names one folder under the jobs root: minted ids are `s<N>-<hex>`, and nothing with a separator,
## a dot path or any other character may ever build a path.
def valid_session?(session: String) -> Bool
  return false if session.empty? or session == "." or session == ".."

  allowed = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_."
  session.split("").all? { |c| allowed.include?(c) }
end

def valid_id?(id: String) -> Bool
  return false if not id.start_with?("job-")

  rest = id.slice(4, id.length - 4)
  not rest.empty? and rest.split("").all? { |c| c.compare("0") >= 0 and c.compare("9") <= 0 }
end

def number_of(id: String, at_least: Int) -> Int
  number = id.slice(4, id.length - 4).to_i.unwrap_or(0)
  if number > at_least
    number
  else
    at_least
  end
end

def highest(one: Int, other: Int) -> Int
  if one > other
    one
  else
    other
  end
end

def ended_of(meta: Meta) -> Optional[Int]
  if meta.ended_ms > 0
    some(meta.ended_ms)
  else
    none
  end
end

def lost_of(meta: Meta) -> Optional[Int]
  if meta.lost_ms > 0
    some(meta.lost_ms)
  else
    none
  end
end

def clock(ms: Int) -> String
  case Time.at(ms / 1000)
    ok(moment) -> moment.strftime("%Y-%m-%d %H:%M:%S")
    error(_) -> "#{ms}"
  end
end

def digits(number: Int) -> Int
  count = 1
  rest = number
  while rest >= 10
    rest = rest / 10
    count = count + 1
  end

  count
end

def span(ms: Int) -> String
  total = ms / 1000
  if ms < 0
    total = 0
  end

  hours = total / 3600
  minutes = (total % 3600) / 60
  seconds = total % 60
  if hours > 0
    "#{hours}h#{minutes}m#{seconds}s"
  elsif minutes > 0
    "#{minutes}m#{seconds}s"
  else
    "#{seconds}s"
  end
end

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(v) -> [v]
    none -> []
  end
end
