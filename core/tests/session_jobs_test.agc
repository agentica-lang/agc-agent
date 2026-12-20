import Config from "../src/config/config"
import Sessions from "../src/session/session"
import Store from "../src/session/store"
import Spec from "../src/tools/spec"

def job_of(session: String) -> Spec.JobInfo
  Spec.JobInfo(
    id: "job-#{session}",
    command: "true",
    state: "exited",
    status: "exit 0",
    started_ms: 1000,
    ended_ms: some(2000),
  )
end

def listing_of(session: String) -> Result[Spec.JobListing]
  return error("the child's port is down") if session == "c1"

  job = job_of(session)
  ok(Spec.JobListing(infos: [], older_running: [], total: 1, all: [job]))
end

def fake_jobs() -> Spec.Jobs
  Spec.Jobs(
    start: ->(_s) { error("unused") },
    list: ->(session) { listing_of(session) },
    output: ->(_session, _id, _offset) { error("unused") },
    info: ->(_session, _id) { error("unused") },
    page: ->(_session, _id, _read) { error("unused") },
    wait: ->(_session, _id, _ms) { error("unused") },
    kill: ->(_session, _id) { error("unused") },
    forget: ->(_session) { ok() },
    stop_all: -> {
    },
  )
end

# With fabricated headers p -> c -> g (a grandchild Finn itself refuses to start), the descendants walk is
# transitive and a child whose port fails is skipped: the parent's and the grandchild's jobs come back, the
# child's does not. Asked alone, the failing child propagates its error.
def test_session_jobs_walks_descendants_and_skips_a_failing_child() -> Result[Void]
  options = Config.Options(
    state_dir: "/memory/state",
    data_dir: "/memory",
    providers: {},
    provider: "local",
    model: "m",
    env: ->(_name: String) { error("unset") },
  )

  dir = Sessions.folder(options)
  port = Store.memory([dir])
  parent = Store.Header(id: "p1", cwd: "/", model: "m", created_ms: 0)
  _ = try Store.create(port, dir, parent)
  _ = try Store.create(port, dir, parent.with(id: "c1", parent: some("p1"), retained: true))
  _ = try Store.create(port, dir, parent.with(id: "g1", parent: some("c1"), retained: true))

  # Sessions.start always installs the real jobs board; the fake rides in a copy with the same registry.
  sessions = Sessions.start(options, some(port))
  fake = sessions.with(options: sessions.options.with(jobs: some(fake_jobs())))

  alone = try Sessions.session_jobs(fake, some("p1"), false)
  descendants = try Sessions.session_jobs(fake, some("p1"), true)
  failed = Sessions.session_jobs(fake, some("c1"), false)
  Sessions.stop(sessions)

  try Test.eq(alone.map { |entry| entry.session }, ["p1"])
  try Test.eq(descendants.map { |entry| entry.session }, ["p1", "g1"])
  try Test.eq(descendants.map { |entry| entry.id }, ["job-p1", "job-g1"])
  Test.eq(failed.ok?, false)
end

# A child still works while its parent is deleted: the job that it starts after the jobs of the family were forgotten,
# here as the file of the parent goes, ends with the child.
def test_a_job_that_a_child_starts_during_the_delete_ends_with_it() -> Result[Void]
  tmp = System.env("TMPDIR").unwrap_or("/tmp")
  base = "#{tmp}/agc-session-jobs-#{Random.int(0, 999999999)}"
  try Dir.mkdir_private(base)
  options = Config.Options(
    state_dir: base,
    data_dir: base,
    providers: {},
    provider: "local",
    model: "m",
    env: ->(_name: String) { error("unset") },
  )

  dir = Sessions.folder(options)
  try Dir.mkdir(dir)
  boards: Channel[Spec.Jobs] = Channel.new(1)
  started: Channel[Result[String]] = Channel.new(1)
  start = Spec.JobStart(
    session: "c1",
    command: "sleep 60",
    root: "/",
    words: ["sleep", "60"],
    timeout_ms: none,
    notify: ->(_id: String, _text: String) { ok() },
  )

  memory = Store.memory([dir])
  port = memory.with(
    remove: ->(path: String) {
      case boards.recv(0)
        ok(jobs) -> _ = started.send(jobs.start.call(start), 0)
        error(_) -> nil
      end

      memory.remove.call(path)
    },
  )

  parent = Store.Header(id: "p1", cwd: "/", model: "m", created_ms: 0)
  _ = try Store.create(port, dir, parent)
  _ = try Store.create(port, dir, parent.with(id: "c1", parent: some("p1"), retained: true))
  tasks = Task.pending_count()
  sessions = Sessions.start(options, some(port))
  jobs = sessions.options.jobs.unwrap!
  _ = boards.send(jobs, 0)
  try Sessions.delete(sessions, "p1")
  try Test.assert((try started.recv(0)).ok?, "the job did not start")
  left = (try jobs.list.call("c1")).total
  Sessions.stop(sessions)
  # The watcher of the killed job ends a beat later, with nothing that tells it: nothing comes on `started` any more.
  for _try in 1..500
    break if Task.pending_count() <= tasks

    _ = started.recv(10)
  end

  _ = Path.remove(base)
  Test.eq(left, 0)
end
