## Job notes that reached a running session survive a server restart and are delivered once.

import Protocol from "pkg/protocol/protocol"
import H from "support/harness"

def count_of(text: String, needle: String) -> Int = text.split(needle).size - 1

def continued(again: H.Harness, session: String) -> Result[Void]
  _ = try H.send(again, session, "Continue.")
  sub = try H.subscribe(again, session)
  sub = try H.until(sub, Protocol.EventKind.TurnFinished)
  H.close(sub)
  messages = try H.request_messages(again, 3)
  sent = messages.map { |m| JSON.encode(m) }.join("\n")
  try Test.assert(sent.include?("landed"), "the pending job note was lost on restart")
  try Test.eq(count_of(sent, "[background job job-1 finished]"), 1)
  ok()
end

def test_a_job_note_queued_into_a_held_turn_survives_restart() -> Result[Void]
  setup = H.Setup(replies: ["bg_bash.sse", "text.sse@hold", "text.sse"], approvals: false)
  H.using(setup) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    try File.write_text("#{h.work}/go", "")
    sub = try H.until(sub, Protocol.EventKind.MessageQueued)
    H.close(sub)

    H.restarted(h, setup, "", ->(again) { continued(again, session) })
  end
end
