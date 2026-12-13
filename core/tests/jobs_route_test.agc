## Functional tests for `GET /v1/sessions/:id/jobs`, `GET /v1/sessions/:id/jobs/:job/output` and
## `POST /v1/sessions/:id/jobs/:job/kill`, with a real session and a real background job.

import Protocol from "pkg/protocol/protocol"
import H from "support/harness"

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

    # The panel reads the tail every time, so its reply carries no offset footer; the panel draws lines, so the
    # newline that led the footer goes with it.
    try File.write_text("#{H.sessions(h)}/jobs/#{session}/job-9.out", "one\ntwo\n")
    tail = try Protocol.decode_job_text((try H.get(h, Protocol.job_output_path(session, "job-9"))).text)
    Test.eq(tail.text.split("\n"), ["one", "two"])
  end
end
