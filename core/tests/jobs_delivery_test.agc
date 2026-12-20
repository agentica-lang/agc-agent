## Job completion delivery: a note that queued into a turn which is then stopped survives (parked, like other
## wakes) and reaches the next turn once; a repeated wake for the same job is received once; a delivery refused
## while the session is busy is retried by the jobs actor until accepted, without a restart; and a session
## whose jobs cannot be forgotten is not deleted.

import Protocol from "pkg/protocol/protocol"
import Core from "../src/core"
import Jobs from "../src/tools/jobs"
import Spec from "../src/tools/spec"
import Tools from "../src/tools/tools"
import H from "support/harness"

## A unit setup whose host refuses wakes as busy until the fifth try.
struct BusySetup
  base: String
  root: String
  ctx: Tools.Context
  ref: Jobs.Ref
  told: Channel[String]
end

def started_sources(seen: List[H.Seen]) -> List[String]
  sources: List[String] = []
  for one in seen
    case one.event
      Protocol.Event.TurnStarted(started) -> sources = sources.push(started.source.unwrap_or("user"))
      _ -> nil
    end
  end

  sources
end

def last_turn_id(seen: List[H.Seen]) -> String
  ids: List[String] = []
  for one in seen
    case one.event
      Protocol.Event.TurnStarted(started) -> ids = ids.push(started.turn_id)
      _ -> nil
    end
  end

  ids.last
end

def count_of(text: String, needle: String) -> Int = text.split(needle).size - 1

# A job that finishes during a running turn queues its note; stopping that turn before it reads the queue parks
# the note instead of dropping it, and the next user turn takes it — once.
def test_a_job_note_survives_the_stop_of_the_turn_it_queued_into() -> Result[Void]
  H.using(H.Setup(replies: ["bg_bash.sse", "text.sse@hold", "text.sse"], approvals: false)) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    try File.write_text("#{h.work}/go", "")
    sub = try H.until(sub, Protocol.EventKind.MessageQueued)

    stopped = try Protocol.decode_stopped(
      (try H.post(h, Protocol.stop_path(session), "{\"turn_id\": \"#{last_turn_id(sub.seen)}\"}")).text,
    )

    try Test.assert(stopped.stopped, "the turn did not stop")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.release(h)

    _ = try H.send(h, session, "Continue.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    # The note reaches the model in the next turn's first request (the displayed history shows only what the
    # user typed, as with every parked wake), exactly once.
    messages = try H.request_messages(h, 3)
    sent = messages.map { |m| JSON.encode(m) }.join("\n")
    try Test.assert(sent.include?("landed"), "the note's output never reached the model")
    try Test.eq(count_of(sent, "[background job job-1 finished]"), 1)
    ok()
  end
end

# The same job wake twice (a retry whose first acceptance was lost) is received once: the second is answered
# as already received, starts no turn and queues nothing.
def test_a_duplicate_job_wake_is_received_once() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "spawn.sse", "text.sse", "text.sse"]
  H.using(H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    host = try host_of(calls)
    child = try host.create.call(Core.NewChild())
    _ = try host.send.call(child, "Say hi.")
    c = try H.subscribe(h, child)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    child_wake = try (try host_of(calls)).wake.to_result("the child host has no wake")

    b = try H.subscribe(h, parent)
    _ = try child_wake.call(parent, "note one", "job:job-1")
    b = try H.until(b, Protocol.EventKind.TurnStarted)
    again = try child_wake.call(parent, "note one again", "job:job-1")
    try Test.eq(again.turn_id, "")
    b = try H.until(b, Protocol.EventKind.TurnFinished)
    H.close(b)
    try Test.eq(started_sources(b.seen), ["job:job-1"])
    texts = H.said((try H.session(h, parent)).history).map { |m| m.text }
    try Test.eq(count_of(texts.join("\n"), "note one"), 1)
    ok()
  end
end

# A session keeps the host that it was opened with. Once it is deleted and made again under the same id, a note
# that its
# job still had to tell is refused, and the new session starts no turn.
def test_a_job_note_never_wakes_a_session_made_again_under_the_same_id() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  H.using(H.Setup(replies: ["spawn.sse", "text.sse"], registry: some(with_spawn(calls)), approvals: false)) do |h|
    body = JSON.encode({"id": JSON.from("again-1"), "cwd": JSON.from(h.work)})
    made = try H.post(h, Protocol.SESSIONS_PATH, body)
    try Test.assert(made.status < 300, made.text)
    sub = try H.subscribe(h, "again-1")
    _ = try H.send(h, "again-1", "Go.")
    H.close(try H.until(sub, Protocol.EventKind.TurnFinished))
    wake = try (try host_of(calls)).wake.to_result("the host has no wake")

    try Test.eq((try H.call(h, "DELETE", Protocol.session_path("again-1"), "", H.auth(h))).status, 200)
    made = try H.post(h, Protocol.SESSIONS_PATH, body)
    try Test.assert(made.status < 300, made.text)
    try Test.eq(kind_of(wake.call("again-1", "old note", "job:job-1")), Protocol.KIND_SESSION_NOT_FOUND)
    Test.eq((try H.session(h, "again-1")).history.size, 0)
  end
end

def with_spawn(calls: Channel[Core.Call]) -> Core.Registry = Core.registry() |> Core.add_tool(spawn_tool(calls))

def spawn_tool(calls: Channel[Core.Call]) -> Core.Tool
  Core.Tool(
    name: "spawn",
    description: "Gives the test its call.",
    input_schema: JSON.object({"type": JSON.from("object")}),
    asks: false,
    run: ->(call: Core.Call) {
      _ = calls.send(call, 1000)
      ok("ok")
    },
    target: ->(_call: Core.Call) { ok("") },
  )
end

def host_of(calls: Channel[Core.Call]) -> Result[Core.Host]
  call = try calls.recv(5000)
  call.host.to_result("the call has no host")
end

# A removal that fails on a deep jobs tree preserves the session, independent of file permissions. The failed
# removal may already have taken the output file (it deletes bottom-up before it fails), so nothing after the
# failure may assert the file's contents; removing the tree by hand then lets the delete through.
def test_a_session_whose_jobs_cannot_be_removed_is_not_deleted() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"], approvals: false)) do |h|
    session = try H.new_session(h)
    jobs_dir = "#{H.sessions(h)}/jobs/#{session}"
    try Dir.mkdir(jobs_dir)
    try File.write_text("#{jobs_dir}/job-1.out", "kept\n")
    nested = jobs_dir
    dirs: List[String] = []
    for _level in 1..130
      nested = "#{nested}/x"
      try Dir.mkdir(nested)
      dirs = dirs.push(nested)
    end

    failed = H.call(h, "DELETE", Protocol.session_path(session), "", H.auth(h))
    try Test.eq((try failed).status, 500)
    try Test.eq((try H.get(h, Protocol.session_path(session))).status, 200)
    for dir in dirs.reverse()
      _ = Path.remove(dir)
    end

    try Test.eq((try H.call(h, "DELETE", Protocol.session_path(session), "", H.auth(h))).status, 200)
    ok()
  end
end

def fake_env(name: String) -> Result[String]
  case name
    "PATH" -> System.env("PATH")
    _ -> error("not set")
  end
end

# A unit setup whose wakes the fake host refuses with `kind`; the first wake waits for `gate` when the test gives one,
# so the test acts (a forget, say) while the watcher holds that attempt and before its retries.
def busy_setup(
  attempts: Channel[Int],
  until: Int,
  kind: String,
  gate: Optional[Channel[Bool]] = none,
) -> Result[BusySetup]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  base = "#{tmp}/agc-jobs-busy-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(base)
  base = try Path.real(base)
  root = "#{base}/work"
  try Dir.mkdir(root)
  dir = "#{base}/jobs"
  told: Channel[String] = Channel.new(1)
  ref = Jobs.start(dir, Jobs.GRACE_MS, some(->(who: String, id: String) { _ = told.send("#{who} #{id}", 1000) }))
  tries: ATS[String, Int] = ATS.new()
  host = Spec.Host(
    create: ->(_child: Spec.NewChild) { error("test sessions have no children") },
    send: ->(_id: String, _text: String) { error("busy", kind: Protocol.KIND_SESSION_BUSY) },
    stop: ->(_id: String) { error("test sessions have no children") },
    delete: ->(_id: String) { error("test sessions have no children") },
    snapshot: ->(_id: String) { error("test sessions have no snapshot") },
    watch: ->(_id: String, _names: List[String], _handler: Fn[Spec.Seen, Void]) {
      error("test sessions watch nothing")
    },
    retained: -> { ok([]) },
    wake: some(
      ->(_id: String, _text: String, _source: String) {
        n = tries.get("wakes").unwrap_or(0) + 1
        tries.put("wakes", n)
        _ = attempts.send(n, 1000)
        if n == 1
          case gate
            some(held) -> _ = held.recv(5000)
            none -> nil
          end
        end

        answer: Result[Protocol.MessageAccepted] = error("refused", kind: kind)
        if until > 0 and n >= until
          answer = ok(Protocol.MessageAccepted(turn_id: "test"))
        end

        answer
      },
    ),
  )

  ctx = (try Tools.context(root, &fake_env, false)).with(
    session: some("s-jobtest"),
    jobs: some(Jobs.handle(ref, dir)),
    host: some(host),
  )

  ok(BusySetup(base: base, root: root, ctx: ctx, ref: ref, told: told))
end

def busy_done(s: BusySetup) -> Result[Void]
  Jobs.stop(s.ref)
  _ = Path.remove(s.base)
  ok()
end

# The session is busy when the job ends (five refusals: the watcher's three tries, then the pending queue's
# rounds): the note is delivered once it frees, with no restart, and exactly once.
def test_a_refused_delivery_is_retried_until_the_session_frees() -> Result[Void]
  attempts: Channel[Int] = Channel.new(16)
  s = try busy_setup(attempts, 5, Protocol.KIND_SESSION_BUSY)
  started = Tools.run(s.ctx, "bash", JSON.parse("{\"command\": \"echo done\", \"background\": true}").unwrap!)
  try Test.assert(not started.is_error, started.text)

  for expected in 1..5
    try Test.eq(attempts.recv(5000), ok(expected))
  end

  try Test.eq(s.told.recv(5000), ok("s-jobtest job-1"))
  meta = try JSON.parse(try File.read_text("#{s.base}/jobs/s-jobtest/job-1.json"))
  try Test.eq(JSON.encode(meta).include?("\"notified\":true"), true)
  # The round that delivered it is the last one to find the note queued, and the next re-read is a pause away.
  sixth: Result[Int] = attempts.recv(300)
  try Test.assert(not sixth.ok?, "the note was delivered more than once")
  busy_done(s)
end

# A delivery refused for a reason other than busy is dropped, not retried forever: the watcher's three tries and the
# pending queue's first round are all it gets, and the next round finds no note to retry (100 ms away).
def test_a_delivery_refused_for_good_is_dropped_not_retried_forever() -> Result[Void]
  attempts: Channel[Int] = Channel.new(16)
  s = try busy_setup(attempts, 0, Protocol.KIND_SESSION_NOT_FOUND)
  started = Tools.run(s.ctx, "bash", JSON.parse("{\"command\": \"echo done\", \"background\": true}").unwrap!)
  try Test.assert(not started.is_error, started.text)

  for expected in 1..4
    try Test.eq(attempts.recv(5000), ok(expected))
  end

  fifth: Result[Int] = attempts.recv(300)
  try Test.assert(not fifth.ok?, "the note kept being retried after a permanent refusal")
  busy_done(s)
end

# A session deleted while its job was ending is not woken: the watcher checks the session's jobs folder at every try
# (a wake loads the session, which would bring its file back), as the retry queue already did. The first try is held
# by the fake host until the test has forgotten the session, so the second try would land 100 ms later with the bug.
def test_a_note_for_a_forgotten_session_is_not_told() -> Result[Void]
  attempts: Channel[Int] = Channel.new(8)
  gate: Channel[Bool] = Channel.new(1)
  s = try busy_setup(attempts, 0, Protocol.KIND_SESSION_BUSY, some(gate))
  started = Tools.run(
    s.ctx,
    "bash",
    JSON.parse("{\"command\": \"while [ ! -f go ]; do sleep 0.05; done\", \"background\": true}").unwrap!,
  )

  try Test.assert(not started.is_error, started.text)
  try File.write_text("#{s.root}/go", "")
  try Test.eq(attempts.recv(5000), ok(1))
  try Jobs.handle(s.ref, "#{s.base}/jobs").forget.call("s-jobtest")
  _ = gate.send(true, 1000)
  second: Result[Int] = attempts.recv(Jobs.RETRY_MS + 300)
  try Test.assert(not second.ok?, "the watcher woke a forgotten session: #{second.inspect}")
  busy_done(s)
end

# An ephemeral subagent has no jobs: `bash` with `background: true` and the `job` tool are both refused in its
# turns, and nothing is started for it. (A retained child's turns keep the server's jobs.)
def test_an_ephemeral_subagent_has_no_background_jobs() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "bg_bash.sse", "text.sse", "job_list.sse", "text.sse"]
  H.using(H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)) do |h|
    parent = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    host = try host_of(calls)
    child = try host.create.call(Core.NewChild())

    _ = try host.send.call(child, "Run it in the background.")
    c = try H.subscribe(h, child)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    bashed = try H.tool_output(c)
    H.close(c)
    try Test.assert(bashed.include?("background jobs are not available in this session"), bashed)

    _ = try host.send.call(child, "List your jobs.")
    c = try H.subscribe(h, child)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    listed = try H.tool_output(c)
    H.close(c)
    try Test.assert(listed.include?("background jobs are not available in this session"), listed)
    try Test.assert(not File.stat("#{H.sessions(h)}/jobs/#{child}").ok?, "a job started for an ephemeral child")
    ok()
  end
end

# A child's host wake (the job note's path) reaches itself and its parent, and is refused for any other
# session, as `send` refuses it.
def test_a_childs_wake_is_refused_for_an_unrelated_session() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(4)
  replies = ["spawn.sse", "text.sse", "spawn.sse", "text.sse", "text.sse"]
  H.using(H.Setup(replies: replies, registry: some(with_spawn(calls)), approvals: false)) do |h|
    parent = try H.new_session(h)
    other = try H.new_session(h)
    a = try H.subscribe(h, parent)
    _ = try H.send(h, parent, "Go.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    host = try host_of(calls)
    child = try host.create.call(Core.NewChild())
    _ = try host.send.call(child, "Say hi.")
    c = try H.subscribe(h, child)
    c = try H.until(c, Protocol.EventKind.TurnFinished)
    H.close(c)
    child_host = try host_of(calls)
    wake = try child_host.wake.to_result("the child host has no wake")
    refused = wake.call(other, "hello", "job:job-1")
    try Test.eq(kind_of(refused), "session.not_found")
    try Test.eq(kind_of(wake.call("s-nope", "hello", "job:job-1")), "session.not_found")

    b = try H.subscribe(h, parent)
    woke = try wake.call(parent, "from the child", "job:job-1")
    try Test.assert(not woke.turn_id.empty?, "the wake to the parent did not start a turn")
    b = try H.until(b, Protocol.EventKind.TurnFinished)
    H.close(b)
    ok()
  end
end

def kind_of[T](result: Result[T]) -> String
  case result
    ok(_) -> "ok"
    error(e) -> e.kind
  end
end

# A delivery refused as unavailable is retried only a bounded number of times in the pending queue (the
# watcher's three tries, then `UNAVAILABLE_TRIES` rounds), then dropped like a permanent refusal.
def test_a_delivery_refused_as_unavailable_is_dropped_after_bounded_retries() -> Result[Void]
  attempts: Channel[Int] = Channel.new(16)
  s = try busy_setup(attempts, 0, Protocol.KIND_SESSION_UNAVAILABLE)
  started = Tools.run(s.ctx, "bash", JSON.parse("{\"command\": \"echo done\", \"background\": true}").unwrap!)
  try Test.assert(not started.is_error, started.text)

  for expected in 1..8
    try Test.eq(attempts.recv(5000), ok(expected))
  end

  # A note only retries from the actor's queue, and a round waits at most `MAX_BACKOFF_MS` before the next: an
  # absence past that bound can only mean the note was dropped (the round the drop ended leaves a pause that
  # length behind it, so a shorter wait could not tell the two apart).
  ninth: Result[Int] = attempts.recv(Jobs.MAX_BACKOFF_MS + 200)
  try Test.assert(not ninth.ok?, "the note kept being retried after bounded unavailable refusals")
  busy_done(s)
end

# A copied session starts with no job receipts from the original: its own first job (`job-1` again, ids are
# per session) finishes and its note starts a turn in the copy, instead of being deduped as already received.
def test_a_copied_session_delivers_its_own_first_job_note() -> Result[Void]
  replies = ["bg_bash.sse", "text.sse", "text.sse", "bg_bash.sse", "text.sse", "text.sse"]
  H.using(H.Setup(replies: replies, approvals: false)) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    try File.write_text("#{h.work}/go", "")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    _ = Path.remove("#{h.work}/go")

    copy = try Protocol.decode_branched((try H.post(h, Protocol.fork_path(session), "{}")).text)
    # Subscribe from the copy's last event: its replayed history holds the original's turn events.
    b = try H.subscribe(h, copy.id, some((try H.session(h, copy.id)).last_event_id))
    _ = try H.send(h, copy.id, "Run it in the background.")
    b = try H.until(b, Protocol.EventKind.TurnFinished)
    try File.write_text("#{h.work}/go", "")
    b = try H.until(b, Protocol.EventKind.TurnStarted)
    try Test.eq(started_sources(b.seen).last, "job:job-1")
    b = try H.until(b, Protocol.EventKind.TurnFinished)
    H.close(b)
    texts = H.said((try H.session(h, copy.id)).history).map { |m| m.text }
    noted = texts.any? { |t| t.include?("[background job job-1 finished]") and t.include?("landed") }
    try Test.assert(noted, "no job note in the copy's history: #{texts.inspect}")
    ok()
  end
end
