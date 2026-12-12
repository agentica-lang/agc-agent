## Background jobs: a `bash` call with `background: true` answers at once and the `job` tool reads, waits for and
## kills it; its output is readable while it runs (from an offset, only the new part), a finished job wakes its idle
## session with a note, a deny rule refuses it like a normal call, a restart lists it as lost, and stopping the
## server leaves none behind.

import Protocol from "pkg/protocol/protocol"
import Jobs from "../src/tools/jobs"
import Tools from "../src/tools/tools"
import H from "support/harness"

struct Setup
  base: String
  root: String
  ctx: Tools.Context
  ref: Jobs.Ref
end

def fake_env(name: String) -> Result[String]
  case name
    "PATH" -> System.env("PATH")
    _ -> error("not set")
  end
end

def setup() -> Result[Setup]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  base = "#{tmp}/agc-jobs-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(base)
  base = try Path.real(base)
  root = "#{base}/work"
  try Dir.mkdir(root)
  dir = "#{base}/jobs"
  ref = Jobs.start(dir)
  ctx = (try Tools.context(root, &fake_env, false)).with(session: some("s-jobtest"), jobs: some(Jobs.handle(ref, dir)))
  ok(Setup(base: base, root: root, ctx: ctx, ref: ref))
end

def done(s: Setup) -> Result[Void]
  Jobs.stop(s.ref)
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
  try Test.assert(listed.size == 1 and listed[0].state == "lost", listed.inspect)
  try Test.assert(listed[0].status.include?("restarted"), listed[0].status)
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
