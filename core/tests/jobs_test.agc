## Background jobs: a `bash` call with `background: true` answers at once and the `job` tool reads, waits for and
## kills it; its output is readable while it runs (from an offset, only the new part), a finished job wakes its idle
## session with a note, a deny rule refuses it like a normal call, a restart lists it as lost, and stopping the
## server leaves none behind.

import Protocol from "pkg/protocol/protocol"
import Jobs from "../src/tools/jobs"
import Spec from "../src/tools/spec"
import Tools from "../src/tools/tools"
import H from "support/harness"

struct Setup
  base: String
  root: String
  ctx: Tools.Context
  ref: Jobs.Ref
  ## The test process's task count right after setup: the watcher tasks of its jobs must be gone by `done`.
  tasks: Int
end

def fake_env(name: String) -> Result[String]
  case name
    "PATH" -> System.env("PATH")
    _ -> error("not set")
  end
end

def setup(grace_ms: Int = Jobs.GRACE_MS) -> Result[Setup]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  base = "#{tmp}/agc-jobs-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(base)
  base = try Path.real(base)
  root = "#{base}/work"
  try Dir.mkdir(root)
  dir = "#{base}/jobs"
  ref = Jobs.start(dir, grace_ms)
  ctx = (try Tools.context(root, &fake_env, false)).with(
    session: some("s-jobtest"),
    jobs: some(Jobs.handle(ref, dir)),
    host: some(fake_host()),
  )

  ok(Setup(base: base, root: root, ctx: ctx, ref: ref, tasks: Task.pending_count()))
end

# A host that takes every wake: the watcher of a unit job delivers its note at once and marks itself notified.
def fake_host() -> Spec.Host
  Spec.Host(
    create: ->(_child: Spec.NewChild) { error("test sessions have no children") },
    send: ->(_id: String, _text: String) { ok(Protocol.MessageAccepted(turn_id: "test")) },
    stop: ->(_id: String) { error("test sessions have no children") },
    delete: ->(_id: String) { error("test sessions have no children") },
    snapshot: ->(_id: String) { error("test sessions have no snapshot") },
    watch: ->(_id: String, _names: List[String], _handler: Fn[Spec.Seen, Void]) {
      error("test sessions watch nothing")
    },
    retained: -> { ok([]) },
    wake: some(->(_id: String, _text: String, _source: String) { ok(Protocol.MessageAccepted(turn_id: "test")) }),
  )
end

def done(s: Setup) -> Result[Void]
  # A watcher finishes a beat after its record settles (its note, then its end); poll the task count (with a
  # round trip to the actor between checks, which lets the watcher run) until the setup's own tasks are all that
  # remain, and only then stop the actor.
  handle = Jobs.handle(s.ref, "#{s.base}/jobs")
  for _try in 1..50000
    if Task.pending_count() <= s.tasks
      Jobs.stop(s.ref)
      return done_remove(s)
    end

    _ = handle.list.call("s-jobtest")
  end

  Jobs.stop(s.ref)
  done_remove(s)
end

def done_remove(s: Setup) -> Result[Void]
  _ = Path.remove(s.base)
  ok()
end

def run(s: Setup, name: String, json: String) -> Tools.Output = Tools.run(s.ctx, name, JSON.parse(json).unwrap!)

def until_output(s: Setup, id: String, needle: String) -> Result[String]
  for _try in 1..500
    out = run(s, "job", "{\"action\": \"output\", \"id\": \"#{id}\"}")
    return ok(out.text) if out.text.include?(needle)
  end

  error("the output of #{id} never showed #{needle}")
end

def pid_in(path: String) -> Result[Int]
  for _try in 1..500
    case File.read_text(path)
      ok(text) ->
        pid = text.strip.to_i.unwrap_or(0)
        return ok(pid) if pid > 0
      error(_) -> nil
    end
  end

  error("no pid appeared in #{path}")
end

# 0 while `pid` runs, 1 once it does not (the probe of `tools_test.agc`).
def probe(pid: Int) -> Result[Int]
  process = try Process.spawn("sh", ["-c", "sleep 0.2; kill -0 #{pid}"])
  Process.wait(process, 5000)
end

# The output of a running job reads back, from an offset only the new part comes, and a `wait` that times out
# leaves the job running until it ends on its own.
def test_the_output_of_a_running_job_reads_back_and_by_offset() -> Result[Void]
  s = try setup()
  started = run(
    s,
    "bash",
    "{\"command\": \"printf 'one\\n'; while [ ! -f go ]; do sleep 0.05; done; printf 'two\\n'\", \"background\": true}",
  )

  try Test.assert(not started.is_error, started.text)
  try Test.assert(started.text.include?("job-1"), started.text)

  first = try until_output(s, "job-1", "one\n[output offset: 4]")
  try Test.eq(first, "one\n[output offset: 4]")

  timed_out = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 250}")
  try Test.assert(not timed_out.is_error, timed_out.text)
  try Test.assert(timed_out.text.include?("still running"), timed_out.text)
  listed = run(s, "job", "{\"action\": \"list\"}")
  try Test.assert(listed.text.include?("job-1 running"), listed.text)

  try File.write_text("#{s.root}/go", "")
  waited = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(not waited.is_error, waited.text)
  try Test.assert(waited.text.include?("exit 0"), waited.text)
  try Test.assert(waited.text.include?("two"), waited.text)

  second = run(s, "job", "{\"action\": \"output\", \"id\": \"job-1\", \"offset\": 4}")
  try Test.eq(second.text, "two\n[output offset: 8]")
  done(s)
end

# A `wait` past its `timeout_ms` gives up with the job still running; `kill` then ends it.
def test_wait_times_out_and_the_job_keeps_running() -> Result[Void]
  s = try setup()
  started = run(s, "bash", "{\"command\": \"while [ ! -f go ]; do sleep 0.05; done\", \"background\": true}")
  try Test.assert(not started.is_error, started.text)

  waited = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 200}")
  try Test.assert(waited.text.include?("still running"), waited.text)
  listed = run(s, "job", "{\"action\": \"list\"}")
  try Test.assert(listed.text.include?("job-1 running"), listed.text)

  killed = run(s, "job", "{\"action\": \"kill\", \"id\": \"job-1\"}")
  try Test.assert(killed.text.include?("killed"), killed.text)
  ended = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(ended.text.include?("(killed)"), ended.text)
  done(s)
end

# `kill` stops the whole process group: the leader and the grandchild it backgrounded, which writes to a file.
def test_kill_stops_the_whole_process_group() -> Result[Void]
  s = try setup()
  command = (
    "(while true; do echo tick >> beats.txt; sleep 0.05; done) & echo $! > grandchild.pid; echo $$ > leader.pid; wait"
  )

  started = run(s, "bash", "{\"command\": #{JSON.encode(command)}, \"background\": true}")
  try Test.assert(not started.is_error, started.text)

  grandchild = try pid_in("#{s.root}/grandchild.pid")
  leader = try pid_in("#{s.root}/leader.pid")
  try Test.eq(probe(grandchild), ok(0))
  try Test.eq(probe(leader), ok(0))
  beats = try File.stat("#{s.root}/beats.txt")
  try Test.assert(beats.size_bytes > 0, "the grandchild never wrote")

  killed = run(s, "job", "{\"action\": \"kill\", \"id\": \"job-1\"}")
  try Test.assert(killed.text.include?("killed"), killed.text)
  ended = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(ended.text.include?("(killed)"), ended.text)
  try Test.eq(probe(grandchild), ok(1))
  try Test.eq(probe(leader), ok(1))
  done(s)
end

# A background call may give a `timeout_ms` past the normal maximum (or none); without the jobs of a server it is
# refused, like a normal call without its folder.
def test_a_background_call_needs_no_normal_timeout() -> Result[Void]
  s = try setup()
  started = run(
    s,
    "bash",
    "{\"command\": \"while [ ! -f go ]; do sleep 0.05; done\", \"background\": true, \"timeout_ms\": 700000}",
  )

  try Test.assert(not started.is_error, started.text)
  try Test.assert(started.text.include?("time limit of 700000"), started.text)
  _ = run(s, "job", "{\"action\": \"kill\", \"id\": \"job-1\"}")
  ended = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(ended.text.include?("(killed)"), ended.text)

  bare = Tools.run(s.ctx.with(jobs: none), "bash", JSON.parse("{\"command\": \"true\", \"background\": true}").unwrap!)
  try Test.assert(bare.is_error and bare.text.include?("not available"), bare.text)
  done(s)
end

# A new jobs actor over the same folder (what a server restart starts) lists the jobs a previous run left
# `running` as lost, with their output kept.
def test_a_restart_lists_the_previous_jobs_as_lost() -> Result[Void]
  s = try setup()
  dir = "#{s.base}/jobs/s-jobtest"
  try Dir.mkdir(dir)
  try File.write_text("#{dir}/job-1.out", "begun\n")
  meta = (
    "{\"command\": \"printf 'begun\\n'\", \"ended_ms\": 0, \"id\": \"job-1\", \"started_ms\": 1000, \"state\": \"running\", \"status\": \"\"}"
  )

  try File.write_text("#{dir}/job-1.json", meta)

  restarted = Jobs.start("#{s.base}/jobs")
  handle = Jobs.handle(restarted, "#{s.base}/jobs")
  listed = try handle.list.call("s-jobtest")
  try Test.assert(listed.total == 1 and listed.infos.size == 1 and listed.infos[0].state == "lost", listed.inspect)
  try Test.assert(listed.infos[0].status.include?("restarted"), listed.infos[0].status)
  try Test.assert(listed.infos[0].lost_ms.some?, "the lost job has no lost time")
  output = try handle.output.call("s-jobtest", "job-1", none)
  try Test.assert(output.include?("begun"), output)
  Jobs.stop(restarted)
  done(s)
end

# A job that ends while its session is idle wakes it: the note (its status and last lines) starts a new turn.
def test_a_finished_job_wakes_an_idle_session() -> Result[Void]
  H.using(H.Setup(replies: ["bg_bash.sse", "text.sse", "text.sse"], approvals: false)) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    try File.write_text("#{h.work}/go", "")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    try Test.eq(started_source(sub.seen), "job:job-1")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    texts = H.said((try H.session(h, session)).history).map { |m| m.text }
    noted = texts.any? { |t| t.include?("[background job job-1 finished]") and t.include?("landed") }
    try Test.assert(noted, "no job note in the history: #{texts.inspect}")
    ok()
  end
end

# Stopping the server stops its jobs: the leader its group ran under is gone once the server is.
def test_stopping_the_server_leaves_no_job_behind() -> Result[Void]
  pids: Channel[Int] = Channel.new(1)
  try H.using(H.Setup(replies: ["bg_sleep.sse", "text.sse"], approvals: false)) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Start it.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    pid = try pid_in("#{h.work}/leader.pid")
    try Test.eq(probe(pid), ok(0))
    _ = pids.send(pid, 5000)
    ok()
  end

  pid = try pids.recv(5000)
  try Test.eq(probe(pid), ok(1))
  ok()
end

# A deny rule refuses a background command the way it refuses a normal one: the file it aimed at stays.
def test_a_deny_rule_refuses_a_background_command() -> Result[Void]
  H.using(H.Setup(replies: ["bg_rm.sse", "text.sse"], approvals: false, deny: ["bash(rm *)"])) do |h|
    try File.write_text("#{h.work}/gone.txt", "keep")
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Clean it up in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    kept = try File.read_text("#{h.work}/gone.txt")
    try Test.eq(kept, "keep")
    ok()
  end
end

# A session id that is not a plain folder name is refused at every call of the port, and nothing outside the
# jobs root is touched; forgetting a session that never had jobs is already forgotten, not an error.
def test_invalid_session_ids_are_refused_and_nothing_outside_is_touched() -> Result[Void]
  s = try setup()
  handle = Jobs.handle(s.ref, "#{s.base}/jobs")
  try File.write_text("#{s.base}/victim.txt", "keep")
  for bad in ["../victim", "..", "a/b", "a\\b", ""]
    started = handle.start.call(
      Spec.JobStart(
        session: bad,
        command: "true",
        root: s.root,
        words: ["true"],
        timeout_ms: none,
        notify: ->(_id: String, _text: String) { ok() },
      ),
    )

    try Test.assert(not started.ok?, "start accepted #{bad.inspect}")
    try Test.assert(not handle.list.call(bad).ok?, "list accepted #{bad.inspect}")
    try Test.assert(not handle.forget.call(bad).ok?, "forget accepted #{bad.inspect}")
    try Test.assert(not handle.kill.call(bad, "job-1").ok?, "kill accepted #{bad.inspect}")
    try Test.assert(not handle.wait.call(bad, "job-1", 100).ok?, "wait accepted #{bad.inspect}")
    try Test.assert(not handle.output.call(bad, "job-1", none).ok?, "output accepted #{bad.inspect}")
  end

  try Test.eq(File.read_text("#{s.base}/victim.txt"), ok("keep"))
  try Test.eq(handle.forget.call("s-never"), ok())
  done(s)
end

def test_job_output_refuses_session_and_output_symlinks() -> Result[Void]
  s = try setup()
  jobs = "#{s.base}/jobs"
  outside = "#{s.base}/outside"
  try Dir.mkdir(jobs)
  try Dir.mkdir("#{jobs}/s-jobtest")
  try Dir.mkdir(outside)
  try File.write_text("#{outside}/job-1.out", "outside")
  try File.symlink(outside, "#{jobs}/s-evil")
  try File.symlink("#{s.base}/victim.txt", "#{jobs}/s-jobtest/job-1.out")
  try File.write_text("#{s.base}/victim.txt", "keep")
  exited = (
    "{\"id\": \"job-2\", \"command\": \"ok\", \"state\": \"exited\", \"status\": \"exit 0\", \"started_ms\": 1000, \"ended_ms\": 2000, \"notified\": true, \"lost_ms\": 0}"
  )

  try File.write_text("#{jobs}/s-jobtest/job-2.json", exited)
  try File.symlink("#{s.base}/victim.txt", "#{jobs}/s-jobtest/job-2.out")

  handle = Jobs.handle(s.ref, jobs)
  try Test.assert(not handle.output.call("s-evil", "job-1", none).ok?, "output followed a session link")
  try Test.assert(not handle.output.call("s-jobtest", "job-1", none).ok?, "output followed an output link")
  restarted = Jobs.start(jobs)
  waited = try Jobs.handle(restarted, jobs).wait.call("s-jobtest", "job-2", 100)
  Jobs.stop(restarted)
  try Test.assert(waited.include?("(no output)"), waited)
  try Test.assert(not waited.include?("keep"), waited)
  try Test.eq(File.read_text("#{s.base}/victim.txt"), ok("keep"))
  done(s)
end

# A meta whose id is not its file name loads nothing and is never written back under the name it arrived with;
# the valid meta beside it loads normally.
def test_a_meta_naming_another_job_is_not_loaded_or_written() -> Result[Void]
  s = try setup()
  dir = "#{s.base}/jobs/s-jobtest"
  try Dir.mkdir(dir)
  try File.write_text("#{dir}/job-1.out", "planted\n")
  planted = (
    "{\"id\": \"../other/job-1\", \"command\": \"planted\", \"state\": \"running\", \"status\": \"\", \"started_ms\": 1000, \"ended_ms\": 0, \"notified\": false, \"lost_ms\": 0}"
  )

  try File.write_text("#{dir}/job-1.json", planted)
  valid = (
    "{\"id\": \"job-2\", \"command\": \"ok\", \"state\": \"exited\", \"status\": \"exit 0\", \"started_ms\": 1000, \"ended_ms\": 2000, \"notified\": true, \"lost_ms\": 0}"
  )

  try File.write_text("#{dir}/job-2.json", valid)
  try File.write_text("#{dir}/job-2.out", "fine\n")

  restarted = Jobs.start("#{s.base}/jobs")
  listed = try Jobs.handle(restarted, "#{s.base}/jobs").list.call("s-jobtest")
  try Test.assert(listed.total == 1 and listed.infos[0].id == "job-2", listed.inspect)
  try Test.assert(not File.stat("#{s.base}/jobs/other/job-1.json").ok?, "a write escaped the jobs root")
  try Test.eq(File.read_text("#{dir}/job-1.json"), ok(planted))
  Jobs.stop(restarted)
  done(s)
end

# When the leader exits leaving a backgrounded grandchild in its group, the completion cleans the group up first:
# after the wait settles, the grandchild is gone.
def test_the_survivors_of_an_exited_leader_are_cleaned_up() -> Result[Void]
  s = try setup()
  started = run(
    s,
    "bash",
    "{\"command\": \"sleep 60 & echo $! > grandchild.pid; echo leader-done\", \"background\": true}",
  )

  try Test.assert(not started.is_error, started.text)
  grandchild = try pid_in("#{s.root}/grandchild.pid")

  waited = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(waited.text.include?("(exit 0)"), waited.text)
  try Test.eq(probe(grandchild), ok(1))
  done(s)
end

# Only a kill that was asked for (or a timeout) reads `killed`; a voluntary exit 137 is an exit.
def test_a_voluntary_exit_137_is_not_a_kill() -> Result[Void]
  s = try setup()
  started = run(s, "bash", "{\"command\": \"exit 137\", \"background\": true}")
  try Test.assert(not started.is_error, started.text)
  waited = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(waited.text.include?("(exit 137)"), waited.text)
  try Test.assert(not waited.text.include?("(killed)"), waited.text)
  done(s)
end

# A lost job's run time freezes at the restart that found it, not at whenever it is listed.
def test_a_lost_jobs_run_time_freezes_at_the_restart() -> Result[Void]
  s = try setup()
  dir = "#{s.base}/jobs/s-jobtest"
  try Dir.mkdir(dir)
  try File.write_text("#{dir}/job-1.out", "gone\n")
  meta = (
    "{\"id\": \"job-1\", \"command\": \"sleep 60\", \"state\": \"lost\", \"status\": \"lost when the server restarted\", \"started_ms\": 1000, \"ended_ms\": 0, \"notified\": true, \"lost_ms\": 4000}"
  )

  try File.write_text("#{dir}/job-1.json", meta)

  restarted = Jobs.start("#{s.base}/jobs")
  ctx = s.ctx.with(jobs: some(Jobs.handle(restarted, "#{s.base}/jobs")))
  listed = Tools.run(ctx, "job", JSON.parse("{\"action\": \"list\"}").unwrap!)
  try Test.assert(listed.text.include?("lost") and listed.text.include?("ran 3s"), listed.text)
  Jobs.stop(restarted)
  done(s)
end

# An orphan output (a crash between the file and its meta) reserves its id: the next job skips past it, and the
# orphan bytes survive.
def test_an_orphan_output_reserves_its_job_id() -> Result[Void]
  s = try setup()
  dir = "#{s.base}/jobs/s-jobtest"
  try Dir.mkdir(dir)
  try File.write_text("#{dir}/job-3.out", "orphan bytes\n")

  restarted = Jobs.start("#{s.base}/jobs")
  handle = Jobs.handle(restarted, "#{s.base}/jobs")
  ctx = s.ctx.with(jobs: some(handle))
  started = Tools.run(ctx, "bash", JSON.parse("{\"command\": \"echo hi\", \"background\": true}").unwrap!)
  try Test.assert(not started.is_error and started.text.include?("job-4"), started.text)
  waited = Tools.run(ctx, "job", JSON.parse("{\"action\": \"wait\", \"id\": \"job-4\", \"timeout_ms\": 5000}").unwrap!)
  try Test.assert(waited.text.include?("(exit 0)"), waited.text)
  output = try handle.output.call("s-jobtest", "job-3", none)
  try Test.assert(output.include?("orphan bytes"), output)
  Jobs.stop(restarted)
  done(s)
end

# A job that ended unnotified before a restart is told once at the next startup, and the tell is persisted:
# a second startup tells nothing again. The 300 ms receive at the end is the wait that proves the absence.
def test_an_exited_unnotified_job_is_told_once_at_startup() -> Result[Void]
  s = try setup()
  dir = "#{s.base}/jobs/s-jobtest"
  try Dir.mkdir(dir)
  try File.write_text("#{dir}/job-1.out", "landed\n")
  meta = (
    "{\"id\": \"job-1\", \"command\": \"echo landed\", \"state\": \"exited\", \"status\": \"exit 0\", \"started_ms\": 1000, \"ended_ms\": 2000, \"notified\": false, \"lost_ms\": 0}"
  )

  try File.write_text("#{dir}/job-1.json", meta)

  notes: Channel[String] = Channel.new(4)
  restarted = Jobs.start("#{s.base}/jobs")
  Jobs.attach(restarted) do |session, id, text|
    _ = notes.send("#{session} #{id} #{text}", 1000)
    ok()
  end

  note = try notes.recv(5000)
  try Test.assert(note.include?("s-jobtest job-1") and note.include?("landed"), note)
  try until_notified("#{dir}/job-1.json", Jobs.handle(restarted, "#{s.base}/jobs"), "s-jobtest")
  Jobs.stop(restarted)

  again_notes: Channel[String] = Channel.new(4)
  restarted_again = Jobs.start("#{s.base}/jobs")
  Jobs.attach(restarted_again) do |_session, _id, _text|
    _ = again_notes.send("told again", 1000)
    ok()
  end

  again: Result[String] = again_notes.recv(150)
  try Test.assert(not again.ok?, "the note was told twice: #{again.inspect}")
  Jobs.stop(restarted_again)
  done(s)
end

def until_notified(path: String, handle: Spec.Jobs, session: String) -> Result[Void]
  for _try in 1..500
    # Each round trip to the actor lets it process the replay's mark before the file is read again.
    _ = handle.list.call(session)
    case File.read_text(path)
      ok(text) -> return ok() if text.include?("\"notified\":true") or text.include?("\"notified\": true")
      error(_) -> nil
    end
  end

  error("the meta of #{path} never became notified")
end

# Forgetting a session settles a wait on its job (it fails, never hangs), and when the forget has replied the
# job's files are gone.
def test_forget_settles_a_waiter_and_removes_the_jobs() -> Result[Void]
  s = try setup()
  started = run(s, "bash", "{\"command\": \"while [ ! -f go ]; do sleep 0.05; done\", \"background\": true}")
  try Test.assert(not started.is_error, started.text)
  handle = Jobs.handle(s.ref, "#{s.base}/jobs")

  results: Channel[String] = Channel.new(1)
  _ = Task.spawn do
    out = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 60000}")
    _ = results.send(out.text, 1000)
    ok("")
  end

  try handle.forget.call("s-jobtest")
  waited = try results.recv(5000)
  try Test.assert(waited.include?("forgotten") or waited.include?("no such job"), waited)
  listed = try handle.list.call("s-jobtest")
  try Test.eq(listed.total, 0)
  try Test.assert(not File.stat("#{s.base}/jobs/s-jobtest/job-1.out").ok?, "the output file stayed")
  done(s)
end

# Many completed jobs: `list` shows a bounded most-recent set with the total, long commands are truncated in it,
# and an evicted job's output file still reads. The panel also lists an older job while it runs, for a kill.
def test_list_is_bounded_and_an_evicted_output_stays_readable() -> Result[Void]
  settings = H.Setup(replies: [], approvals: false)
  H.using(settings) do |h|
    session = try H.new_session(h)
    dir = "#{H.sessions(h)}/jobs"
    try Dir.mkdir("#{dir}/#{session}")
    # Put the completed history ahead of the clock so a real running job sorts before the entire recent window.
    future = Time.now_ms + 60000
    for n in 1..105
      command = "cmd-#{n}"
      if n == 105
        command = "x" * 300
      end

      try plant_job(dir, session, n, command, true, future)
    end

    H.restarted(h, settings, "") do |again|
      handle = again.server.sessions.options.jobs.unwrap!
      ctx = (try Tools.context(again.work, &fake_env, false)).with(
        session: some(session),
        jobs: some(handle),
        host: some(fake_host()),
      )

      started = Tools.run(ctx, "bash", JSON.parse("{\"command\":\"sleep 60\",\"background\":true}").unwrap!)
      try Test.assert(not started.is_error, started.text)
      listed = try handle.list.call(session)
      try Test.eq(listed.total, 106)
      try Test.eq(listed.infos.size, 50)
      try Test.eq(listed.infos.first.id, "job-56")
      try Test.eq(listed.infos.last.id, "job-105")
      output = try handle.output.call(session, "job-1", none)
      try Test.assert(output.include?("out-1"), output)
      shown = Tools.run(ctx, "job", JSON.parse("{\"action\": \"list\"}").unwrap!)
      try Test.assert(shown.text.include?("[command truncated]"), shown.text)
      try Test.assert(shown.text.include?("[showing the most recent 50 of 106 jobs]"), shown.text)
      try Test.assert(not shown.text.include?("job-106"), shown.text)

      path = Protocol.jobs_path(session)
      panel = try Protocol.decode_job_list((try H.get(again, path)).text)
      try Test.eq(panel.jobs.size, 51)
      try Test.eq([panel.jobs.first.id, panel.jobs.first.state], ["job-106", "running"])
      killed = try H.post(again, Protocol.kill_job_path(session, "job-106"), "")
      try Test.eq(killed.status, 200)
      ended = try handle.wait.call(session, "job-106", 5000)
      Test.assert(ended.include?("killed"), ended)
    end
  end
end

# Plants one exited job's meta and output under `dir/<session>` (the scale tests' fixture, written directly).
def plant_job(dir: String, session: String, n: Int, command: String, notified: Bool, base_ms: Int = 0) -> Result[Void]
  session_dir = "#{dir}/#{session}"
  try File.write_text("#{session_dir}/job-#{n}.out", "out-#{n}\n")
  meta = JSON.encode(
    JSON.object({
      "id": JSON.from("job-#{n}"),
      "command": JSON.from(command),
      "state": JSON.from("exited"),
      "status": JSON.from("exit 0"),
      "started_ms": JSON.from(base_ms + 1000 * n),
      "ended_ms": JSON.from(base_ms + 1000 * n + 500),
      "notified": JSON.from(notified),
      "lost_ms": JSON.from(0),
    }),
  )

  try File.write_text("#{session_dir}/job-#{n}.json", meta)
  ok()
end

# The oldest of 101 completed jobs is evicted from the resident index at startup, but its unnotified note is
# still replayed (pendings are collected independently of the bounded history) and marked on disk.
def test_an_evicted_unnotified_job_still_replays_at_startup() -> Result[Void]
  s = try setup()
  dir = "#{s.base}/jobs/s-jobtest"
  try Dir.mkdir(dir)
  for n in 1..101
    try plant_job("#{s.base}/jobs", "s-jobtest", n, "cmd-#{n}", n != 1)
  end

  notes: Channel[String] = Channel.new(4)
  restarted = Jobs.start("#{s.base}/jobs")
  handle = Jobs.handle(restarted, "#{s.base}/jobs")
  Jobs.attach(restarted) do |session, id, text|
    _ = notes.send("#{session} #{id} #{text}", 1000)
    ok()
  end

  note = try notes.recv(5000)
  try Test.assert(note.include?("s-jobtest job-1"), note)
  try until_notified("#{dir}/job-1.json", handle, "s-jobtest")
  listed = try handle.list.call("s-jobtest")
  try Test.eq(listed.total, 101)
  Jobs.stop(restarted)

  again_notes: Channel[String] = Channel.new(4)
  restarted_again = Jobs.start("#{s.base}/jobs")
  Jobs.attach(restarted_again) do |_session, _id, _text|
    _ = again_notes.send("told again", 1000)
    ok()
  end

  again: Result[String] = again_notes.recv(300)
  try Test.assert(not again.ok?, "the evicted note was told twice: #{again.inspect}")
  Jobs.stop(restarted_again)
  done(s)
end

# A scan of a few hundred completed jobs stays bounded (newest 100 resident, totals apart) and fast: the
# elapsed assertion is the no-quadratic check, at a scale the test itself can afford.
def test_the_scan_of_many_jobs_stays_bounded_and_fast() -> Result[Void]
  s = try setup()
  dir = "#{s.base}/jobs/s-jobtest"
  try Dir.mkdir(dir)
  for n in 1..300
    try plant_job("#{s.base}/jobs", "s-jobtest", n, "cmd-#{n}", true)
  end

  # Unrelated sessions reuse the same ids. Their jobs must not mix on a poll or disappear on a forget.
  for number in 1..16
    try Dir.mkdir("#{s.base}/jobs/s-other-#{number}")
    for n in 1..10
      try plant_job("#{s.base}/jobs", "s-other-#{number}", n, "other-#{number}", true)
    end
  end

  started_ms = Time.monotonic_ms
  restarted = Jobs.start("#{s.base}/jobs")
  elapsed = Time.monotonic_ms - started_ms
  try Test.assert(elapsed < 4000, "the scan took #{elapsed} ms")

  handle = Jobs.handle(restarted, "#{s.base}/jobs")
  listed = try handle.list.call("s-jobtest")
  try Test.eq(listed.total, 300)
  try Test.eq(listed.infos.size, 50)
  try Test.eq(listed.infos.first.id, "job-251")
  try Test.eq(listed.infos.last.id, "job-300")
  try handle.forget.call("s-other-1")
  try Test.eq((try handle.list.call("s-other-1")).total, 0)
  for number in 2..16
    other = try handle.list.call("s-other-#{number}")
    try Test.eq(other.infos.size, 10)
    try Test.eq(other.infos.first.command, "other-#{number}")
  end

  Jobs.stop(restarted)
  done(s)
end

def offset_in(text: String) -> Int
  after = text.split("[output offset: ").last
  after.split("]").first.to_i.unwrap_or(0)
end

# A 40,000-byte output: the first `output` reply fits the tool cap with its continuation footer intact, the
# footer offset is exactly the payload bytes returned, and following it reaches the end.
def test_the_output_footer_survives_the_tool_cap() -> Result[Void]
  s = try setup()
  started = run(s, "bash", "{\"command\": \"head -c 40000 /dev/zero | tr '\\\\0' a\", \"background\": true}")
  try Test.assert(not started.is_error, started.text)
  waited = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(waited.text.include?("(exit 0)"), waited.text)

  first = run(s, "job", "{\"action\": \"output\", \"id\": \"job-1\", \"offset\": 0}")
  try Test.assert(first.text.length <= 30000, "the reply is #{first.text.length} characters")
  try Test.assert(not first.text.include?("[output cut"), "the framework cut the reply")
  next_offset = offset_in(first.text)
  try Test.assert(next_offset > 0 and next_offset < 40000, "the continuation offset is #{next_offset}")
  footer = "\n[output offset: #{next_offset}]"
  try Test.assert(first.text.end_with?(footer), "the footer was cut away")
  body = first.text.slice(0, first.text.length - footer.length)
  try Test.eq(body.length, next_offset)
  try Test.assert(body.split("").all? { |c| c == "a" }, "the payload is not all a's")

  second = run(s, "job", "{\"action\": \"output\", \"id\": \"job-1\", \"offset\": #{next_offset}}")
  try Test.eq(offset_in(second.text), 40000)
  done(s)
end

def until_file(path: String) -> Result[String]
  for _try in 1..5000
    case File.read_text(path)
      ok(text) -> return ok(text)
      error(_) -> nil
    end
  end

  error("no file appeared at #{path}")
end

# The leader exits 137 on its own; a kill that lands during the cleanup grace (signalled by the grandchild's
# TERM trap writing its file) does not turn the end into a kill. The cast that records the leader's exit goes
# out before the cleanup signal, so by the time the trap's file exists the actor has it.
def test_a_kill_during_the_cleanup_grace_is_not_a_kill() -> Result[Void]
  s = try setup()
  command = (
    "(trap 'echo termed > termed.txt' TERM; echo $BASHPID > grandchild.pid; while true; do sleep 0.01; done) & " +
    "while [ ! -f go ]; do sleep 0.01; done; exit 137"
  )

  started = run(s, "bash", "{\"command\": #{JSON.encode(command)}, \"background\": true}")
  try Test.assert(not started.is_error, started.text)
  grandchild = try pid_in("#{s.root}/grandchild.pid")

  try File.write_text("#{s.root}/go", "")
  _ = try until_file("#{s.root}/termed.txt")
  _ = run(s, "job", "{\"action\": \"kill\", \"id\": \"job-1\"}")
  waited = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(waited.text.include?("(exit 137)"), waited.text)
  try Test.assert(not waited.text.include?("(killed)"), waited.text)
  try Test.eq(probe(grandchild), ok(1))
  done(s)
end

# A kill that lands after the leader exited (the watcher is in its cleanup grace, signalled by the grandchild's TERM
# trap writing its file, so the handle can no longer signal the group) still gets the surviving grandchild through
# the captured pid. The grace is widened to 1 s: the watcher's own KILL at its end could otherwise be what ends the
# group, and the test would pass without the kill reaching anything. `probe` asks after the reap lands.
def test_a_kill_after_the_leader_exited_still_gets_the_group() -> Result[Void]
  grace_ms = 1000
  s = try setup(grace_ms)
  command = (
    "(trap 'echo termed > termed.txt' TERM; echo $BASHPID > grandchild.pid; while true; do sleep 0.01; done) & " +
    "while [ ! -f go ]; do sleep 0.01; done; exit 0"
  )

  started = run(s, "bash", "{\"command\": #{JSON.encode(command)}, \"background\": true}")
  try Test.assert(not started.is_error, started.text)
  grandchild = try pid_in("#{s.root}/grandchild.pid")

  before_exit = Time.monotonic_ms
  try File.write_text("#{s.root}/go", "")
  _ = try until_file("#{s.root}/termed.txt")
  killed = run(s, "job", "{\"action\": \"kill\", \"id\": \"job-1\"}")
  try Test.assert(killed.text.include?("already ended"), killed.text)
  try Test.eq(probe(grandchild), ok(1))
  try Test.assert(Time.monotonic_ms - before_exit < grace_ms, "cleanup grace expired before the probe")
  waited = run(s, "job", "{\"action\": \"wait\", \"id\": \"job-1\", \"timeout_ms\": 5000}")
  try Test.assert(waited.text.include?("(exit 0)"), waited.text)
  done(s)
end

def started_source(seen: List[H.Seen]) -> String
  sources: List[String] = []
  for one in seen
    case one.event
      Protocol.Event.TurnStarted(started) -> sources = sources.push(started.source.unwrap_or("user"))
      _ -> nil
    end
  end

  return "" if sources.empty?

  sources.last
end

def test_job_routes_are_authenticated_and_scoped_to_the_session() -> Result[Void]
  H.using(H.Setup(replies: ["bg_bash.sse", "text.sse", "text.sse"], approvals: false)) do |h|
    session = try H.new_session(h)
    other = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    path = Protocol.jobs_path(session)
    try Test.eq((try H.call(h, "GET", path, "", [])).status, 401)
    try Test.eq((try H.get(h, Protocol.jobs_path("missing"))).status, 404)
    listed = try Protocol.decode_job_list((try H.get(h, path)).text)
    try Test.eq(listed.jobs.map { |job| job.state }, ["running"])
    id = listed.jobs[0].id
    try Test.eq((try Protocol.decode_job_list((try H.get(h, Protocol.jobs_path(other))).text)).total, 0)
    try Test.eq((try H.get(h, Protocol.job_output_path(other, id))).status, 404)
    try Test.eq((try H.post(h, Protocol.kill_job_path(other, id), "")).status, 404)
    killed = try H.post(h, Protocol.kill_job_path(session, id), "")
    _ = try Protocol.decode_job_text(killed.text)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    ended = try Protocol.decode_job_list((try H.get(h, path)).text)
    try Test.eq(ended.jobs[0].state, "exited")
    output = try Protocol.decode_job_text((try H.get(h, Protocol.job_output_path(session, id))).text)
    Test.assert(output.text.include?("offset"), output.text)
  end
end
