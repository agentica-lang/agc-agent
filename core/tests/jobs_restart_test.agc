## Job notes that reached a running session survive a server restart and are delivered once.

import Protocol from "pkg/protocol/protocol"
import Store from "../src/session/store"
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

# After the restart: the startup replay tells the session the job again (its meta still says unnotified); the
# receipt the load rebuilt from the parked record answers it as already received, so no second turn carries the
# note. The notified write of that tell is the event: it proves the tell was processed before the counts below.
def told_once(again: H.Harness, session: String, told: Channel[String]) -> Result[Void]
  try Test.eq(told.recv(5000), ok("#{session} job-1"))
  sub = try H.subscribe(again, session)
  _ = try H.send(again, session, "Again.")
  sub = try H.until(sub, Protocol.EventKind.TurnFinished)
  H.close(sub)
  # The unread requests are the Continue turn's (before the restart) and the Again turn's (after it): the
  # background call's and the held reply's were taken before the stop, below.
  first = (try H.request_messages(again, 1)).map { |m| JSON.encode(m) }.join("\n")
  second = (try H.request_messages(again, 1)).map { |m| JSON.encode(m) }.join("\n")
  try Test.eq(count_of(first, "[background job job-1 finished]"), 1)
  try Test.eq(count_of(second, "[background job job-1 finished]"), 1)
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

# A job note parked directly in the stop window (the job ends after the stop, with the session idle) and then
# taken by the next user message keeps its receipt in the file (the parked record itself, the only acceptance
# record this path writes), so a restart that finds the job still unnotified does not tell it a second time.
# The meta is flipped back to unnotified by hand: the on-disk state of a crash between the wake landing (the
# user record that took the parked note) and the flag's write.
def test_a_parked_note_taken_by_a_user_message_is_not_told_twice_after_restart() -> Result[Void]
  told: Channel[String] = Channel.new(8)
  setup = H.Setup(
    replies: ["bg_bash.sse", "text.sse@hold", "text.sse", "text.sse", "text.sse"],
    approvals: false,
    job_told: some(->(who: String, id: String) { _ = told.send("#{who} #{id}", 1000) }),
  )

  H.using(setup) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    stopped = try Protocol.decode_stopped(
      (try H.post(h, Protocol.stop_path(session), "{\"turn_id\": \"#{last_turn_id(sub.seen)}\"}")).text,
    )

    try Test.assert(stopped.stopped, "the turn did not stop")
    _ = try H.idle(h, session)
    H.release(h)
    meta = "#{H.sessions(h)}/jobs/#{session}/job-1.json"
    try File.write_text("#{h.work}/go", "")
    # The note parks in the stop window (the `message_queued` event is its acceptance) and the actor writes its
    # record as notified: the write is the event to wait for before the flag is flipped by hand.
    sub = try H.until(sub, Protocol.EventKind.MessageQueued)
    try Test.eq(told.recv(5000), ok("#{session} job-1"))
    _ = try H.send(h, session, "Continue.")
    _ = try H.idle(h, session)
    H.close(sub)

    text = try File.read_text(meta)
    flipped = text.replace("\"notified\":true", "\"notified\":false")
    flipped = flipped.replace("\"notified\": true", "\"notified\": false")
    try Test.assert(flipped != text, "the meta of #{meta} held no notified flag to flip")
    try File.write_text(meta, flipped)
    H.restarted(h, setup, "", ->(again) { told_once(again, session, told) })
  end
end

def after_restart_note_once(again: H.Harness, session: String) -> Result[Void]
  _ = try H.send(again, session, "Continue.")
  sub = try H.subscribe(again, session)
  sub = try H.until(sub, Protocol.EventKind.TurnFinished)
  H.close(sub)
  sent = (try H.request_messages(again, 1)).map { |m| JSON.encode(m) }.join("\n")
  try Test.assert(sent.include?("landed"), "the job note was lost on restart")
  try Test.eq(count_of(sent, "[background job job-1 finished]"), 1)
  ok()
end

def stop_turn(h: H.Harness, session: String, sub: H.Sub) -> Result[Void]
  stopped = try Protocol.decode_stopped(
    (try H.post(h, Protocol.stop_path(session), "{\"turn_id\": \"#{last_turn_id(sub.seen)}\"}")).text,
  )

  try Test.assert(stopped.stopped, "the turn did not stop")
  ok()
end

# A job note queued into a held turn, then taken by `next_turn` when that turn is cut (`length`, so the
# agent ends without taking its queue): the user record of the next turn holds the joined queued texts, so a
# restart must consume the note's `pending` record from that delivery, not park it again for the next user
# message. The request after the restart holds the note once (the delivered turn's message), not twice.
def test_a_job_note_taken_by_next_turn_is_not_delivered_twice_after_restart() -> Result[Void]
  setup = H.Setup(replies: ["bg_bash.sse", "text_length.sse@hold", "text.sse", "text.sse"], approvals: false)
  H.using(setup) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    try File.write_text("#{h.work}/go", "")
    sub = try H.until(sub, Protocol.EventKind.MessageQueued)
    _ = try H.request_messages(h, 1)
    _ = try H.request_messages(h, 1)
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.idle(h, session)
    _ = try H.request_messages(h, 1)
    H.close(sub)

    H.restarted(h, setup, "", ->(again) { after_restart_note_once(again, session) })
  end
end

# A job note queued into a held turn, then parked by the stop of that turn: the `parked` record supersedes
# the note's `pending` record, so a restart before any user message parks it once, not twice.
def test_a_job_note_parked_by_a_stop_is_not_delivered_twice_after_restart() -> Result[Void]
  setup = H.Setup(replies: ["bg_bash.sse", "text.sse@hold", "text.sse"], approvals: false)
  H.using(setup) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    try File.write_text("#{h.work}/go", "")
    sub = try H.until(sub, Protocol.EventKind.MessageQueued)
    _ = try H.request_messages(h, 1)
    _ = try H.request_messages(h, 1)
    try stop_turn(h, session, sub)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.release(h)
    _ = try H.idle(h, session)
    H.close(sub)

    H.restarted(h, setup, "", ->(again) { after_restart_note_once(again, session) })
  end
end

# The user entry a note is the message of: the turn `next_turn` started from the queue.
def note_turn(nodes: List[Protocol.TreeNode]) -> Result[Int]
  for node in nodes
    return ok(node.id) if node.text.include?("[background job job-1 finished]")
  end

  error("no user message holds the job note")
end

# After the branch and the restart: nothing waits for the next user message, and the next turn's request carries the
# note no more than the history it branched to (which holds none: it went into the turn the branch left behind).
def no_note_after_the_branch(again: H.Harness, session: String) -> Result[Void]
  saved = try Store.load(Store.Ref(port: Store.disk(), path: H.session_file(again, session)))
  try Test.eq(saved.parked, [])
  try Test.eq(saved.pending, [])
  b = try H.subscribe(again, session)
  _ = try H.send(again, session, "Continue.")
  b = try H.until(b, Protocol.EventKind.TurnFinished)
  H.close(b)
  sent = (try H.request_messages(again, 1)).map { |m| JSON.encode(m) }.join("\n")
  try Test.assert(not sent.include?("[background job job-1 finished]"), "the note came back: #{sent}")
  ok()
end

# A note `next_turn` took from the queue of a cut turn is part of that turn's own message, so it is not a wake the
# session still waits for: branching back to the leaf before that message and restarting must not park it again
# from the `pending` record at the end of the selected history.
def test_a_note_taken_by_next_turn_does_not_come_back_after_a_branch_and_restart() -> Result[Void]
  setup = H.Setup(replies: ["bg_bash.sse", "text_length.sse@hold", "text.sse", "text.sse"], approvals: false)
  H.using(setup) do |h|
    session = try H.new_session(h)
    sub = try H.subscribe(h, session)
    _ = try H.send(h, session, "Run it in the background.")
    sub = try H.until(sub, Protocol.EventKind.TurnStarted)
    try File.write_text("#{h.work}/go", "")
    sub = try H.until(sub, Protocol.EventKind.MessageQueued)
    _ = try H.request_messages(h, 1)
    _ = try H.request_messages(h, 1)
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    _ = try H.idle(h, session)
    _ = try H.request_messages(h, 1)
    nodes = try tree(h, session)
    entry = try note_turn(nodes)
    _ = try H.post(h, Protocol.branch_path(session), Protocol.encode_branch(Protocol.Branch(entry: entry)))
    H.close(sub)

    H.restarted(h, setup, "", ->(again) { no_note_after_the_branch(again, session) })
  end
end

def tree(h: H.Harness, id: String) -> Result[List[Protocol.TreeNode]]
  ok((try Protocol.decode_session_tree((try H.get(h, Protocol.tree_path(id))).text)).nodes)
end
