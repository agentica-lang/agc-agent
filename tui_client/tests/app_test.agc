import Client from "pkg/client/client"
import Protocol from "pkg/protocol/protocol"
import TUI from "pkg/tui/tui"
import App from "../src/app"
import Approvals from "../src/approvals"
import Questions from "../src/questions"
import Args from "../src/args"
import Clipboard from "../src/clipboard"
import Editor from "../src/editor"
import Input from "../src/input"
import Logins from "../src/logins"
import Picker from "../src/picker"
import Prompt from "../src/prompt"
import Rate from "../src/rate"
import JobsPanel from "../src/jobs_panel"
import Status from "../src/status"
import Session from "../src/session"
import State from "../src/state"
import Transcript from "../src/transcript"

def test_keys_edit_the_prompt_and_the_view_draws_it() -> Result[Void]
  model = model_of(30, 6)
  for char in ["h", "i"]
    model = App.update(model, App.Msg.Key(TUI.Event.Char(char, TUI.Mods()))).model
  end

  try Test.eq(model.prompt, "hi")
  try Test.eq(rows(model).drop(1).take(3), ["─" * 30, "hi", "─" * 30])
  resized = App.update(model, App.Msg.Key(TUI.Event.Resize(20, 4))).model
  try Test.eq([resized.width, resized.height], [20, 4])
  Test.eq(rows(resized).size, 4)
end

def test_the_server_status_layout_is_drawn() -> Result[Void]
  layout = Protocol.StatusLine(left: ["model"], right: ["state"])
  display = Client.Display(mouse: true, clipboard: Protocol.ClipboardSetting(), statusline: some(layout))
  app = model_of(60, 8)
  backend = app.backend.with(display: -> { display })
  configured = App.configured(app.with(backend: backend, serving: "local/m"))
  row = rows(configured).last
  try Test.assert(row.start_with?("(local) m"), row)
  Test.assert(row.strip.end_with?("ready"), row)
end

def test_the_default_row_shows_the_quota_and_the_config_reorders_it() -> Result[Void]
  quota = Protocol.StatusSegments(segments: [Protocol.StatusSegment(name: "chatgpt.quota", text: "5h 62% · 7d 80%")])
  app = model_of(70, 8).with(serving: "chatgpt/m", status_segments: quota.segments)
  try Test.assert(rows(app).last.include?("ready · 5h 62% · 7d 80%"), rows(app).last)
  layout = Protocol.StatusLine(left: ["chatgpt.quota", "state"], right: ["model", "missing"])
  moved = app.with(statusline: some(layout))
  try Test.assert(rows(moved).last.start_with?("5h 62% · 7d 80% · ready"), rows(moved).last)
  narrow = rows(model_of(30, 8).with(serving: "chatgpt/m", status_segments: quota.segments)).last
  try Test.assert(narrow.start_with?("ready"), narrow)
  Test.assert(not narrow.include?("5h"), narrow)
end

def test_extension_status_is_drawn_and_stale_replies_are_ignored() -> Result[Void]
  layout = Protocol.StatusLine(left: ["extra"], right: ["model"])
  app = model_of(60, 8).with(statusline: some(layout), serving: "local/m", opened: 2)
  value = Protocol.StatusSegments(segments: [Protocol.StatusSegment(name: "extra", text: "5h 72%")])
  stale = App.update(app, App.Msg.StatusRead(1, "local/m", 0, ok(value))).model
  try Test.eq(stale.status_segments.size, 0)
  shown = App.update(app, App.Msg.StatusRead(2, "local/m", 0, ok(value))).model
  try Test.assert(rows(shown).last.start_with?("5h 72%"), rows(shown).last)
  changed = App.update(
    app.with(serving: "other/m", reading_status: true),
    App.Msg.StatusRead(2, "local/m", 0, ok(value)),
  ).model

  try Test.eq(changed.status_segments.size, 0)
  try Test.assert(changed.reading_status, "an old reply must not finish the new request")
  later = App.update(
    app.with(status_generation: 2, reading_status: true),
    App.Msg.StatusRead(2, "local/m", 1, ok(value)),
  ).model

  try Test.eq(later.status_segments.size, 0)
  Test.assert(later.reading_status, "a reply from an earlier request must be ignored")
end

def test_status_poll_loads_once_at_a_time_and_recovers_after_failure() -> Result[Void]
  layout = Protocol.StatusLine(left: ["extra"], right: [])
  value = Protocol.StatusSegments(segments: [Protocol.StatusSegment(name: "extra", text: "5h 72%")])
  model = model_of(60, 8)
  backend = model.backend.with(status_segments: ->(_id) { ok(value) })
  app = model.with(id: "s1", statusline: some(layout), backend: backend)
  first = App.update(app, App.Msg.StatusTick)
  try Test.eq(first.cmds.size, 1)
  try Test.eq(App.update(first.model, App.Msg.StatusTick).cmds.size, 0)
  shown = App.update(first.model, run(first.cmds[0])[0]).model
  try Test.assert(rows(shown).last.start_with?("5h 72%"), rows(shown).last)
  retry_backend = backend.with(status_segments: ->(_id) { error("connection lost") })
  next_poll = App.update(shown.with(backend: retry_backend), App.Msg.StatusTick)
  failed = App.update(next_poll.model, run(next_poll.cmds[0])[0]).model
  try Test.eq(failed.status_segments, value.segments)
  recovered = App.update(failed.with(backend: backend), App.Msg.StatusTick)
  try Test.eq(App.update(recovered.model, run(recovered.cmds[0])[0]).model.status_segments, value.segments)
  gone_backend = backend.with(status_segments: ->(_id) { error("no route", kind: "not_found", code: 404) })
  gone_poll = App.update(shown.with(backend: gone_backend), App.Msg.StatusTick)
  gone = App.update(gone_poll.model, run(gone_poll.cmds[0])[0]).model
  try Test.eq(App.update(gone, App.Msg.StatusTick).cmds.size, 0)
  Test.eq(App.subscriptions(gone).size, 2)
end

# The default row asks for the quota only in a ChatGPT session; a layout with the quota only does the same.
def test_the_quota_is_polled_only_in_a_chatgpt_session() -> Result[Void]
  local = model_of(60, 8).with(id: "s1", serving: "local/m")
  chatgpt = local.with(serving: "chatgpt/m")
  try Test.eq([App.subscriptions(local).size, App.subscriptions(chatgpt).size], [2, 3])
  only = some(Protocol.StatusLine(left: ["state", "chatgpt.quota"], right: ["model"]))
  try Test.eq(
    [App.subscriptions(local.with(statusline: only)).size, App.subscriptions(chatgpt.with(statusline: only)).size],
    [2, 3],
  )

  extra = some(Protocol.StatusLine(left: ["extra"], right: []))
  try Test.eq(App.subscriptions(local.with(statusline: extra)).size, 3)
  Test.eq(App.update(local, App.Msg.StatusTick).cmds.size, 0)
end

# A message queued into a running turn waits above the prompt; the turn's `message_delivered` moves it into the
# transcript as a user message, at the place of the event: after the answer or the tool call so far. It is matched by
# its message id.
def test_a_queued_message_becomes_a_user_message_once_delivered() -> Result[Void]
  model = model_of(60, 12).with(generation: 1, id: "s1", serving: "local/m", turn: true)
  event = ->(n: Int, e: Protocol.Event) { App.Msg.Stream(1, [Client.Item.Event(some(n), e)]) }
  queue = ->(id: String, text: String) {
    Protocol.Event.MessageQueued(Protocol.MessageQueued(turn_id: "t1", text: text, message_id: some(id)))
  }

  deliver = ->(id: String, text: String) {
    Protocol.Event.MessageDelivered(Protocol.MessageDelivered(turn_id: "t1", text: text, message_id: some(id)))
  }

  said = Protocol.Event.TextDelta(Protocol.TextDelta(text: "Working."))
  call = Protocol.ToolStarted(call_id: "c1", name: "bash", summary: "ls")
  ran = Protocol.ToolFinished(call_id: "c1", ok: true, summary: "ok", duration_ms: 1)
  step = ->(m: App.Model, n: Int, e: Protocol.Event) { App.update(m, event.call(n, e)).model }
  kinds = ->(m: App.Model) { m.entries.map { |e| e.kind } }
  start = step.call(step.call(model, 1, said), 2, queue.call("t1.1", "commit and push"))
  waiting = step.call(start, 3, queue.call("t1.2", "and tag"))
  try Test.assert(rows(waiting).any? { |row| row.include?("queued: commit and push") }, rows(waiting).join("\n"))
  try Test.eq(waiting.entries.select { |e| e.kind == Transcript.Kind.User }.size, 0)
  # The second is delivered first: it leaves by its id, not as the oldest.
  second = step.call(waiting, 4, deliver.call("t1.2", "and tag"))
  try Test.eq(second.waiting.map { |w| w.text }, ["commit and push"])
  try Test.eq(kinds.call(second), [Transcript.Kind.Assistant, Transcript.Kind.User])
  both = step.call(
    step.call(step.call(second, 5, Protocol.Event.ToolStarted(call)), 6, Protocol.Event.ToolFinished(ran)),
    7,
    deliver.call("t1.1", "commit and push"),
  )

  try Test.eq(both.waiting, [])
  try Test.eq(
    kinds.call(both),
    [Transcript.Kind.Assistant, Transcript.Kind.User, Transcript.Kind.Tool, Transcript.Kind.User],
  )

  try Test.assert(not rows(both).any? { |row| row.include?("queued:") }, rows(both).join("\n"))
  try Test.eq(both.entries.last.text, "commit and push")

  # One a turn did not read before it ended starts the next turn: it stays queued until that turn delivers it.
  late = step.call(both, 8, queue.call("t1.3", "too late"))
  done = Protocol.TurnFinished(turn_id: "t1", stop_reason: Protocol.StopReason.EndTurn)
  ended = step.call(late, 9, Protocol.Event.TurnFinished(done))
  try Test.eq(ended.waiting.map { |w| w.text }, ["too late"])
  next_turn = step.call(ended, 10, Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t2")))
  delivered = step.call(next_turn, 11, deliver.call("t1.3", "too late"))
  try Test.eq(delivered.waiting, [])
  Test.eq(delivered.entries.last.text, "too late")
end

# A wake that queues into the running turn reads as who answered, never as typed text; its delivery adds a notice,
# not a user message. A parked wake of an extension waits without an id until the user's turn takes it, and a turn a
# wake starts is named too.
def test_a_wake_queues_and_delivers_as_who_answered() -> Result[Void]
  model = model_of(60, 12).with(generation: 1, id: "s1", serving: "local/m", turn: true)
  event = ->(n: Int, e: Protocol.Event) { App.Msg.Stream(1, [Client.Item.Event(some(n), e)]) }
  queue = ->(id: String, text: String) {
    Protocol.Event.MessageQueued(
      Protocol.MessageQueued(turn_id: "t1", text: text, message_id: some(id), source: some("child:s2")),
    )
  }

  step = ->(m: App.Model, n: Int, e: Protocol.Event) { App.update(m, event.call(n, e)).model }
  waiting = step.call(model, 1, queue.call("t1.1", "an answer"))
  try Test.eq(waiting.waiting.map { |w| w.text }, ["an answer"])
  try Test.assert(rows(waiting).any? { |row| row.include?("child s2 answered") }, rows(waiting).join("\n"))
  try Test.assert(not rows(waiting).any? { |row| row.include?("an answer") }, rows(waiting).join("\n"))
  deliver = Protocol.MessageDelivered(turn_id: "t1", text: "an answer", message_id: some("t1.1"))
  delivered = step.call(waiting, 2, Protocol.Event.MessageDelivered(deliver))
  try Test.eq(delivered.waiting, [])
  try Test.eq(delivered.entries.select { |e| e.kind == Transcript.Kind.User }.size, 0)
  try Test.assert(delivered.entries.any? { |e| e.text == "child s2 answered" }, "the wake is a notice")
  parked = step.call(
    delivered,
    3,
    Protocol.Event.MessageQueued(Protocol.MessageQueued(turn_id: "", text: "async", source: some("extension"))),
  )

  try Test.assert(rows(parked).any? { |row| row.include?("extension answered") }, rows(parked).join("\n"))
  woken = step.call(
    parked,
    4,
    Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t9", source: some("extension"))),
  )

  try Test.assert(woken.entries.any? { |e| e.text == "extension answered" }, "the woken turn is named")
  user = step.call(parked, 4, Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t2")))
  try Test.assert(not rows(user).any? { |row| row.include?("extension answered") }, rows(user).join("\n"))
  Test.eq(user.waiting, [])
end

# A user's turn takes only the parked wakes: an id-less queue of an older server stays until its delivery, and a
# parked wake survives a turn a wake starts.
def test_a_user_turn_takes_only_the_parked_wakes() -> Result[Void]
  model = model_of(60, 12).with(generation: 1, id: "s1", serving: "local/m", turn: true)
  event = ->(n: Int, e: Protocol.Event) { App.Msg.Stream(1, [Client.Item.Event(some(n), e)]) }
  step = ->(m: App.Model, n: Int, e: Protocol.Event) { App.update(m, event.call(n, e)).model }
  old = Protocol.Event.MessageQueued(Protocol.MessageQueued(turn_id: "t1", text: "old hello"))
  parked = Protocol.Event.MessageQueued(Protocol.MessageQueued(turn_id: "", text: "async", source: some("extension")))

  waiting = step.call(step.call(model, 1, old), 2, parked)
  try Test.eq(waiting.waiting.map { |w| w.text }, ["old hello", "async"])
  woken = step.call(
    waiting,
    3,
    Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t9", source: some("extension"))),
  )

  try Test.eq(woken.waiting.map { |w| w.text }, ["old hello", "async"])
  try Test.assert(woken.entries.any? { |e| e.text == "extension answered" }, "the woken turn is named")
  user = step.call(woken, 4, Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t2")))
  try Test.eq(user.waiting.map { |w| w.text }, ["old hello"])
  try Test.assert(user.waiting.all? { |w| w.source.none? }, "only the parked wake is taken")
  try Test.assert(rows(user).any? { |row| row.include?("queued: old hello") }, rows(user).join("\n"))
  delivered = step.call(
    user,
    5,
    Protocol.Event.MessageDelivered(Protocol.MessageDelivered(turn_id: "t2", text: "old hello")),
  )

  try Test.eq(delivered.waiting, [])
  Test.eq(delivered.entries.last.text, "old hello")
end

# A turn that stopped before it read the queue drops it: the `queue_dropped` error clears what waited above the prompt.
def test_a_dropped_queue_leaves_the_prompt_area() -> Result[Void]
  model = model_of(60, 12).with(generation: 1, id: "s1", serving: "local/m", turn: true)
  queued = Protocol.MessageQueued(turn_id: "t1", text: "never read", message_id: some("t1.1"))
  waiting = App.update(
    model,
    App.Msg.Stream(1, [Client.Item.Event(some(1), Protocol.Event.MessageQueued(queued))]),
  ).model

  try Test.eq(waiting.waiting.size, 1)
  failure = Protocol.Failure(kind: Protocol.KIND_QUEUE_DROPPED, message: "1 queued message(s) were not sent")
  dropped = App.update(waiting, App.Msg.Stream(1, [Client.Item.Event(some(2), Protocol.Event.Error(failure))])).model
  try Test.eq(dropped.waiting, [])
  try Test.assert(not rows(dropped).any? { |row| row.include?("queued: never read") }, rows(dropped).join("\n"))
  try Test.assert(rows(dropped).any? { |row| row.include?("queue_dropped") }, rows(dropped).join("\n"))

  # A child's answer parks instead: it waits above the prompt until a user's turn takes it.
  step = ->(m: App.Model, n: Int, e: Protocol.Event) {
    App.update(m, App.Msg.Stream(m.generation, [Client.Item.Event(some(n), e)])).model
  }

  answer = Protocol.MessageQueued(turn_id: "t1", text: "done", message_id: some("t1.9"), source: some("child:s2"))
  ended = Protocol.TurnFinished(turn_id: "t1", stop_reason: Protocol.StopReason.Cancelled)
  both = step.call(waiting, 11, Protocol.Event.MessageQueued(answer))
  stopped = step.call(step.call(both, 12, Protocol.Event.Error(failure)), 13, Protocol.Event.TurnFinished(ended))
  try Test.eq(stopped.waiting.map { |w| w.text }, ["done"])
  Test.eq(step.call(stopped, 14, Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t2"))).waiting, [])
end

# The footer shows the model's output speed: estimated while a reply streams, exact from the call's usage, and kept
# into the next turn.
def test_the_footer_shows_the_rate_of_the_output() -> Result[Void]
  model = model_of(100, 8).with(generation: 1, id: "s1", serving: "local/m")
  try Test.assert(not rows(model).last.include?("tok/s"), rows(model).last)
  event = ->(n: Int, e: Protocol.Event) { App.Msg.Stream(1, [Client.Item.Event(some(n), e)]) }
  # The call began streaming ten seconds ago; 360 chars were counted 900 ms ago, inside the last second, so this
  # piece's estimate takes the time since the first piece (no point falls outside that second).
  began = Time.monotonic_ms - 10_000
  counted = Rate.Streamed(first_ms: began, chars: 360, points: [Rate.Point(at_ms: began + 9_100, chars: 360)])
  streaming = model.with(streamed: some(counted))
  text = Protocol.Event.TextDelta(Protocol.TextDelta(text: "x" * 40))
  live = App.update(streaming, event.call(1, text)).model
  try Test.assert(rows(live).last.include?("~10 tok/s"), rows(live).last)
  used = Protocol.Usage(input: 1, output: 300, cache_read: 0, cache_write: 0, context: 1)
  usage = Protocol.Event.Usage(used.with(call_output: some(300), output_ms: some(1500)))
  done = App.update(live, event.call(2, usage)).model
  try Test.assert(rows(done).last.include?("· 200 tok/s"), rows(done).last)
  next_turn = App.update(done, event.call(3, Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t2")))).model
  try Test.eq(next_turn.streamed, none)
  Test.assert(rows(next_turn).last.include?("· 200 tok/s"), rows(next_turn).last)
end

# The items of the current stream are drawn and the stream is read again; those of an old stream are dropped.
def test_the_stream_of_the_current_generation_is_drawn_and_read_again() -> Result[Void]
  feed: Channel[Client.Item] = Channel.new(4)
  model = model_of(30, 6).with(generation: 2, feed: some(feed))
  text = Protocol.Event.TextDelta(Protocol.TextDelta(text: "hello"))
  step = App.update(model, App.Msg.Stream(2, [Client.Item.Event(some(1), text)]))
  try Test.eq(step.model.entries.map { |entry| entry.text }, ["hello"])
  try Test.eq(step.cmds.size, 1)
  try Test.assert(rows(step.model).include?("hello"), "the answer is drawn")
  old = App.update(model, App.Msg.Stream(1, [Client.Item.Event(some(1), text)]))
  try Test.eq(old.model.entries.size, 0)
  Test.eq(old.cmds.size, 0)
end

# Enter sends from a command; the stream waits until the reply, so the message is drawn before its answer, and a
# message that was not sent goes back to the prompt.
def test_a_message_is_sent_by_a_command_and_the_stream_waits_for_its_reply() -> Result[Void]
  feed: Channel[Client.Item] = Channel.new(4)
  model = model_of(30, 8).with(id: "s1", generation: 1, feed: some(feed), prompt: "hi")
  sending = App.update(model, enter())
  try Test.eq([sending.model.prompt, "#{texts(sending.model.outbox)}", "#{sending.cmds.size}"], ["", "[\"hi\"]", "1"])
  text = Protocol.Event.TextDelta(Protocol.TextDelta(text: "hello"))
  held = App.update(sending.model, App.Msg.Stream(1, [Client.Item.Event(some(1), text)]))
  try Test.eq([held.model.entries.size, held.cmds.size], [0, 0])
  replied = App.update(
    held.model,
    App.Msg.Sent(0, State.Outgoing(text: "hi"), ok(Protocol.MessageAccepted(turn_id: "t1"))),
  )

  try Test.eq(replied.model.entries.map { |entry| entry.text }, ["hi", "hello"])
  try Test.eq([replied.model.turn, replied.model.held.empty?], [true, true])
  try Test.eq(replied.cmds.size, 1)
  failed = App.update(
    sending.model,
    App.Msg.Sent(0, State.Outgoing(text: "hi"), error("down", kind: "client.unreachable")),
  )

  try Test.eq(
    [failed.model.prompt, failed.model.entries.last.text],
    ["hi", "error: the message was not sent: down: hi"],
  )

  late = App.update(
    sending.model,
    App.Msg.Sent(0, State.Outgoing(text: "hi"), error("slow", kind: Client.KIND_TIMEOUT)),
  )

  try Test.eq(late.model.entries.last.text, "error: the message may not have been sent (slow): hi")
  stale = App.update(
    sending.model.with(opened: 1),
    App.Msg.Sent(0, State.Outgoing(text: "hi"), ok(Protocol.MessageAccepted(turn_id: "t1"))),
  )

  Test.eq(stale.model.entries.size, 0)
end

# A message of another client (the OpenCode app) is drawn as its turn starts. One this client sent, one it read in the
# history of a session whose turn is replayed and one of the queue, which its delivery draws, are drawn once.
def test_a_message_of_another_client_is_drawn_once() -> Result[Void]
  image = Protocol.ImageInfo(media_type: "image/png", size: 1, name: some("a.png"))
  message = Protocol.StartedMessage(id: "m1", text: "from the phone", images: [image])
  started = Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t1", messages: [message]))
  step = ->(m: App.Model, n: Int, e: Protocol.Event) {
    App.update(m, App.Msg.Stream(m.generation, [Client.Item.Event(some(n), e)])).model
  }

  said = ->(m: App.Model) { m.entries.select { |e| e.kind == Transcript.Kind.User }.map { |e| e.text } }
  shown = ["from the phone\n[Image: a.png]"]
  model = model_of(60, 12).with(generation: 1, id: "s1")
  try Test.eq(said.call(step.call(model, 1, started)), shown)

  # The note of a job that a stop left waiting hides nothing.
  note = Protocol.MessageQueued(turn_id: "t0", text: "done", message_id: some("t0.1"), source: some("job:j1"))
  try Test.eq(said.call(step.call(step.call(model, 1, Protocol.Event.MessageQueued(note)), 2, started)), shown)

  sending = App.update(model.with(prompt: "mine"), enter()).model
  held = step.call(sending, 1, started)
  accepted = ok(Protocol.MessageAccepted(turn_id: "t1"))
  try Test.eq(said.call(App.update(held, App.Msg.Sent(0, State.Outgoing(text: "mine"), accepted)).model), ["mine"])

  # The turn before it ends while the message is on its way.
  ended = Protocol.TurnFinished(turn_id: "t0", stop_reason: Protocol.StopReason.EndTurn)
  crossed = step.call(step.call(sending.with(turn: true), 1, Protocol.Event.TurnFinished(ended)), 2, started)
  try Test.eq(said.call(App.update(crossed, App.Msg.Sent(0, State.Outgoing(text: "mine"), accepted)).model), ["mine"])

  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m",
    last_event_id: 5,
    turn_id: some("t1"),
    turn_from_event_id: some(4),
    pending_approvals: [],
    history: [Protocol.Message(role: Protocol.Role.User, text: "from the phone", images: [image])],
  )

  reading = model.with(backend: Client.unreachable_backend().with(session: ->(_id: String) { ok(session) }))
  attached = step.call(reading, 1, Protocol.Event.Resync)
  Task.await(attached.stream.unwrap!)
  try Test.eq(said.call(step.call(attached, 5, started)), shown)

  queued = Protocol.MessageQueued(turn_id: "t0", text: "later", message_id: some("t0.1"))
  waiting = step.call(model.with(turn: true), 1, Protocol.Event.MessageQueued(queued))
  late = Protocol.TurnStarted(turn_id: "t1", messages: [Protocol.StartedMessage(id: "m2", text: "later")])
  begun = step.call(waiting, 2, Protocol.Event.TurnStarted(late))
  delivered = Protocol.MessageDelivered(turn_id: "t1", text: "later", message_id: some("t0.1"))
  Test.eq(said.call(step.call(begun, 3, Protocol.Event.MessageDelivered(delivered))), ["later"])
end

# Ctrl+V reads the clipboard's image with the program of the display, off the screen's task, and the draft shows it as
# `[Image N]`; the images go beside the text in the order of their tokens, the token of an image taken out of the draft
# sends nothing, and the transcript shows `[Image: name]`.
def test_clipboard_images_are_attached_by_ctrl_v_and_sent_in_the_order_of_the_text() -> Result[Void]
  pictures: Channel[Bytes] = Channel.new(2)
  _ = pictures.send("one".bytes, 0)
  _ = pictures.send("two".bytes, 0)
  programs: Channel[String] = Channel.new(2)
  sent: Channel[Protocol.SendMessage] = Channel.new(2)
  backend = model_of(60, 12).backend.with(
    send_message: ->(_id: String, text: String, images: List[Protocol.ImageInput]) {
      _ = sent.send(Protocol.SendMessage(text: text, images: some(images)), 0)
      ok(Protocol.MessageAccepted(turn_id: "t1"))
    },
  )

  model = model_of(60, 12).with(
    id: "s1",
    backend: backend,
    host: Clipboard.Host(wayland: true, tools: ["wl-paste"]),
    read_image: ->(argv: List[String]) {
      _ = programs.send(argv.join(" "), 0)
      pictures.recv(0)
    },
  )

  shown = model
  for piece in ["compare ", "ctrl+v", " and ", "ctrl+v"]
    if piece == "ctrl+v"
      pasting = App.update(shown, ctrl("v"))
      try Test.eq(pasting.cmds.size, 1)
      shown = App.update(pasting.model, run(pasting.cmds[0])[0]).model
    else
      shown = App.update(shown, App.Msg.Key(TUI.Event.Paste(piece))).model
    end
  end

  try Test.eq(shown.prompt, "compare [Image 1] and [Image 2]")
  try Test.eq(programs.recv(0), ok("wl-paste --no-newline --type image/png"))
  one = Client.image_of("one".bytes, "clipboard.png")
  two = Client.image_of("two".bytes, "clipboard.png")
  without_first = shown.with(prompt: "compare  and [Image 2]")
  drafts = [shown, without_first]
  wanted = [[one, two], [two]]
  wanted_text = ["compare [Image 1] and [Image 2]", "compare  and [Image 2]"]
  for at in 0...2
    sending = App.update(drafts[at], enter())
    replied = App.update(sending.model, run(sending.cmds[0])[0]).model
    try Test.eq(sent.recv(0), ok(Protocol.SendMessage(text: wanted_text[at], images: some(wanted[at]))))
    try Test.eq(replied.entries.last.text.split("\n").drop(1), wanted[at].map { |_i| "[Image: clipboard.png]" })
    try Test.eq([replied.prompt, "#{replied.pastes.size}"], ["", "0"])
  end

  Test.eq(texts(App.update(shown.with(prompt: "[Image 2]"), enter()).model.outbox), ["[Image 2]"])
end

# A refusal of the server leaves the draft, its token and its image as they were, with the reason of the server: the
# same message goes again once the user changed what the server did not take.
def test_a_message_that_the_server_refuses_keeps_its_draft_and_images() -> Result[Void]
  image = Client.image_of("one".bytes, "clipboard.png")
  reason = "the model takes no images: set images on in the model's config"
  model = model_of(60, 12).with(id: "s1", prompt: "what is [Image 1]?", pastes: [Input.image_paste([], image)])
  sending = App.update(model, enter())
  try Test.eq([sending.model.prompt, "#{sending.model.pastes.size}"], ["", "0"])
  refused = App.update(
    sending.model,
    App.Msg.Sent(0, sending.model.outbox[0], error(reason, kind: "image.unsupported")),
  )

  try Test.eq(refused.model.prompt, "what is [Image 1]?")
  try Test.eq(refused.model.pastes, [Input.image_paste([], image)])
  try Test.assert(refused.model.entries.last.text.include?(reason), refused.model.entries.last.text)
  again = App.update(refused.model, enter()).model
  try Test.eq(again.outbox[0].images, [image])
  Test.eq(again.outbox[0].text, "what is [Image 1]?")
end

# No image in the clipboard, no program for it, or SSH: a note that says what to do, and the draft does not change.
def test_ctrl_v_without_an_image_only_says_what_to_do() -> Result[Void]
  draft = model_of(60, 12).with(
    id: "s1",
    prompt: "draft",
    cursor: 5,
    host: Clipboard.Host(x11: true, tools: ["xclip"]),
  )

  empty = draft.with(read_image: ->(_argv: List[String]) { error("exit code 1") })
  pasting = App.update(empty, ctrl("v"))
  failed = App.update(pasting.model, run(pasting.cmds[0])[0]).model
  try Test.assert(failed.entries.last.text.include?("no PNG image in the clipboard"), failed.entries.last.text)
  try Test.assert(failed.entries.last.text.include?("@path"), failed.entries.last.text)
  try Test.eq([failed.prompt, "#{failed.pastes.size}"], ["draft", "0"])
  for host in [Clipboard.Host(), Clipboard.Host(wayland: true, ssh: true, tools: ["wl-paste"])]
    refused = App.update(draft.with(host: host), ctrl("v"))
    try Test.eq(refused.cmds.size, 0)
    try Test.assert(refused.model.entries.last.text.include?("@path"), refused.model.entries.last.text)
    try Test.eq([refused.model.prompt, "#{refused.model.pastes.size}"], ["draft", "0"])
  end

  Test.eq(
    Clipboard.image_command(draft.host),
    some(["xclip", "-selection", "clipboard", "-target", "image/png", "-out"]),
  )
end

# An image file named with `@` is attached when the message is sent, read from the folder of the session; a file that
# is not there stays text; a message with an image does not wait for the end of a turn.
def test_an_image_file_named_with_an_at_goes_with_the_message() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/finn-images-test-#{System.pid}"
  try Dir.mkdir_private(dir)
  try File.write_text("#{dir}/photo.png", "png bytes")
  model = model_of(60, 12).with(id: "s1", cwd: dir, prompt: "see @photo.png and @gone.png and @notes.md")
  sending = App.update(model, enter()).model
  try Test.eq(sending.outbox[0].images, [Client.image_of("png bytes".bytes, "photo.png")])
  try Test.eq(sending.outbox[0].text, "see @photo.png and @gone.png and @notes.md")
  later = App.update(sending.with(turn: true, prompt: "also @photo.png"), alt_enter()).model
  _ = Path.remove(dir)
  Test.eq([later.follow_ups.size.to_s, later.prompt], ["0", "also @photo.png"])
end

# The transcript, live and from the history, shows an image as `[Image: name]`.
def test_the_transcript_shows_images_as_a_line_each() -> Result[Void]
  info = Protocol.ImageInfo(media_type: "image/png", size: 3, name: some("a.png"))
  history = [Protocol.Message(role: Protocol.Role.User, text: "", images: [info])]
  try Test.eq(Transcript.from_history(history).map { |entry| entry.text }, ["[Image: a.png]"])
  model = model_of(60, 12).with(id: "s1", generation: 1, turn: true)
  delivered = Protocol.MessageDelivered(turn_id: "t1", text: "look", images: [info])
  shown = App.update(
    model,
    App.Msg.Stream(1, [Client.Item.Event(some(1), Protocol.Event.MessageDelivered(delivered))]),
  )

  Test.eq(shown.model.entries.map { |entry| entry.text }, ["look\n[Image: a.png]"])
end

# An image token goes through the editor as text and comes back with its image.
def test_an_image_token_goes_to_the_editor_and_back_with_its_image() -> Result[Void]
  folder = "#{System.env("TMPDIR").unwrap_or("/tmp")}/tui-editor-#{Random.int(0, 999_999_999)}"
  try Dir.mkdir_private(folder)
  image = Client.image_of("one".bytes, "clipboard.png")
  paste = Input.image_paste([], image)
  draft = model_of(40, 8).with(
    id: "s1",
    prompt: "look #{paste.text} now",
    pastes: [paste],
    editor: "true",
    edits: Editor.folder_of(folder, Time.now_ms / 1000),
  )

  opening = App.update(draft, ctrl("g"))
  back = App.update(opening.model, run(opening.cmds[0])[0]).model
  _ = Path.remove(folder)
  try Test.eq(back.prompt, "look [Image 1] now")
  try Test.eq(back.pastes, [paste])
  Test.eq(App.update(back, enter()).model.outbox[0].images, [image])
end

# A message whose images are files named with `@` goes as the text alone, once, when the server refuses them, with a
# note; an image of Ctrl+V is refused as it is (the test of the refusal above). Punctuation around the name is not part
# of it. A late read of the clipboard does not write into another session.
def test_at_images_fall_back_to_text_and_a_command_takes_no_image() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/finn-images-test-#{System.pid}-text"
  try Dir.mkdir_private(dir)
  try File.write_text("#{dir}/logo.png", "png bytes")
  prompt = "why does (@logo.png) look blurry?"
  model = model_of(60, 12).with(id: "s1", cwd: dir, prompt: prompt)
  sending = App.update(model, enter()).model
  _ = Path.remove(dir)
  try Test.eq(sending.outbox[0].images, [Client.image_of("png bytes".bytes, "logo.png")])
  refusal: Result[Protocol.MessageAccepted] = error("no images", kind: Protocol.KIND_IMAGE_INVALID)
  again = App.update(sending, App.Msg.Sent(0, sending.outbox[0], refusal))
  try Test.eq([again.model.outbox.size.to_s, again.cmds.size.to_s], ["1", "1"])
  try Test.eq(again.model.outbox[0], State.Outgoing(text: prompt))
  try Test.eq(again.model.entries.last.text, "sent as text, without its images: no images")

  image = Client.image_of("one".bytes, "clipboard.png")
  stale = App.update(model_of(40, 8).with(opened: 1), App.Msg.Imaged(0, ok(image))).model
  try Test.eq([stale.prompt, "#{stale.pastes.size}"], ["", "0"])
  for line in ["!ls [Image 1]", "/model [Image 1]"]
    refused = App.update(model.with(prompt: line, pastes: [Input.image_paste([], image)]), enter())
    try Test.eq(
      [refused.model.prompt, "#{refused.model.pastes.size}", "#{refused.model.outbox.size}"],
      [line, "1", "0"],
    )

    try Test.assert(refused.model.entries.last.text.include?("takes no images"), refused.model.entries.last.text)
  end

  ok()
end

# Messages typed one after another go one at a time, in order; Esc before the turn started stops it once it has.
def test_messages_go_in_order_and_an_early_stop_waits_for_the_turn() -> Result[Void]
  model = model_of(30, 8).with(id: "s1")
  steps: List[TUI.Step[App.Model, App.Msg]] = []
  for text in ["one", "two", "three"]
    step = App.update(model.with(prompt: text), enter())
    model = step.model
    steps = steps.push(step)
  end

  try Test.eq(steps.map { |step| step.cmds.size }, [1, 0, 0])
  try Test.eq(texts(model.outbox), ["one", "two", "three"])
  stopping = App.update(model, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model
  try Test.eq([stopping.stop_wanted, stopping.stopping], [true, false])
  replied = App.update(
    stopping,
    App.Msg.Sent(0, State.Outgoing(text: "one"), ok(Protocol.MessageAccepted(turn_id: "t1"))),
  )

  try Test.eq([replied.model.turn, replied.model.stopping, replied.model.stop_wanted], [true, true, false])
  try Test.eq(texts(replied.model.outbox), ["two", "three"])
  # The next send (to a server that is not there) is of "two".
  sent = replied.cmds.flat_map { |cmd| run(cmd) }.select { |msg| sent_text(msg) == "two" }
  Test.eq(sent.size, 1)
end

# F2 sets the next thinking level, one change on its way at a time: the reply sends the latest level wanted,
# one note says where it settled, and a failure with nothing newer goes back to the server's level.
def test_f2_sends_one_level_at_a_time() -> Result[Void]
  model = model_of(30, 6)
  steps: List[Int] = []
  for _ in 0...3
    step = App.update(model, f2())
    model = step.model
    steps = steps.push(step.cmds.size)
  end

  try Test.eq(steps, [1, 0, 0])
  try Test.eq([model.effort, model.level_sending], [some("high"), some("low")])

  first = App.update(model, App.Msg.Leveled(ok()))
  try Test.eq(
    [first.model.confirmed, first.model.level_sending, some("#{first.cmds.size}")],
    [some("low"), some("high"), some("1")],
  )

  settled = App.update(first.model, App.Msg.Leveled(ok()))
  try Test.eq([settled.model.confirmed, settled.model.level_sending], [some("high"), none])
  try Test.eq(settled.model.entries.map { |entry| entry.text }, ["thinking high from the next turn"])
  failed = App.update(
    App.update(settled.model, f2()).model,
    App.Msg.Leveled(error("down", kind: "client.unreachable")),
  )

  Test.eq([failed.model.effort, failed.model.level_sending], [some("high"), none])
end

# `/thinking LEVEL` and `/model NAME` change the session on the server, `/thinking` says its level, and `/compact`
# gives the outcome of the server's summary as a note.
def test_the_session_commands_change_the_session() -> Result[Void]
  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "other-model",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
    effort: some("high"),
    provider: "p",
  )

  changes: Channel[Protocol.UpdateSession] = Channel.new(4)
  backend = Client.unreachable_backend().with(
    session: ->(_id: String) { ok(session) },
    update_session: ->(_id: String, change: Protocol.UpdateSession) {
      _ = changes.send(change, 0)
      ok()
    },
    list_providers: -> { ok(Protocol.ProviderList(provider: "p", providers: [])) },
    refresh_models: -> { ok("ChatGPT models: gpt-6.3-astra") },
    compact: ->(_id: String) { ok(true) },
  )

  model = model_of(80, 20).with(backend: backend, id: "s1")
  notes: List[String] = []
  for line in ["/thinking high", "/thinking", "/model other-model", "/thinking max"]
    model = App.update(model.with(prompt: line, cursor: line.size), enter()).model
    notes = notes.push(model.entries.last.text)
  end

  try Test.eq(
    notes,
    [
      "thinking high from the next turn",
      "thinking high",
      "model other-model from the next turn",
      "the thinking level is one of low, medium, high, default",
    ],
  )

  try Test.eq([model.prompt, model.serving], ["/thinking max", "p/other-model"])
  try Test.assert(model.effort == some("high"), "the level is high")
  try Test.eq([(try changes.recv(0)).effort, (try changes.recv(0)).model], [some("high"), some("other-model")])
  refresh = App.update(model.with(prompt: "/model refresh", cursor: 14), enter())
  updated = App.update(refresh.model, run(refresh.cmds[0])[0]).model
  try Test.eq(updated.entries.last.text, "ChatGPT models: gpt-6.3-astra")
  try Test.eq(updated.serving, model.serving)
  try Test.eq(changes.empty?, true)
  compacting = App.update(model.with(prompt: "/compact", cursor: 8), enter())
  try Test.eq(compacting.model.entries.last.text, "compacting the history")
  done = App.update(compacting.model, run(compacting.cmds[0])[0]).model
  # A fold that happens gets no second note here: its `compaction_finished` event notes it (a fake backend sends none).
  try Test.eq(done.entries.last.text, "compacting the history")
  down = model.with(backend: backend.with(compact: ->(_id: String) { error("busy", kind: "session.busy") }))
  failing = App.update(down.with(prompt: "/compact", cursor: 8), enter())
  failed = App.update(failing.model, run(failing.cmds[0])[0]).model
  Test.eq(failed.entries.last.text, "error: busy")
end

# A running turn spins in the top rule.
def test_a_turn_spins_in_the_rule() -> Result[Void]
  turn = model_of(30, 6).with(turn: true)
  try Test.eq(App.subscriptions(turn).size, 2)
  spun = App.update(turn, App.Msg.Spin).model
  Test.eq(rows(spun)[1].slice(0, 12), "── ⠙ Working")
end

# The model's todo list shows as a notice, one item a line, from its event and from the session read after a move.
# `/profile NAME` changes the profile and the status line names it, with the server's warnings as notices; a refusal
# while a turn runs is shown.
def test_the_profile_command_changes_the_footer() -> Result[Void]
  warned = Protocol.Profile(name: "ro", source: "user", warnings: ["profile ro: no tool is named gerp"])
  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
    provider: "local",
    profile: some(warned),
  )

  backend = Client.unreachable_backend().with(
    session: ->(_id: String) { ok(session) },
    update_session: ->(_id: String, _change: Protocol.UpdateSession) { ok() },
  )

  done = App.update(
    model_of(60, 12).with(backend: backend, id: "s1", prompt: "/profile ro", cursor: 11),
    enter(),
  ).model

  drawn = rows(done).join("\n")
  try Test.assert(drawn.include?("ro · (local) m") and drawn.include?("no tool is named gerp"), drawn)
  busy = backend.with(
    update_session: ->(_id: String, _change: Protocol.UpdateSession) {
      error("a turn is running: change the profile after it", kind: Protocol.KIND_SESSION_BUSY)
    },
  )

  typed = model_of(60, 12).with(backend: busy, id: "s1", prompt: "/profile ro", cursor: 11)
  refused = rows(App.update(typed, enter()).model).join("\n")
  Test.assert(refused.include?("change the profile after it"), refused)
end

# `/rename TITLE` sends the title for the session and says so; a refusal of the server is shown.
def test_the_rename_command_sends_the_title() -> Result[Void]
  backend = Client.unreachable_backend().with(
    update_session: ->(_id: String, change: Protocol.UpdateSession) {
      return ok() if change.title == some("Fix it")

      error("the title was #{change.title}")
    },
  )

  done = App.update(
    model_of(60, 12).with(backend: backend, id: "s1", prompt: "/rename Fix it", cursor: 14),
    enter(),
  ).model

  drawn = rows(done).join("\n")
  Test.assert(drawn.include?("session named Fix it"), drawn)
end

# The status line names the session's profile, unless it is the built-in `build`.
# The session's slash commands are suggested after `/` with the clients' own, and Tab completes one; `/help` reads
# them again.
def test_the_session_commands_are_suggested() -> Result[Void]
  custom = [Client.Usage(name: "/review", args: "[TEXT]", about: "Review a change")]
  typed = model_of(80, 20).with(id: "s1", custom: custom, prompt: "/rev", cursor: 4)
  try Test.assert(rows(typed).any? { |row| row.include?("Review a change") }, rows(typed).join("\n"))
  try Test.eq(App.update(typed, tab()).model.prompt, "/review ")
  listed = Protocol.CommandList(commands: [Protocol.CommandInfo(name: "plan", source: "user", description: "Plan it")])
  backend = Client.unreachable_backend().with(list_commands: ->(_id: String) { ok(listed) })
  helped = App.update(typed.with(backend: backend, prompt: "/help", cursor: 5), enter()).model
  Test.assert(
    helped.side.unwrap!.lines.any? { |line| line.include?("Plan it") },
    "the help in the panel reads the commands again",
  )
end

def test_the_footer_names_the_profile() -> Result[Void]
  for profile in [
    Protocol.Profile(name: "plan", source: "built-in"),
    Protocol.Profile(name: "build", source: "built-in"),
  ]
    session = Protocol.Session(
      id: "s1",
      cwd: ".",
      model: "m",
      last_event_id: 9,
      turn_id: none,
      turn_from_event_id: none,
      pending_approvals: [],
      history: [],
      provider: "local",
      profile: some(profile),
    )

    backend = Client.unreachable_backend().with(session: ->(_id: String) { ok(session) })
    moving = model_of(60, 10).with(backend: backend, id: "s1", generation: 1, moving: true)
    moved = App.update(moving, App.Msg.Moved(ok(Protocol.Branched(id: "s1", text: "")))).model
    Task.await(moved.stream.unwrap!)
    drawn = rows(moved).join("\n")
    try Test.assert(drawn.include?("plan · (local) m") == (profile.name == "plan"), drawn)
  end

  ok()
end

def test_a_todo_list_is_drawn() -> Result[Void]
  model = model_of(40, 10).with(id: "s1", generation: 1)
  list = [
    Protocol.Todo(content: "Write the test", status: "completed"),
    Protocol.Todo(content: "Fix the bug", status: "in_progress"),
    Protocol.Todo(content: "Docs", status: "pending"),
  ]

  event = Protocol.Event.Todos(Protocol.Todos(todos: list))
  shown = rows(App.update(model, App.Msg.Stream(1, [Client.Item.Event(some(1), event)])).model)
  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m",
    last_event_id: 9,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
    todos: list,
  )

  backend = Client.unreachable_backend().with(session: ->(_id: String) { ok(session) })
  moving = model_of(40, 10).with(backend: backend, id: "s1", generation: 1, moving: true)
  moved = App.update(moving, App.Msg.Moved(ok(Protocol.Branched(id: "s1", text: "")))).model
  Task.await(moved.stream.unwrap!)
  for row in ["[x] Write the test", "[>] Fix the bug", "[ ] Docs"]
    try Test.assert(shown.include?(row), "#{row} is drawn: #{shown}")
    try Test.assert(rows(moved).include?(row), "#{row} is drawn after a move: #{rows(moved)}")
  end

  ok()
end

# `!cmd` goes to the shell route from a command and draws as a `$` line with its output, and a muted line when the
# model does not get it; Esc stops it. A refused command goes back to the prompt, one that may have run does not, and
# none goes while the session moves or as a follow-up.
def test_a_bang_line_runs_a_shell_command() -> Result[Void]
  model = model_of(40, 10).with(id: "s1", generation: 1, prompt: "!echo one")
  sending = App.update(model, enter())
  try Test.eq([sending.model.prompt, "#{sending.model.outbox}", "#{sending.cmds.size}"], ["", "[]", "1"])
  started = Protocol.Event.ShellStarted(Protocol.ShellStarted(shell_id: "sh1", command: "echo one", context: true))
  running = App.update(sending.model, App.Msg.Stream(1, [Client.Item.Event(some(1), started)])).model
  try Test.eq([running.shell, App.subscriptions(running).size == 3], [true, true])
  try Test.assert(rows(running).include?("$ echo one"), "the command is drawn: #{rows(running)}")
  stopping = App.update(running, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods())))
  try Test.eq([stopping.model.stopping, stopping.model.entries.last.text == "stopping the command"], [true, true])
  done = Protocol.ShellFinished(
    shell_id: "sh1",
    command: "echo one",
    context: true,
    ok: true,
    output: "one\n",
    duration_ms: 200,
  )

  finished = App.update(
    stopping.model,
    App.Msg.Stream(1, [Client.Item.Event(some(2), Protocol.Event.ShellFinished(done))]),
  )

  try Test.eq([finished.model.shell, finished.model.stopping], [false, false])
  try Test.assert(rows(finished.model).include?("one"), "the output is drawn: #{rows(finished.model)}")
  try Test.assert(not rows(finished.model).include?("not sent to the model"), "a ! output goes to the model")
  quiet = done.with(shell_id: "sh2", command: "true", context: false, output: "")
  silent = App.update(
    finished.model,
    App.Msg.Stream(1, [Client.Item.Event(some(3), Protocol.Event.ShellFinished(quiet))]),
  )

  shown = rows(silent.model)
  try Test.eq(
    [shown.include?("$ true"), shown.include?("true"), shown.include?("not sent to the model")],
    [true, false, true],
  )

  refused = App.update(model_of(40, 10), App.Msg.ShellSent("ls", error("a turn is running", kind: "session.busy")))
  try Test.eq(
    [refused.model.prompt, refused.model.entries.last.text],
    ["!ls", "the command did not run: a turn is running: ls"],
  )

  late = App.update(model_of(40, 10), App.Msg.ShellSent("ls", error("slow", kind: Client.KIND_TIMEOUT))).model
  try Test.eq([late.prompt, late.entries.last.text], ["", "the command may have run (slow): ls"])
  moving = App.update(model_of(40, 10).with(moving: true, prompt: "!ls"), enter())
  try Test.eq([moving.model.entries.last.text, "#{moving.cmds.size}"], ["the session is moving: wait for it", "0"])
  later = App.update(model_of(40, 10).with(turn: true, prompt: "!ls"), alt_enter())
  Test.eq(
    [later.model.prompt, "#{later.model.follow_ups}", later.model.entries.last.text],
    ["!ls", "[]", "a ! command runs between turns: send it once the turn ends"],
  )
end

# Ctrl+O shows or folds the output of every tool call, and says so.
def test_ctrl_o_folds_every_tool_output() -> Result[Void]
  shown = App.update(model_of(40, 8), App.Msg.Key(TUI.Event.Key(TUI.Key.Ctrl("o"), TUI.Mods()))).model
  try Test.eq([shown.tools, shown.entries.last.text == "tool output: shown"], [true, true])
  Test.eq(App.update(shown, App.Msg.Key(TUI.Event.Key(TUI.Key.Ctrl("o"), TUI.Mods()))).model.tools, false)
end

# Esc before the reply of a message that went into another client's turn stops that turn; a level reply after /new
# is dropped.
def test_an_early_stop_reaches_a_turn_of_another_client() -> Result[Void]
  model = model_of(30, 8).with(id: "s1", outbox: [State.Outgoing(text: "hi")], stop_wanted: true)
  queued = App.update(
    model,
    App.Msg.Sent(0, State.Outgoing(text: "hi"), ok(Protocol.MessageAccepted(turn_id: "t9", message_id: some("t9.1")))),
  )

  try Test.eq([queued.model.stopping, queued.model.stop_wanted], [true, false])
  try Test.eq(queued.cmds.size, 1)
  # A stop that found its turn ended says so.
  late = App.update(queued.model, App.Msg.Stopped("turn", ok(false))).model
  try Test.eq([late.stopping.to_s, late.entries.last.text], ["false", "the turn had already ended"])
  command = App.update(queued.model, App.Msg.Stopped("command", ok(false))).model
  try Test.eq(command.entries.last.text, "the command had already ended")
  stray = App.update(model_of(30, 8), App.Msg.Leveled(ok()))
  Test.eq([stray.model.entries.size, stray.cmds.size], [0, 0])
end

# The server is checked again before the stream is read again: a newer version ends the client, else a new stream.
def test_a_recheck_reads_the_stream_again_or_ends_the_client() -> Result[Void]
  model = model_of(30, 8).with(id: "s1", generation: 3, last_event_id: 7)
  failed = App.update(model, App.Msg.Rechecked(3, error("another version", kind: "client.version")))
  try Test.eq([failed.model.failure, some("#{failed.cmds.size}")], [some("another version"), some("1")])
  try Test.eq(App.update(model, App.Msg.Rechecked(2, ok())).model.generation, 3)
  again = App.update(model, App.Msg.Rechecked(3, ok())).model
  try Test.eq([again.generation, again.last_event_id], [4, 7])
  # The new reader finds no server and ends.
  Task.await(again.stream.unwrap!)
  ok()
end

def test_ctrl_c_and_a_signal_quit_with_their_codes() -> Result[Void]
  model = model_of(30, 6)
  quit = App.update(model, App.Msg.Key(TUI.Event.Key(TUI.Key.Ctrl("c"), TUI.Mods())))
  try Test.eq(quit.model.exit, some(0))
  try Test.assert(quit.cmds.any? { |cmd| quit?(cmd) }, "a quit command")
  signalled = App.update(model, App.Msg.Signal(some(System.Signal.Term)))
  Test.eq(signalled.model.exit, some(143))
end

# A key cuts the rows of every entry once; the view then reads them from the entries.
def test_an_update_keeps_the_wrapped_rows_of_the_entries() -> Result[Void]
  model = model_of(30, 6).with(entries: [])
  step = App.update(model, App.Msg.Note("one two three"))
  try Test.assert(step.model.entries.all? { |entry| entry.wrapped.some? }, "every entry is wrapped")
  Test.assert(rows(step.model).include?("one two three"), "the note is drawn")
end

# The status line shows the session's provider and model; the `/model` picker draws its pairs, and Esc closes it.
def test_the_status_shows_the_model_and_the_model_picker_closes() -> Result[Void]
  list = Protocol.ProviderList(
    provider: "local",
    providers: [Protocol.ProviderInfo(name: "fireworks", api: "openai", models: ["k2"])],
  )

  model = model_of(100, 12).with(serving: "local/qwen")
  try Test.assert(rows(model).any? { |row| row.include?("(local) qwen") }, "the status shows the model")
  picking = model.with(picker: some(Picker.models(list, "local/qwen")))
  shown = rows(picking)
  try Test.assert(shown.any? { |row| row.include?("pick a model (1 of 1)") }, "the picker is drawn")
  try Test.assert(shown.any? { |row| row.include?("fireworks/k2") }, "the pair is drawn")
  closed = App.update(picking, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model
  Test.eq(closed.picker.none?, true)
end

# The /tree picker lists the numbered messages and answers of every branch; Enter on one asks for the branch by a
# command, not while a turn runs, and nothing but a local command (/help) goes until its reply. `/tree N` names a
# message of the picker shown last. The session the server moved to is opened with the message it went back before
# selected in the prompt: a typed character replaces it, an arrow keeps it.
def test_the_tree_picker_moves_the_session_and_fills_the_prompt() -> Result[Void]
  nodes = [
    Protocol.TreeNode(id: 1, text: "One.", answer: "A1", last: 7, active: true),
    Protocol.TreeNode(id: 8, parent: some(1), text: "Two.", answer: "A2", last: 14),
    Protocol.TreeNode(id: 15, parent: some(1), text: "Three.", last: 20, active: true),
  ]

  tree = Protocol.SessionTree(nodes: nodes)
  picker = Picker.Picker(tree: Client.tree_rows(tree), kind: Picker.Kind.Tree)
  model = model_of(50, 13).with(id: "s1", picker: some(picker), listed: some(tree))
  drawn = rows(model)
  try Test.assert(drawn.include?("› 1. * One."), "the first message is selected: #{drawn}")
  try Test.assert(drawn.include?("2. ├   Two."), "a branch has a guide: #{drawn}")
  try Test.assert(drawn.include?("→ A2"), "an answer is a row: #{drawn}")
  down = App.update(model, App.Msg.Key(TUI.Event.Key(TUI.Key.Down, TUI.Mods()))).model
  busy = App.update(down.with(turn: true), enter())
  try Test.eq([busy.cmds.size.to_s, busy.model.picker.some?.to_s], ["0", "false"])
  picked = App.update(down, enter())
  try Test.eq(
    [picked.cmds.size.to_s, picked.model.picker.some?.to_s, picked.model.moving.to_s],
    ["1", "false", "true"],
  )

  try Test.assert(picked.cmds.flat_map { |cmd| run(cmd) }.all? { |msg| moved?(msg) }, "the branch is asked")
  held = App.update(picked.model.with(prompt: "hi"), enter())
  try Test.eq([held.cmds.size.to_s, held.model.prompt, held.model.outbox.size.to_s], ["0", "hi", "0"])
  helped = App.update(picked.model.with(prompt: "/help"), enter()).model
  try Test.eq([helped.prompt, helped.side.unwrap!.lines.last], ["", Client.help([]).last])

  renewed = App.update(picked.model.with(prompt: "/new"), enter()).model
  try Test.eq([renewed.prompt, renewed.entries.last.text], ["/new", "the session is moving: wait for it"])
  typed = App.update(model.with(picker: none, prompt: "/tree 3"), enter())
  try Test.eq([typed.cmds.size.to_s, typed.model.moving.to_s], ["1", "true"])
  unlisted = App.update(model.with(picker: none, listed: none, prompt: "/tree 3"), enter())
  try Test.eq([unlisted.cmds.size.to_s, unlisted.model.entries.last.text], ["0", "open the list first: /tree"])
  branched = Protocol.Branched(id: "s1", text: "Two.")
  back = App.update(model.with(picker: none, moving: true), App.Msg.Moved(ok(branched))).model
  try Test.eq([back.prompt, back.cursor.to_s, back.prefilled.to_s, back.moving.to_s], ["Two.", "4", "true", "false"])
  replaced = App.update(back, App.Msg.Key(TUI.Event.Char("x", TUI.Mods()))).model
  try Test.eq([replaced.prompt, replaced.prefilled.to_s], ["x", "false"])
  kept = App.update(back, App.Msg.Key(TUI.Event.Key(TUI.Key.Left, TUI.Mods()))).model
  try Test.eq([kept.prompt, kept.prefilled.to_s], ["Two.", "false"])
  failed = App.update(model.with(picker: none, moving: true), App.Msg.Moved(error("busy", kind: "session.busy"))).model
  Test.eq([failed.prompt, failed.entries.last.text, failed.moving.to_s], ["", "error: busy", "false"])
end

# Alt+Enter during a turn keeps the text for after it, listed above the editor; the turn's end sends the follow-ups
# as one message, and Esc puts them back in the prompt instead.
def test_follow_ups_wait_for_the_end_of_the_turn() -> Result[Void]
  model = model_of(30, 9).with(id: "s1", turn: true, feed: some(Channel.new(4)), generation: 1)
  for text in ["one", "two"]
    model = App.update(model.with(prompt: text), alt_enter()).model
  end

  try Test.eq([model.follow_ups, [model.prompt]], [["one", "two"], [""]])
  try Test.eq(rows(model).drop(2).take(2), ["follow-up: one", "follow-up: two"])
  finished = Protocol.Event.TurnFinished(
    Protocol.TurnFinished(turn_id: "t1", stop_reason: Protocol.StopReason.EndTurn),
  )

  ended = App.update(model, App.Msg.Stream(1, [Client.Item.Event(some(5), finished)]))
  try Test.eq([ended.model.follow_ups.size, ended.cmds.size], [0, 2])
  try Test.eq(texts(ended.model.outbox), ["one\n\ntwo"])

  back = App.update(model.with(prompt: "three"), App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods())))
  try Test.eq(
    [back.model.prompt, "#{back.model.follow_ups}", "#{back.model.stopping}"],
    ["one\ntwo\nthree", "[]", "true"],
  )

  quit = App.update(model.with(prompt: "/quit"), alt_enter()).model
  try Test.eq([quit.exit, some(quit.follow_ups.size)], [some(0), some(2)])
  idle = App.update(model_of(30, 8).with(prompt: "now"), alt_enter())
  Test.eq(texts(idle.model.outbox), ["now"])
end

# A resync that finds no turn running sends the follow-ups: the end of their turn was missed. A move to another branch
# puts them in the prompt after the message it went back before.
def test_a_resync_with_no_turn_sends_the_follow_ups() -> Result[Void]
  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m",
    last_event_id: 9,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
  )

  backend = Client.unreachable_backend().with(session: ->(_id: String) { ok(session) })
  model = model_of(30, 8).with(backend: backend, id: "s1", turn: true, generation: 1, follow_ups: ["later"])
  resynced = App.update(model, App.Msg.Stream(1, [Client.Item.Event(some(3), Protocol.Event.Resync)])).model
  Task.await(resynced.stream.unwrap!)
  branched = Protocol.Branched(id: "s1", text: "Two.")
  moved = App.update(model.with(turn: false, moving: true), App.Msg.Moved(ok(branched))).model
  Task.await(moved.stream.unwrap!)
  try Test.eq([resynced.follow_ups, texts(resynced.outbox)], [[], ["later"]])
  Test.eq([moved.prompt, moved.follow_ups.size.to_s, moved.outbox.size.to_s], ["Two.\nlater", "0", "0"])
end

# The first resync replays the running turn from its start, the next reads only what comes after; one more in a row
# ends the client.
def test_resyncs_in_a_row_end_the_client() -> Result[Void]
  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m",
    last_event_id: 9,
    turn_id: some("t1"),
    turn_from_event_id: some(2),
    pending_approvals: [],
    history: [],
  )

  froms: Channel[Int] = Channel.new(Session.MAX_RESYNCS + 2)
  # Every read is one reader that already ended, so the test leaves no task running.
  reader = idle()
  Task.await(reader)
  backend = Client.unreachable_backend().with(
    session: ->(_id: String) { ok(session) },
    subscribe: ->(_id: String, from: Int, _sink: Fn[Client.Item, Result[Void]]) {
      _ = froms.send(from, 0)
      reader
    },
  )

  model = model_of(30, 8).with(backend: backend, id: "s1", turn: true, generation: 1)
  quits: List[Bool] = []
  for _ in 0..Session.MAX_RESYNCS
    step = App.update(model, App.Msg.Stream(model.generation, [Client.Item.Event(some(5), Protocol.Event.Resync)]))
    model = step.model
    quits = quits.push(step.cmds.any? { |cmd| quit?(cmd) })
  end

  reads: List[Int] = []
  got = froms.recv(0)
  while got.ok?
    reads = reads.push(got.unwrap!)
    got = froms.recv(0)
  end

  try Test.eq(reads, [2] + (1...Session.MAX_RESYNCS).map { |_| 9 })
  try Test.eq(quits, (0..Session.MAX_RESYNCS).map { |i| i == Session.MAX_RESYNCS })
  Test.eq(model.failure, some("the server keeps asking to read the session again"))
end

# A resync into a session whose snapshot names a running command waits for it; its end, a cut one with no duration,
# clears it.
def test_a_command_running_on_attach_waits_for_its_end() -> Result[Void]
  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m",
    last_event_id: 9,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
    shell_id: some("sh1"),
  )

  backend = Client.unreachable_backend().with(session: ->(_id: String) { ok(session) })
  model = model_of(40, 8).with(backend: backend, id: "s1", generation: 1)
  resynced = App.update(model, App.Msg.Stream(1, [Client.Item.Event(some(3), Protocol.Event.Resync)])).model
  Task.await(resynced.stream.unwrap!)
  try Test.eq([resynced.shell, App.subscriptions(resynced).size == 3], [true, true])
  cut = Protocol.ShellFinished(
    shell_id: "sh1",
    command: "make",
    context: false,
    ok: false,
    output: "the server stopped while it ran",
    duration_ms: 0,
  )

  item = Client.Item.Event(some(10), Protocol.Event.ShellFinished(cut))
  ended = App.update(resynced, App.Msg.Stream(resynced.generation, [item])).model
  shown = rows(ended)
  Test.eq([ended.shell, shown.include?("$ make"), shown.any? { |row| row.include?("Took") }], [false, true, false])
end

# The editing keys of pi: by word (letters and punctuation are words of their own), to the line's ends, forward; Ctrl+D
# quits on an empty prompt.
def test_editing_keys_cut_and_move_by_word_and_line() -> Result[Void]
  model = model_of(40, 8).with(id: "s1", prompt: "one two-three four", cursor: 18)
  steps = [
    key(TUI.Key.Left, TUI.Mods(alt: true)),
    ctrl("w"),
    key(TUI.Key.Backspace, TUI.Mods(alt: true)),
    ctrl("a"),
    key(TUI.Key.Delete, TUI.Mods()),
    ctrl("e"),
    key(TUI.Key.Left, TUI.Mods(ctrl: true)),
    App.Msg.Key(TUI.Event.Char("f", TUI.Mods(alt: true))),
    App.Msg.Key(TUI.Event.Char("B", TUI.Mods(alt: true))),
    ctrl("k"),
    ctrl("k"),
    ctrl("u"),
  ]

  shown: List[String] = []
  for step in steps
    model = App.update(model, step).model
    shown = shown.push("#{model.prompt}|#{model.cursor}")
  end

  try Test.eq(
    shown,
    [
      "one two-three four|14",
      "one two-four|8",
      "one twofour|7",
      "one twofour|0",
      "ne twofour|0",
      "ne twofour|10",
      "ne twofour|3",
      "ne twofour|10",
      "ne twofour|3",
      "ne |3",
      "ne |3",
      "|0",
    ],
  )

  # At a line's start Ctrl+U joins it with the line before; at its end Ctrl+K with the line after.
  joined = App.update(model_of(40, 8).with(prompt: "ab\ncd", cursor: 3), ctrl("u")).model
  try Test.eq([joined.prompt, "#{joined.cursor}"], ["abcd", "2"])
  try Test.eq(App.update(model_of(40, 8).with(prompt: "ab\ncd", cursor: 2), ctrl("k")).model.prompt, "abcd")
  try Test.eq(App.update(model_of(40, 8).with(prompt: "ab", cursor: 0), ctrl("d")).model.prompt, "b")
  # An edit that deletes nothing keeps the prompt recalled.
  recalled = model_of(40, 8).with(prompt: "ab", cursor: 2, history: ["ab"], recall: some(0))
  for edit in [ctrl("k"), key(TUI.Key.Delete, TUI.Mods()), ctrl("e")]
    try Test.eq(App.update(recalled, edit).model.recall, some(0))
  end

  try Test.eq(App.update(recalled.with(cursor: 0), ctrl("u")).model.recall, some(0))
  quit = App.update(model_of(40, 8), ctrl("d"))
  try Test.eq(quit.model.exit, some(0))
  try Test.assert(quit.cmds.any? { |cmd| quit?(cmd) }, "Ctrl+D quits")
  busy = App.update(model_of(40, 8).with(turn: true), ctrl("d"))
  Test.eq([busy.model.exit.none?, busy.cmds.empty?], [true, true])
end

# A word move or Ctrl+W stops at a line end: at a line's start it takes only the line end. Delete takes a character
# with the zero-width ones joined to it; words of CJK are words too.
def test_words_stop_at_line_ends_and_delete_takes_a_whole_character() -> Result[Void]
  model = model_of(40, 8).with(prompt: "ab cd\n  ef", cursor: 10)
  places: List[String] = []
  for step in [alt_left(), alt_left(), alt_left(), alt_left(), alt_right(), alt_right()]
    model = App.update(model, step).model
    places = places.push("#{model.cursor}")
  end

  try Test.eq(places, ["8", "6", "5", "3", "5", "6"])
  cut = App.update(model_of(40, 8).with(prompt: "ab\ncd", cursor: 3), ctrl("w")).model
  try Test.eq([cut.prompt, "#{cut.cursor}"], ["abcd", "2"])
  spaces = App.update(model_of(40, 8).with(prompt: "ab\n  cd", cursor: 5), ctrl("w")).model
  try Test.eq(spaces.prompt, "ab\ncd")
  accent = "e#{String.from_code(0x301)}x"
  try Test.eq(App.update(model_of(40, 8).with(prompt: accent, cursor: 0), ctrl("d")).model.prompt, "x")
  coder = "#{String.from_code(0x1F469)}#{String.from_code(0x200D)}#{String.from_code(0x1F4BB)}!"
  try Test.eq(
    App.update(model_of(40, 8).with(prompt: coder, cursor: 0), key(TUI.Key.Delete, TUI.Mods())).model.prompt,
    "!",
  )

  cjk = model_of(40, 8).with(prompt: "中文 字", cursor: 4)
  left = App.update(cjk, alt_left()).model
  Test.eq(["#{left.cursor}", "#{App.update(left, alt_left()).model.cursor}"], ["3", "0"])
end

# Up and Down move between the rows of the prompt, cut lines included, and keep their column across shorter rows; Up
# from the first row recalls a prompt only while one is recalled or the prompt is empty, and Down from the last
# row goes
# on through the recalled ones.
def test_up_and_down_move_between_rows_and_recall_from_the_edges() -> Result[Void]
  model = model_of(40, 8).with(id: "s1", history: ["first", "second\nline"])
  places: List[String] = []
  for step in [up(), up(), up(), down(), down(), down()]
    model = App.update(model, step).model
    places = places.push("#{model.prompt}|#{model.cursor}")
  end

  try Test.eq(places, ["second\nline|11", "second\nline|4", "first|5", "second\nline|11", "|0", "|0"])

  typed = model_of(40, 8).with(prompt: "ab\ncdef", cursor: 6)
  higher = App.update(typed, up()).model
  try Test.eq(["#{higher.cursor}", "#{App.update(higher, down()).model.cursor}"], ["2", "6"])
  try Test.eq(App.update(higher, up()).model.cursor, 2)
  try Test.eq(App.update(App.update(higher, key(TUI.Key.Left, TUI.Mods())).model, down()).model.cursor, 4)
  # The column is kept across a short row.
  short = model_of(40, 8).with(prompt: "abcdef\nab\nabcdef", cursor: 5)
  across = App.update(App.update(short, down()).model, down()).model
  try Test.eq(across.cursor, 15)
  # 8 columns leave 6 to the text: "abcdef" and "ghij" are two rows of one line.
  long = model_of(8, 8).with(prompt: "abcdefghij", cursor: 9)
  try Test.eq(App.update(long, up()).model.cursor, 3)
  try Test.eq(App.update(long.with(cursor: 5), down()).model.cursor, 10)
  # On a screen 1 or 2 columns wide each character is a row.
  for width in [1, 2]
    narrow = model_of(width, 8).with(prompt: "abc", cursor: 1)
    try Test.eq([App.update(narrow, up()).model.cursor, App.update(narrow, down()).model.cursor], [0, 2])
  end

  # A wide character takes two columns: a column inside it goes to its start.
  wide = model_of(40, 8).with(prompt: "中文字\nab", cursor: 5)
  try Test.eq([App.update(wide, up()).model.cursor, App.update(wide.with(cursor: 6), up()).model.cursor], [0, 1])
  emoji = model_of(40, 8).with(prompt: "#{String.from_code(0x1F600)}x\nabc", cursor: 6)
  Test.eq(App.update(emoji, up()).model.cursor, 2)
end

# A prompt put back from outside the keys (a message that was not sent) forgets the column Up and Down kept.
def test_a_prompt_put_back_forgets_the_kept_column() -> Result[Void]
  model = model_of(40, 8).with(id: "s1", prompt: "abcdef\nab", cursor: 5)
  lower = App.update(model, down()).model
  try Test.eq([lower.cursor, lower.goal_column.unwrap_or(-1)], [9, 5])
  sending = lower.with(prompt: "", cursor: 0, outbox: [State.Outgoing(text: "abc\nabcdef")])
  put_back = App.update(
    sending,
    App.Msg.Sent(0, State.Outgoing(text: "abc\nabcdef"), error("down", kind: Client.KIND_UNREACHABLE)),
  ).model

  try Test.eq([put_back.prompt, "#{put_back.goal_column}"], ["abc\nabcdef", "none"])
  Test.eq(App.update(put_back.with(cursor: 3), down()).model.cursor, 7)
end

# Up on an empty prompt goes back through the prompts sent, Down comes forward to an empty prompt; a large paste is
# one token that the send puts back.
def test_up_recalls_prompts_and_a_large_paste_is_one_token() -> Result[Void]
  model = model_of(40, 8).with(id: "s1")
  for text in ["first", "/help"]
    model = App.update(model.with(prompt: text), enter()).model
  end

  up = App.Msg.Key(TUI.Event.Key(TUI.Key.Up, TUI.Mods()))
  down = App.Msg.Key(TUI.Event.Key(TUI.Key.Down, TUI.Mods()))
  model = App.update(model, up).model
  try Test.eq(model.prompt, "/help")
  model = App.update(App.update(model, up).model, up).model
  try Test.eq(model.prompt, "first")
  try Test.eq(App.update(App.update(model, down).model, down).model.prompt, "")
  text = (1..12).to_a.map { |i| "line #{i}" }.join("\n")
  pasted = App.update(
    model_of(40, 8).with(id: "s1", prompt: "see ", cursor: 4),
    App.Msg.Key(TUI.Event.Paste(text)),
  ).model

  try Test.eq(pasted.prompt, "see [paste #1 +12 lines]")
  sent = App.update(pasted, enter()).model
  try Test.eq(texts(sent.outbox), ["see #{text}"])
  try Test.eq(App.update(sent, App.Msg.Key(TUI.Event.Key(TUI.Key.Up, TUI.Mods()))).model.prompt, "see #{text}")
  # A paste that holds the token of a later paste keeps it as text: each token is put back once.
  inner = "#{"x" * 1001} [paste #2 +12 lines]"
  both = App.update(
    App.update(model_of(40, 8).with(id: "s1"), App.Msg.Key(TUI.Event.Paste(inner))).model,
    App.Msg.Key(TUI.Event.Paste(text)),
  ).model

  try Test.eq(both.prompt, "[paste #1 1022 chars][paste #2 +12 lines]")
  try Test.eq(texts(App.update(both, enter()).model.outbox), ["#{inner}#{text}"])
  # A token's text typed before the real token is the copy that is put back; the real token after it stays as text.
  typed = model_of(40, 8).with(
    id: "s1",
    prompt: "[paste #1 +12 lines] [paste #1 +12 lines]",
    pastes: [Input.Paste(text: text)],
  )

  Test.eq(texts(App.update(typed, enter()).model.outbox), ["#{text} [paste #1 +12 lines]"])
end

# `@` asks the server for the files of the session's folder each time it is typed; the list under the editor narrows
# as the word grows, Tab puts the selected path in its place, and Esc closes the list. A failed read is a note, and so
# is the server's note on the list (once).
def test_at_lists_the_files_and_tab_completes_one() -> Result[Void]
  model = model_of(40, 10).with(id: "s1", prompt: "see ", cursor: 4)
  asked = App.update(model, App.Msg.Key(TUI.Event.Char("@", TUI.Mods())))
  try Test.eq([asked.cmds.size.to_s, asked.model.reading_files.to_s], ["1", "true"])
  listed = Protocol.FileList(files: ["README.md", "thinking.sse"])
  model = App.update(asked.model, App.Msg.Files(asked.model.opened, ok(listed))).model
  try Test.eq(model.files, some(["README.md", "thinking.sse"]))
  # A cut list is said once, until a whole one comes.
  cut = App.update(model, App.Msg.Files(model.opened, ok(listed.with(truncated: true)))).model
  try Test.eq(cut.entries.last.text, "the @ list is cut: the folder has more files than it reads")
  try Test.eq(
    App.update(cut, App.Msg.Files(model.opened, ok(listed.with(truncated: true)))).model.entries.size,
    cut.entries.size,
  )

  noted = App.update(
    model,
    App.Msg.Files(model.opened, ok(listed.with(note: "files.command failed: exit code 1"))),
  ).model

  try Test.eq(noted.entries.last.text, "@ files: files.command failed: exit code 1")
  try Test.eq(
    App.update(
      noted,
      App.Msg.Files(model.opened, ok(listed.with(note: "files.command failed: exit code 1"))),
    ).model.entries.size,
    noted.entries.size,
  )

  again = App.update(model.with(prompt: "", cursor: 0), App.Msg.Key(TUI.Event.Char("@", TUI.Mods())))
  try Test.eq(again.cmds.size, 1)
  failed = App.update(again.model, App.Msg.Files(again.model.opened, error("refused")))
  try Test.eq([failed.model.reading_files.to_s, failed.model.files.unwrap_or([]).size.to_s], ["false", "2"])
  try Test.assert(failed.model.entries.last.text.include?("the files were not listed"), failed.model.entries.last.text)
  # After a timeout the server may still walk the folder: `@` asks again only later.
  slow = App.update(again.model, App.Msg.Files(again.model.opened, error("slow", kind: Client.KIND_TIMEOUT))).model
  try Test.eq(App.update(slow.with(prompt: "", cursor: 0), App.Msg.Key(TUI.Event.Char("@", TUI.Mods()))).cmds.size, 0)
  # A name with control bytes is drawn without them.
  odd = "a#{String.from_code(27)}[2Jb.txt"
  shown = App.update(
    model.with(prompt: "@", cursor: 1),
    App.Msg.Files(model.opened, ok(Protocol.FileList(files: [odd]))),
  ).model

  try Test.assert(rows(shown).any? { |row| row.include?("a [2Jb.txt") }, "#{rows(shown)}")
  for char in ["t", "h", "k"]
    model = App.update(model, App.Msg.Key(TUI.Event.Char(char, TUI.Mods()))).model
  end

  try Test.assert(rows(model).include?("thinking.sse"), "the list shows the file")
  done = App.update(model, App.Msg.Key(TUI.Event.Key(TUI.Key.Tab, TUI.Mods()))).model
  try Test.eq([done.prompt, done.cursor.to_s], ["see @thinking.sse ", "18"])
  closed = App.update(model, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model
  Test.assert(not rows(closed).include?("thinking.sse"), "Esc closes the list")
end

# `/` lists the commands of the client's table under the editor, narrowed as the name grows; Tab completes the
# selected one, Enter completes a part of a name and runs a whole one, Esc closes the list, and a name no command
# starts with shows none and goes as text.
def test_slash_lists_the_commands_and_tab_completes_one() -> Result[Void]
  model = App.update(model_of(80, 20).with(id: "s1"), key_char("/")).model
  try Test.assert(
    rows(model).any? { |row| row.start_with?("/new") and row.include?("a new session") },
    "#{rows(model)}",
  )

  try Test.assert(not rows(model).any? { |row| row.start_with?("/cost") }, "an unlisted command is left out")
  for c in ["m", "o"]
    model = App.update(model, key_char(c)).model
  end

  try Test.assert(
    rows(model).any? { |row| row.start_with?("/model [PROVIDER/]NAME  change the model") },
    "#{rows(model)}",
  )

  try Test.assert(not rows(model).any? { |row| row.start_with?("/new") }, "the list narrows")
  done = App.update(model, App.Msg.Key(TUI.Event.Key(TUI.Key.Tab, TUI.Mods()))).model
  try Test.eq([done.prompt, done.cursor.to_s], ["/model ", "7"])
  try Test.assert(not rows(done).any? { |row| row.start_with?("/model [") }, "a space closes the list")
  closed = App.update(model, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model
  try Test.assert(not rows(closed).any? { |row| row.start_with?("/model [") }, "Esc closes the list")
  try Test.eq(closed.stopping, false)
  # Enter on part of a name completes it and runs nothing; on a whole name it runs the command.
  partial = App.update(model_of(80, 20).with(id: "s1", prompt: "/c", cursor: 2), enter())
  try Test.eq([partial.model.prompt, partial.model.outbox.size.to_s, partial.cmds.size.to_s], ["/clone", "0", "0"])
  helped = App.update(model_of(80, 20).with(id: "s1", prompt: "/help", cursor: 5), enter()).model
  try Test.eq(helped.prompt, "")
  try Test.assert(helped.side.unwrap!.lines.include?("**/quit**" + " " * 22 + "leave"), "the help is in the panel")
  try Test.eq(helped.entries, model_of(80, 20).entries)

  # Esc, then Enter, sends a prefix as text.
  escaped = App.update(model_of(80, 20).with(id: "s1", prompt: "/c", cursor: 2), escape()).model
  try Test.eq(texts(App.update(escaped, enter()).model.outbox), ["/c"])
  # The cursor inside the word, or a word after which more is typed, shows no list; at the end of the word the whole
  # word is replaced.
  # With the cursor inside the word, Enter runs the line as it does at the word's end.
  inside = App.update(model_of(80, 20).with(id: "s1", prompt: "/resume", cursor: 3), enter())
  at_end = App.update(model_of(80, 20).with(id: "s1", prompt: "/resume", cursor: 7), enter())
  try Test.eq(
    [inside.model.prompt, inside.model.entries.map { |entry| entry.text }.join("\n"), inside.cmds.size.to_s],
    [at_end.model.prompt, at_end.model.entries.map { |entry| entry.text }.join("\n"), at_end.cmds.size.to_s],
  )

  # In a prompt of more lines, Enter completes the first word and keeps the rest.
  lines = App.update(model_of(80, 20).with(id: "s1", prompt: "/c\nfoo", cursor: 2), enter())
  try Test.eq([lines.model.prompt, lines.model.outbox.size.to_s, lines.cmds.size.to_s], ["/clone\nfoo", "0", "0"])
  middle = App.update(model_of(80, 20).with(id: "s1", prompt: "/mo foo", cursor: 3), tab()).model
  try Test.eq(middle.prompt, "/model foo")
  inside_rows = rows(model_of(80, 20).with(prompt: "/resume", cursor: 3))
  try Test.assert(not inside_rows.any? { |row| row.start_with?("/resume [") }, "no list inside the word")
  # Backspace from `/` closes the list; a prompt Up recalled shows none.
  back = App.update(App.update(model_of(80, 20).with(id: "s1"), key_char("/")).model, backspace()).model
  try Test.assert(not rows(back).any? { |row| row.start_with?("/new") }, "no list")
  recalled = App.update(model_of(80, 20).with(id: "s1", history: ["/he"]), up()).model
  try Test.eq(recalled.prompt, "/he")
  try Test.assert(not rows(recalled).any? { |row| row.start_with?("/help") }, "a recalled prompt shows no list")
  try Test.eq(texts(App.update(model_of(80, 20).with(id: "s1", prompt: "/", cursor: 1), enter()).model.outbox), ["/"])
  path = "/etc/hosts has a bad entry"
  try Test.eq(
    texts(App.update(model_of(80, 20).with(id: "s1", prompt: path, cursor: path.size), enter()).model.outbox),
    [path],
  )

  unknown = model_of(80, 20).with(id: "s1", prompt: "/zz", cursor: 3)
  try Test.assert(not rows(unknown).any? { |row| row.include?("no file matches") }, "no list")
  Test.eq(texts(App.update(unknown, enter()).model.outbox), ["/zz"])
end

# On a small screen the list shows the rows it has room for: Down scrolls it to keep the selected one in view, Up moves
# the mark within it, and a resize keeps the selected one in view too.
def test_the_command_list_follows_the_selection_on_a_small_screen() -> Result[Void]
  model = App.update(model_of(80, 7).with(id: "s1"), key_char("/")).model
  for _ in 0...(Client.COMMANDS.size - 1)
    model = App.update(model, down()).model
  end

  try Test.assert(rows(model).any? { |row| row.start_with?("/quit") }, "the selected row shows: #{rows(model)}")
  up_once = App.update(model, up()).model
  try Test.eq(
    [rows(up_once).join("\n"), up_once.mention_selected.to_s],
    [rows(model).join("\n"), (model.mention_selected - 1).to_s],
  )

  wide = App.update(model_of(80, 20).with(id: "s1"), key_char("/")).model
  for _ in 0...(Client.COMMANDS.size - 1)
    wide = App.update(wide, down()).model
  end

  resized = App.update(wide, App.Msg.Key(TUI.Event.Resize(80, 7))).model
  try Test.assert(rows(resized).any? { |row| row.start_with?("/quit") }, "the selected row shows: #{rows(resized)}")
  tiny = App.update(model_of(80, 4).with(id: "s1"), key_char("/")).model
  try Test.eq(App.update(tiny, down()).model.mention_selected, 0)
  Test.eq(texts(App.update(tiny, enter()).model.outbox), ["/"])
end

def questions_asked() -> Protocol.QuestionAsked
  options = [
    Protocol.QuestionOption(label: "Postgres", description: "One server"),
    Protocol.QuestionOption(label: "SQLite"),
  ]

  checks = [Protocol.QuestionOption(label: "Lint"), Protocol.QuestionOption(label: "Tests")]
  Protocol.QuestionAsked(
    question_id: "q1",
    call_id: "c1",
    questions: [
      Protocol.Question(question: "Which database?", header: "Database", options: options),
      Protocol.Question(question: "Which checks?", header: "Checks", options: checks, multiple: true),
    ],
  )
end

def asked_model(prompt: String, replies: Channel[Protocol.AnswerQuestion]) -> App.Model
  start = model_of(70, 24)
  backend = start.backend.with(
    answer_question: ->(_id, _question, request) {
      _ = replies.send(request, 1000)
      ok()
    },
  )

  ready = start.with(id: "s1", backend: backend, prompt: prompt, cursor: prompt.length, turn: true)
  shown = streamed(ready, 1, Protocol.Event.QuestionAsked(questions_asked()))
  # The keys count at once: the guard has its own test.
  shown.with(questions: guarded(shown.questions, 0))
end

def guarded(panel: Questions.Panel, ms: Int) -> Questions.Panel = panel.with(guard_ms: ms)

# The keys pick an option of each question, or type an answer of the user's own, and the last Enter sends them all.
def test_the_panel_answers_the_questions_of_the_model() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = asked_model("", replies)
  screen = rows(model).join("\n")
  for text in ["question 1/2 · Database: Which database?", "1. Postgres — One server", "3. Your own answer:"]
    try Test.assert(screen.include?(text), screen)
  end

  for msg in [key_char("3"), key_char("M"), key_char("y"), backspace(), enter()]
    model = App.update(model, msg).model
  end

  try Test.assert(rows(model).join("\n").include?("question 2/2 · Checks"), rows(model).join("\n"))
  down = key(TUI.Key.Down, TUI.Mods())
  back = key(TUI.Key.Left, TUI.Mods())
  for msg in [
    back,
    key_char("x"),
    enter(),
    key_char(" "),
    down,
    key_char(" "),
    down,
    key_char("z"),
    key(TUI.Key.Ctrl("u"), TUI.Mods()),
    key_char("o"),
    key_char("k"),
    back,
    enter(),
  ]
    model = App.update(model, msg).model
  end

  try Test.assert(rows(model).join("\n").include?("[x] Your own answer: ok"), rows(model).join("\n"))
  sent = App.update(model, enter())
  reply = run(sent.cmds[0])[0]
  answers = [["Mx"], ["Lint", "Tests", "ok"]]
  try Test.eq(replies.recv(1000), ok(Protocol.AnswerQuestion(answers: some(answers))))
  done = App.update(sent.model, reply).model
  try Test.eq([done.questions.pending.size.to_s, done.prompt], ["0", ""])

  stopped = App.update(asked_model("", replies), escape())
  _ = run(stopped.cmds[0])
  Test.eq(replies.recv(1000), ok(Protocol.AnswerQuestion(dismiss: some(true))))
end

# The first frame comes before any message. Letters typed over the options are the user's own answer, so an Enter after
# them picks no option.
def test_a_session_opens_on_its_waiting_question_and_letters_answer_it() -> Result[Void]
  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m",
    last_event_id: 5,
    turn_id: some("t1"),
    turn_from_event_id: some(4),
    pending_approvals: [],
    history: [],
    pending_questions: [questions_asked()],
  )

  start = model_of(70, 24)
  opened = try Session.resume(start.with(backend: start.backend.with(session: ->(_id: String) { ok(session) })), "s1")
  try Test.assert(rows(opened).join("\n").include?("question 1/2 · Database"), rows(opened).join("\n"))
  shown = App.update(opened, App.Msg.StatusTick).model
  try Test.eq(shown.questions.focused, true)
  ready = shown.with(questions: guarded(shown.questions, 0))
  typed = App.update(App.update(ready, key_char("n")).model, key_char("o")).model
  try Test.assert(rows(typed).join("\n").include?("Your own answer: no"), rows(typed).join("\n"))
  for c in ["2", " ", "D", "B"]
    ready = App.update(ready, key_char(c)).model
  end

  Test.assert(rows(ready).join("\n").include?("Your own answer: 2 DB"), rows(ready).join("\n"))
end

# The side panel takes the keys when it opens, and Esc closes it, also with the keys back at the question.
def test_esc_closes_the_side_panel_and_not_the_question() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = asked_model("", replies)
  log = Protocol.ServerLog(lines: ["ready"], warnings: [], warning_count: 0)
  model = model.with(backend: model.backend.with(server_log: ->(_lines: Int) { ok(log) }))
  logs = key(TUI.Key.Ctrl("p"), TUI.Mods())
  opened = App.update(model, logs).model
  try Test.eq([opened.side.some?, opened.questions.focused], [true, false])
  for before in [opened, App.update(opened, tab()).model]
    closed = App.update(before, escape()).model
    try Test.eq([closed.side.some?, closed.stopping, closed.questions.sending.some?], [false, false, false])
  end

  Test.eq(opened.questions.pending.size, 1)
end

# The question comes while the editor of Ctrl+G is open, and is handled before the text that the editor gives.
def test_text_from_the_editor_keeps_the_keys_from_a_question() -> Result[Void]
  start = model_of(70, 24).with(id: "s1", turn: true, editing: true)
  asked = streamed(start, 1, Protocol.Event.QuestionAsked(questions_asked()))
  try Test.eq(asked.questions.focused, false)
  # Also when the question had the keys.
  held = asked.with(questions: guarded(App.update(asked, tab()).model.questions.with(focused: true), 0))
  edited = App.update(held, App.Msg.Edited(ok("use the other branch"))).model
  try Test.eq([edited.prompt, edited.questions.focused.to_s], ["use the other branch", "false"])
  sent = App.update(edited, enter()).model
  Test.eq([sent.prompt, sent.questions.sending.some?.to_s, sent.questions.at.to_s], ["", "false", "0"])
end

# With the question's Tab the side panel gives the keys up, and one owner is left.
def test_tab_takes_the_keys_from_the_side_panel() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = asked_model("", replies)
  log = Protocol.ServerLog(lines: ["ready"], warnings: [], warning_count: 0)
  wide = App.update(model, App.Msg.Key(TUI.Event.Resize(160, 24))).model
  wide = wide.with(backend: wide.backend.with(server_log: ->(_lines: Int) { ok(log) }))
  opened = App.update(wide, key(TUI.Key.Ctrl("p"), TUI.Mods())).model
  tabbed = App.update(opened, tab()).model
  try Test.eq([tabbed.questions.focused, tabbed.side.unwrap!.focused], [true, false])
  back = App.update(tabbed, key(TUI.Key.F(6), TUI.Mods())).model
  Test.eq([back.questions.focused, back.side.unwrap!.focused], [false, true])
end

# An approval hides the question; what the user types meanwhile keeps the keys when the question is back.
def test_a_question_that_an_approval_hid_does_not_take_the_keys_of_a_prompt() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = asked_model("", replies)
  try Test.eq(model.questions.focused, true)
  request = Protocol.ApprovalRequested(approval_id: "a1", call_id: "c2", tool: "bash", preview: "make", detail: "")
  done = Protocol.ApprovalResolved(
    approval_id: "a1",
    decision: Protocol.Decision.Allow,
    source: Protocol.ApprovalSource.Client,
  )

  hidden = streamed(model, 2, Protocol.Event.ApprovalRequested(request))
  back = streamed(App.update(hidden, key_char("h")).model, 3, Protocol.Event.ApprovalResolved(done))
  try Test.eq([back.prompt, back.questions.focused.to_s], ["h", "false"])
  sent = App.update(back, enter()).model
  try Test.eq([sent.prompt, sent.questions.pending.size.to_s], ["", "1"])
  Test.eq(sent.questions.sending, none)
end

# A picker over the question takes the keys, and the question starts its guard again when it is back. A dialog keeps
# them until Tab, also on a narrow screen, where a side panel was open before it.
def test_a_picker_or_a_dialog_over_a_question_keeps_the_keys() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = asked_model("", replies)
  waiting = model.with(questions: long_shown(model.questions))
  typed = App.update(waiting.with(picker: some(Picker.Picker())), key(TUI.Key.Down, TUI.Mods())).model
  try Test.eq(typed.questions.drafts[0].row, 0)
  back = App.update(typed, escape()).model
  try Test.eq([back.picker.none?, back.questions.focused], [true, true])
  twice = App.update(App.update(back, escape()).model, enter()).model
  try Test.eq([twice.questions.sending.none?, twice.stopping], [true, false])

  tabbed = App.update(App.update(with_log(model), key(TUI.Key.Ctrl("p"), TUI.Mods())).model, tab()).model
  try Test.eq(tabbed.questions.focused, true)
  dialog = App.update(tabbed, key(TUI.Key.F(4), TUI.Mods())).model
  try Test.eq([dialog.agents_panel.some?, dialog.questions.focused], [true, false])
  closed = App.update(dialog, escape()).model
  Test.eq([closed.agents_panel.none?, closed.questions.focused], [true, false])
end

# Two Enters in a row answer the first question only: the next one has its own guard.
def test_the_next_question_has_its_guard() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = asked_model("", replies)
  ready = model.with(questions: long_shown(model.questions))
  twice = App.update(App.update(ready, enter()).model, enter()).model
  try Test.eq([twice.questions.at.to_s, twice.questions.sending.some?.to_s], ["1", "false"])
  try Test.eq(App.update(twice, escape()).model.questions.sending, none)
  # The keys that end nothing do not wait.
  Test.eq(App.update(twice, key(TUI.Key.Left, TUI.Mods())).model.questions.at, 0)
end

# The keys that the user gave to the prompt stay there after an approval, and an answer half written keeps them when a
# message comes back to the prompt.
def test_a_question_does_not_take_the_keys_back_nor_lose_them_while_writing() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = asked_model("", replies)
  request = Protocol.ApprovalRequested(approval_id: "a1", call_id: "c2", tool: "bash", preview: "make", detail: "")
  done = Protocol.ApprovalResolved(
    approval_id: "a1",
    decision: Protocol.Decision.Allow,
    source: Protocol.ApprovalSource.Client,
  )

  away = App.update(model, tab()).model
  asked = streamed(away, 2, Protocol.Event.ApprovalRequested(request))
  back = streamed(asked, 3, Protocol.Event.ApprovalResolved(done))
  try Test.eq(back.questions.focused, false)

  hidden = streamed(typing(model, "my"), 2, Protocol.Event.ApprovalRequested(request))
  sent = App.update(typing(hidden, "go"), enter()).model
  try Test.eq(
    [sent.prompt, streamed(sent, 3, Protocol.Event.ApprovalResolved(done)).questions.focused.to_s],
    ["", "false"],
  )

  returned = App.update(typing(model, "my").with(editing: true), App.Msg.Edited(ok("!make"))).model
  try Test.eq([returned.prompt, returned.questions.focused.to_s], ["!make", "true"])
  covered = streamed(returned, 2, Protocol.Event.ApprovalRequested(request))
  Test.eq(streamed(covered, 3, Protocol.Event.ApprovalResolved(done)).questions.focused, true)
end

def with_log(model: App.Model) -> App.Model
  log = Protocol.ServerLog(lines: ["ready"], warnings: [], warning_count: 0)
  model.with(backend: model.backend.with(server_log: ->(_lines: Int) { ok(log) }))
end

# The guard ran out long ago: only one that starts again holds the keys.
def long_shown(panel: Questions.Panel) -> Questions.Panel = panel.with(guard_ms: 60_000, shown_at: -100_000)

# `/jobs` has the keys when it opens, a click on it takes them back, and so does one on the prompt.
def test_a_click_takes_the_keys_from_a_question() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = asked_model("", replies)
  wide = App.update(model, App.Msg.Key(TUI.Event.Resize(160, 24))).model
  opened = App.update(typing(wide.with(questions: wide.questions.with(focused: false)), "/jobs"), enter()).model
  try Test.eq([opened.jobs_panel.some?, opened.questions.focused], [true, false])
  tabbed = App.update(opened, tab()).model
  try Test.eq([tabbed.questions.focused, tabbed.side.unwrap!.focused], [true, false])
  beside = App.update(tabbed, press_at(150, 5)).model
  try Test.eq([beside.questions.focused, beside.side.unwrap!.focused], [false, true])
  entered = App.update(beside, enter()).model
  try Test.eq(entered.questions.sending, none)

  # One owner too when the screen was narrow at the Tab.
  narrow = App.update(App.update(opened, App.Msg.Key(TUI.Event.Resize(70, 24))).model, tab()).model
  try Test.eq(App.update(narrow, tab()).model.side.unwrap!.focused, true)
  widened = App.update(narrow, App.Msg.Key(TUI.Event.Resize(160, 24))).model
  try Test.eq([widened.questions.focused, widened.side.unwrap!.focused], [true, false])
  try Test.eq(App.update(widened, press_at(150, 5)).model.questions.focused, false)

  drawn = rows(model)
  # The prompt is the row between its rules, over the question.
  at = drawn.find_index { |row| row.include?("question 1/2") }.unwrap! - 2
  Test.eq(App.update(model, press_at(3, at)).model.questions.focused, false)
end

# The digits of a number of two go together, and go away with another key.
def test_an_option_past_nine_is_picked_by_its_number() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  options = (1..12).to_a.map { |n| Protocol.QuestionOption(label: "option #{n}") }
  asked = Protocol.QuestionAsked(
    question_id: "q2",
    call_id: "c2",
    questions: [Protocol.Question(question: "Which?", header: "Pick", options: options)],
  )

  start = asked_model("", replies)
  empty = start.with(questions: Questions.resolved(start.questions, "q1"))
  shown = streamed(empty, 2, Protocol.Event.QuestionAsked(asked))
  ready = shown.with(questions: guarded(shown.questions, 0))
  picked = App.update(typing(ready, "12"), enter())
  _ = run(picked.cmds[0])
  try Test.eq(replies.recv(1000), ok(Protocol.AnswerQuestion(answers: some([["option 12"]]))))
  text = typing(App.update(typing(ready, "2"), backspace()).model, "no")
  Test.eq(text.questions.drafts[0].typed, "no")
end

def typing(model: App.Model, text: String) -> App.Model
  text.split("").reduce(model, ->(app: App.Model, c: String) { App.update(app, key_char(c)).model })
end

def press_at(x: Int, y: Int) -> App.Msg = App.Msg.Key(TUI.Event.Mouse(TUI.Mouse.Left, x, y, TUI.Mods()))

def streamed(model: App.Model, id: Int, event: Protocol.Event) -> App.Model
  App.update(model, App.Msg.Stream(model.generation, [Client.Item.Event(some(id), event)])).model
end

# Questions that come while the user writes leave the keys to the prompt until Tab, and none counts right after it.
def test_the_questions_do_not_take_the_keys_of_a_prompt() -> Result[Void]
  replies: Channel[Protocol.AnswerQuestion] = Channel.new(2)
  model = App.update(asked_model("draf", replies), key_char("t")).model
  try Test.eq([model.prompt, model.questions.focused.to_s], ["draft", "false"])
  focused = App.update(model, tab()).model
  try Test.eq(focused.questions.focused, true)
  early = App.update(focused.with(questions: guarded(focused.questions, 60_000)), enter())
  try Test.eq([early.cmds.size.to_s, early.model.prompt], ["0", "draft"])
  Test.eq(early.model.questions.sending, none)
end

# A pending approval takes the panel: the list is hidden and Tab goes to the approval. While a turn runs, Esc closes
# the list first and stops the turn the second time.
def test_the_command_list_gives_way_to_an_approval_and_to_esc() -> Result[Void]
  request = Protocol.ApprovalRequested(
    approval_id: "a1",
    call_id: "c1",
    tool: "write_file",
    preview: "x.txt",
    detail: "",
  )

  panel = Approvals.requested(Approvals.Panel(), request, 0)
  asked = model_of(80, 20).with(id: "s1", turn: true, prompt: "/m", cursor: 2, approvals: panel)

  try Test.assert(not rows(asked).any? { |row| row.start_with?("/model [") }, "no list: #{rows(asked)}")
  tabbed = App.update(asked, tab()).model
  try Test.eq([tabbed.prompt, tabbed.approvals.focused.to_s], ["/m", "true"])
  running = model_of(80, 20).with(id: "s1", turn: true, prompt: "/m", cursor: 2)
  closed = App.update(running, escape()).model
  try Test.eq([closed.stopping.to_s, rows(closed).any? { |row| row.start_with?("/model [") }.to_s], ["false", "false"])
  Test.eq(App.update(closed, escape()).model.stopping, true)
end

# The argument of `/model`, `/resume`, `/tree` and `/profile` is listed from the server once its command is typed, in
# the list
# under the editor; `/thinking` lists its levels. Tab completes the selected choice; Enter runs the line as typed. An
# empty session, or the session itself, is in neither the list nor the picker of `/resume`.
def test_arguments_complete_from_the_server() -> Result[Void]
  providers = Protocol.ProviderList(
    provider: "p",
    providers: [Protocol.ProviderInfo(name: "p", api: "chat", models: ["small", "large"])],
  )

  summary = Protocol.SessionSummary(id: "s9", cwd: "/w", model: "m", api: "chat", title: "fix the tests")
  blank = Protocol.SessionSummary(id: "s0", cwd: "/w", model: "m", api: "chat", empty: true)
  own = Protocol.SessionSummary(id: "s1", cwd: "/w", model: "m", api: "chat", title: "this one")
  tree = Protocol.SessionTree(nodes: [Protocol.TreeNode(id: 1, text: "hello", last: 2)])
  profiles = Protocol.ProfileList(
    profiles: [
      Protocol.Profile(name: "build", source: "built-in"),
      Protocol.Profile(name: "plan", source: "built-in"),
    ],
  )

  backend = Client.unreachable_backend().with(
    list_providers: -> { ok(providers) },
    list_sessions: -> { ok(Protocol.SessionList(sessions: [summary, own, blank])) },
    tree: ->(_id: String) { ok(tree) },
    list_profiles: ->(_id: String) { ok(profiles) },
  )

  model = model_of(80, 20).with(backend: backend, id: "s1")
  completed: List[String] = []
  for command in ["/model", "/resume", "/tree", "/profile"]
    asking = App.update(model.with(prompt: command, cursor: command.length), key_char(" "))
    try Test.eq(asking.cmds.size, 1)
    listed = App.update(asking.model, run(asking.cmds[0])[0]).model
    picked = App.update(App.update(listed, down()).model, tab()).model
    completed = completed.push(picked.prompt)
  end

  try Test.eq(completed, ["/model p/large", "/resume s9", "/tree 1", "/profile plan"])
  # The picker of `/resume` leaves out an empty session and the session itself, as its list does.
  picking = App.update(model.with(prompt: "/resume", cursor: 7), enter()).model
  try Test.eq(picking.picker.map { |p| p.sessions.map { |s| s.id } }, some(["s9"]))
  levels = model.with(prompt: "/thinking h", cursor: 11)
  try Test.assert(rows(levels).any? { |row| row.start_with?("high") }, "#{rows(levels)}")
  try Test.eq(App.update(levels, tab()).model.prompt, "/thinking high")
  # The tree listed for `/tree N` is the one its numbers name; leaving the command forgets the choices.
  asking = App.update(model.with(prompt: "/tree", cursor: 5), key_char(" "))
  listed = App.update(asking.model, run(asking.cmds[0])[0]).model
  try Test.eq([listed.listed.some?, rows(listed).any? { |row| row.start_with?("1. ") }], [true, true])
  left = App.update(listed, backspace()).model
  try Test.eq(left.arguments.none?, true)
  # Enter runs the line as typed, with no completion.
  typed = App.update(listed.with(prompt: "/thinking hi", cursor: 12), enter()).model
  try Test.eq(typed.entries.last.text, "the thinking level is one of low, medium, high, default")
  # A late `/tree` list, once the prompt holds `/model `, leaves the listed tree alone and asks for the models.
  late = App.update(model.with(prompt: "/tree", cursor: 5), key_char(" "))
  moved_on = late.model.with(prompt: "/model ", cursor: 7)
  replied = App.update(moved_on, run(late.cmds[0])[0])
  try Test.eq([replied.model.listed.none?, replied.model.arguments.none?, replied.cmds.size == 1], [true, true, true])
  try Test.eq(App.update(replied.model, run(replied.cmds[0])[0]).model.arguments.map { |a| a.command }, some("/model"))
  # A read that fails is noted once and not asked again while the command stays.
  odd = "down#{String.from_code(0x1B)}[2J"
  down = model.with(backend: backend.with(list_providers: -> { error(odd, kind: Client.KIND_UNREACHABLE) }))
  failing = App.update(down.with(prompt: "/model", cursor: 6), key_char(" "))
  failed = App.update(failing.model, run(failing.cmds[0])[0]).model
  again = App.update(failed, key_char("x"))
  notes = again.model.entries.select { |entry| entry.text.include?("not listed") }
  try Test.eq([notes.size, again.cmds.size], [1, 0])
  try Test.assert(notes[0].text.end_with?("down [2J"), notes[0].text)
  # Nor when the cursor leaves the argument and comes back.
  back = App.update(App.update(again.model, ctrl("a")).model, ctrl("e"))
  Test.eq([back.cmds.size == 0, back.model.arguments_failed == some("/model")], [true, true])
end

# A control or bidi character in a model name or a session's folder shows as a space in the argument list.
def test_argument_rows_show_no_control_characters() -> Result[Void]
  rtl = String.from_code(0x202E)
  escape = String.from_code(0x1B)
  providers = Protocol.ProviderList(
    provider: "p",
    providers: [Protocol.ProviderInfo(name: "p", api: "chat", models: ["sm#{rtl}all"])],
  )

  summary = Protocol.SessionSummary(id: "s9", cwd: "/w#{escape}x", model: "m", api: "chat", title: "t")
  backend = Client.unreachable_backend().with(
    list_providers: -> { ok(providers) },
    list_sessions: -> { ok(Protocol.SessionList(sessions: [summary])) },
  )

  model = model_of(80, 20).with(backend: backend, id: "s1")
  shown: List[Bool] = []
  for pair in [["/model", "p/sm all"], ["/resume", "s9  /w x  m"]]
    asking = App.update(model.with(prompt: pair[0], cursor: pair[0].length), key_char(" "))
    listed = App.update(asking.model, run(asking.cmds[0])[0]).model
    shown = shown.push(rows(listed).any? { |row| row.include?(pair[1]) })
  end

  Test.eq(shown, [true, true])
end

# An Alt key types nothing: not in the prompt, not over a selected prompt, not in a picker's filter, not in a key.
def test_an_alt_key_types_nothing() -> Result[Void]
  alt_x = App.Msg.Key(TUI.Event.Char("x", TUI.Mods(alt: true)))
  typed = App.update(model_of(40, 8).with(prompt: "ab", cursor: 2), alt_x).model
  selected = App.update(model_of(40, 8).with(prompt: "keep", cursor: 4, prefilled: true), alt_x).model
  picking = App.update(model_of(40, 8).with(picker: some(Picker.Picker())), alt_x).model
  secret = App.update(model_of(40, 8).with(key_for: some("openai")), alt_x).model
  Test.eq(
    [typed.prompt, selected.prompt, picking.picker.map { |p| p.filter }.unwrap_or("closed"), secret.secret],
    ["ab", "keep", "", ""],
  )
end

# Ctrl+D on an empty prompt does not quit while a command runs, an approval waits or a message is on its way.
def test_ctrl_d_waits_for_what_runs() -> Result[Void]
  request = Protocol.ApprovalRequested(approval_id: "a1", call_id: "c1", tool: "write_file", preview: "x", detail: "")
  waiting = [
    model_of(40, 8).with(shell: true),
    model_of(40, 8).with(approvals: Approvals.requested(Approvals.Panel(), request, 0)),
    model_of(40, 8).with(outbox: [State.Outgoing(text: "hi")]),
    model_of(40, 8).with(moving: true),
    model_of(40, 8).with(stopping: true),
  ]

  for model in waiting
    try Test.eq(App.update(model, ctrl("d")).model.exit, none)
  end

  sent = App.update(model_of(40, 8).with(id: "s1", prompt: "hi", cursor: 2), enter()).model
  after = App.update(sent, ctrl("d")).model
  Test.eq([after.exit.none?, texts(after.outbox) == ["hi"]], [true, true])
end

# One key deletes or crosses a whole character: a flag (two flag letters), a skin tone, a ZWJ sequence.
def test_a_key_takes_a_whole_character() -> Result[Void]
  spain = "#{String.from_code(0x1F1EA)}#{String.from_code(0x1F1F8)}"
  france = "#{String.from_code(0x1F1EB)}#{String.from_code(0x1F1F7)}"
  thumb = "#{String.from_code(0x1F44D)}#{String.from_code(0x1F3FD)}"
  zwj = String.from_code(0x200D)
  coder = "#{String.from_code(0x1F469)}#{String.from_code(0x1F3FD)}#{zwj}#{String.from_code(0x1F4BB)}"
  delete = key(TUI.Key.Delete, TUI.Mods())
  flags = model_of(40, 8).with(prompt: spain + france, cursor: 0)
  try Test.eq(App.update(flags, delete).model.prompt, france)
  right = App.update(flags, key(TUI.Key.Right, TUI.Mods())).model
  try Test.eq([right.cursor, App.update(right, key(TUI.Key.Right, TUI.Mods())).model.cursor], [2, 4])
  try Test.eq(App.update(model_of(40, 8).with(prompt: thumb + "x", cursor: 0), delete).model.prompt, "x")
  try Test.eq(App.update(model_of(40, 8).with(prompt: coder + "!", cursor: 0), delete).model.prompt, "!")
  ending = model_of(40, 8).with(prompt: "a" + coder, cursor: 5)
  try Test.eq(App.update(ending, backspace()).model.prompt, "a")
  try Test.eq(App.update(ending, key(TUI.Key.Left, TUI.Mods())).model.cursor, 1)
  Test.eq(App.update(flags.with(cursor: 4), backspace()).model.prompt, spain)
end

# A step back from each character boundary lands on the boundary before it, over random text of flag letters, joiners,
# skin tones, keycaps, combining marks and line breaks.
def test_a_step_back_undoes_a_step_forward() -> Result[Void]
  pieces = [0x61, 0x0A, 0x200D, 0x1F1EA, 0x1F1F8, 0x1F1EB, 0x1F3FD, 0x20E3, 0xFE0F, 0x0301, 0x1F469, 0x31].map { |code|
    String.from_code(code)
  }

  for _round in 1..400
    text = (1..Random.int(1, 12)).to_a.map { |_i| pieces[Random.int(0, pieces.size - 1)] }.join("")
    ends = [0]
    while ends.last < text.length
      ends = ends.push(Prompt.next_char(text, ends.last))
    end

    backs = ends.drop(1).map { |at| Prompt.previous_char(text, at) }
    codes = text.split("").map { |c| c.code }
    try Test.eq([codes, backs], [codes, ends.take(ends.size - 1)])
  end

  ok()
end

# Ctrl+G gives the prompt to the editor through a file only the user can read, in a folder removed afterwards, and
# takes back what it saved; with no editor, a failed one or a Ctrl+C meanwhile the prompt and the client stay.
def test_ctrl_g_edits_the_prompt_in_the_editor() -> Result[Void]
  folder = "#{System.env("TMPDIR").unwrap_or("/tmp")}/tui-editor-#{Random.int(0, 999_999_999)}"
  try Dir.mkdir_private(folder)
  seen = "#{folder}/seen"
  lines = [
    "printf '%s %s %s\\n' \"$(stat -c %a \"$1\")\" \"$(stat -c %a \"$(dirname \"$1\")\")\" \"$1\" > #{seen}",
    "cat \"$1\" >> #{seen}",
    "printf 'from the editor\\n' > \"$1\"",
  ]

  try File.write_text("#{folder}/editor", lines.join("\n"))
  edits = Editor.folder_of(folder, Time.now_ms / 1000)
  paste = "pasted words"
  draft = model_of(40, 8).with(
    prompt: "draft #{Input.token(1, paste)}",
    pastes: [Input.Paste(text: paste)],
    cursor: 2,
    editor: "sh #{folder}/editor",
    edits: edits,
  )

  opening = App.update(draft, ctrl("g"))
  try Test.eq([opening.model.editing, opening.cmds.size == 1], [true, true])
  back = App.update(opening.model, run(opening.cmds[0])[0]).model
  recorded = File.read_text(seen).unwrap_or("").split("\n")
  left = Dir.list(edits)
  try Test.eq(
    [back.prompt == "from the editor", back.cursor == 15, back.editing, back.pastes.empty?],
    [true, true, false, true],
  )

  modes = recorded[0].split(" ")
  try Test.eq(
    [modes[0], modes[1], modes[2], recorded[1]],
    ["600", "700", "#{edits}/#{System.pid()}/prompt.md", "draft pasted words"],
  )

  try Test.eq(left.unwrap_or(["unread"]), [])
  unset = App.update(draft.with(editor: ""), ctrl("g"))
  try Test.eq([unset.cmds.size == 0, unset.model.entries.last.text.include?("set $VISUAL or $EDITOR")], [true, true])

  try Test.assert(App.update(draft.with(edits: ""), ctrl("g")).cmds.empty?, "no folder, no editor")
  failing = App.update(draft.with(editor: "false"), ctrl("g"))
  failed = App.update(failing.model, run(failing.cmds[0])[0]).model
  _ = Path.remove(folder)
  try Test.eq(
    [failed.prompt, failed.entries.last.text, failed.pastes.size.to_s],
    [draft.prompt, "error: the prompt was not edited: the editor exited with 1", "1"],
  )

  interrupted = App.update(opening.model, App.Msg.Signal(some(System.Signal.Int)))
  try Test.eq([interrupted.model.exit.none?, interrupted.cmds.size == 1], [true, true])
  try Test.eq(App.update(draft, App.Msg.Signal(some(System.Signal.Int))).model.exit, some(130))
  Test.eq([State.editor_of(" ", " vi "), State.editor_of("code -w", "vi")], ["vi", "code -w"])
end

# A new session keeps what belongs to the client: Ctrl+G, on the key of the config, still opens the editor, and
# `/mouse` turns the mouse on again after it was off.
def test_a_new_session_keeps_the_editor_the_keys_and_the_mouse() -> Result[Void]
  start = model_of(80, 20)
  session = Protocol.Session(
    id: "s2",
    cwd: ".",
    model: "m",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
  )

  backend = start.backend.with(
    create_session: ->(_request: Protocol.NewSession) { ok("s2") },
    session: ->(_id: String) { ok(session) },
  )

  app = start.with(
    backend: backend,
    write: ->(_text: String) { nil },
    prompt: "/new",
    cursor: 4,
    editor: "vi-of-the-test",
    edits: "/nowhere",
    mouse: false,
    keys: Client.effective([Protocol.KeySetting(action: "edit_prompt", key: "f9")]),
  )

  renewed = App.update(app, enter()).model
  try Test.eq([renewed.id, renewed.prompt, renewed.editor], ["s2", "", "vi-of-the-test"])
  try Test.eq(App.update(renewed, key(TUI.Key.F(9), TUI.Mods())).model.editing, true)
  Test.eq(App.update(renewed.with(prompt: "/mouse", cursor: 6), enter()).model.mouse, true)
end

# An edit folder stays at the start while it is younger than a day, whatever its pid: it may be another client's edit.
# An older one is what a killed client left, and goes.
def test_the_edit_folders_older_than_a_day_are_cleared() -> Result[Void]
  folder = "#{System.env("TMPDIR").unwrap_or("/tmp")}/tui-edits-#{Random.int(0, 999_999_999)}"
  try Dir.mkdir_private(folder)
  try Dir.mkdir("#{folder}/edits/999999999")
  try File.write_text("#{folder}/edits/999999999/prompt.md", "left")
  now_s = Time.now_ms / 1000
  fresh = Dir.list(Editor.folder_of(folder, now_s))
  old = Dir.list(Editor.folder_of(folder, now_s + 2 * 86_400))
  _ = Path.remove(folder)
  Test.eq([fresh.unwrap_or(["unread"]), old.unwrap_or(["unread"]).map { |name| "kept #{name}" }], [["999999999"], []])
end

# /export writes the session's branch to the file in a task and says where; a file that exists is refused.
def test_export_writes_the_session_and_says_where() -> Result[Void]
  dir = "#{System.env("TMPDIR").unwrap_or("/tmp")}/tui-export-#{Random.int(0, 999_999_999)}"
  try Dir.mkdir_private(dir)
  exported = Protocol.SessionExport(id: "s1", title: "Hi", created_ms: 0, entries: [], todos: [])
  backend = Client.unreachable_backend().with(exported: ->(_id: String) { ok(exported) })
  model = model_of(80, 20).with(backend: backend, id: "s1", prompt: "/export #{dir}/out.md", cursor: 0)
  asking = App.update(model, enter())
  written = App.update(asking.model, run(asking.cmds.last)[0]).model
  retry = App.update(written.with(prompt: "/export #{dir}/out.md"), enter())
  again = App.update(retry.model, run(retry.cmds.last)[0])
  text = File.read_text("#{dir}/out.md")
  _ = Path.remove(dir)
  try Test.eq(written.entries.last.text, "exported to #{dir}/out.md")
  try Test.assert(again.model.entries.last.text.include?("exists: add --force"), again.model.entries.last.text)
  try Test.assert(text.unwrap_or("").start_with?("# Hi\n"), "the file")
  Test.eq(
    App.update(model_of(80, 20).with(prompt: "/export"), enter()).model.entries.last.text,
    "no session to export yet",
  )
end

# Alt+y (or Escape and y read together) on a focused approval panel answers nothing and types nothing; y allows.
def test_alt_y_does_not_answer_an_approval() -> Result[Void]
  request = Protocol.ApprovalRequested(
    approval_id: "a1",
    call_id: "c1",
    tool: "write_file",
    preview: "x.txt",
    detail: "",
  )

  panel = Approvals.requested(Approvals.Panel(guard_ms: 0), request, 0).with(focused: true)
  asked = model_of(80, 20).with(id: "s1", turn: true, approvals: panel)
  alt = App.update(asked, App.Msg.Key(TUI.Event.Char("y", TUI.Mods(alt: true))))
  try Test.eq([alt.model.approvals.answering.none?, alt.cmds.empty?, alt.model.prompt == ""], [true, true, true])
  plain = App.update(asked, key_char("y"))
  Test.eq([plain.model.approvals.answering, some("#{plain.cmds.size}")], [some("a1"), some("1")])
end

def model_of(width: Int, height: Int) -> App.Model
  options = Args.Options(
    state_dir: none,
    server_command: none,
    session: none,
    cwd: none,
    model: none,
    api: none,
    thinking: false,
  )

  App.seed(Client.unreachable_backend(), options, Channel.new(1), width, height)
end

# The footer: the folder (home as ~), the branch and the first line of the first user message (not a command the prompt
# history has); then the status, the last model call (its prompt, its output, the cache read and the part cached), the
# session's cost, the prompt in the window, and the model with its level on the right. A `usage` event updates it, the
# end of a turn reads the branch again, and the branch of a session opened since is dropped.
def test_the_footer_shows_the_place_the_usage_and_the_model() -> Result[Void]
  model = model_of(100, 8).with(
    id: "s1",
    cwd: "/home/ana/app",
    home: "/home/ana/",
    history: ["/help", "Fix the parser."],
    entries: [
      Transcript.Entry(kind: Transcript.Kind.Notice, text: "session s1"),
      Transcript.Entry(
        kind: Transcript.Kind.User,
        text: "\n  Fix the#{String.from_code(27)}parser.\nIt fails on tabs.",
      ),
    ],
    serving: "local/qwen3",
    effort: some("high"),
  )

  try Test.eq(
    rows(model).drop(6),
    [
      "~/app · Fix the parser.",
      "ready · Enter send · Esc stop · ^C quit · ^P logs · ^J newline                (local) qwen3 · high",
    ],
  )

  used = Protocol.Usage(
    input: 1200,
    output: 340,
    cache_read: 3600,
    cache_write: 0,
    context: 4800,
    session_cost: some(0.0125),
    window: some(32_000),
    call_output: some(40),
  )

  counted = App.update(
    model,
    App.Msg.Stream(model.generation, [Client.Item.Event(some(5), Protocol.Event.Usage(used))]),
  ).model

  try Test.eq(
    rows(counted).last,
    "ready · ↑4.8k ↓40 R3.6k 75% cached $0.013 15.0%/32k · Enter send · Esc stop   (local) qwen3 · high",
  )

  finished = Protocol.Event.TurnFinished(
    Protocol.TurnFinished(turn_id: "t1", stop_reason: Protocol.StopReason.EndTurn),
  )

  ended = App.update(
    counted.with(turn: true),
    App.Msg.Stream(model.generation, [Client.Item.Event(some(6), finished)]),
  )

  try Test.eq(ended.cmds.flat_map { |cmd| run(cmd) }.select { |msg| branch?(msg) }.size, 1)
  named = App.update(ended.model, App.Msg.Branch(model.opened, "main")).model
  try Test.eq(rows(named)[6], "~/app (main) · Fix the parser.")
  Test.eq(App.update(named, App.Msg.Branch(model.opened - 1, "old")).model.branch, "main")
end

# The login of a local server lists its base URL; picked, it asks for a new one (the prompt empty, the note says the
# current one), and Esc cancels it.
def test_a_local_login_is_listed_with_its_url_and_asks_for_one() -> Result[Void]
  label = "a local server of the OpenAI API (llama.cpp)"
  url = "http://127.0.0.1:8080/v1"
  local = Protocol.LoginStatus(
    name: "local",
    label: label,
    key_env: "FINN_BASE_URL",
    from: "",
    coming: false,
    asks: Protocol.ASKS_URL,
    base_url: url,
  )

  picking = model_of(80, 12).with(picker: some(Picker.logins(Protocol.LoginList(providers: [local], first: false))))
  try Test.assert(rows(picking).any? { |row| row.include?("local  base URL, now #{url}") }, "#{rows(picking)}")

  asked = App.update(picking, enter()).model
  try Test.eq(
    [asked.key_for, some(asked.secret), some(asked.asking_url.to_s)],
    [some("local"), some(""), some("true")],
  )

  try Test.assert(asked.entries.last.text.include?("now #{url}"), asked.entries.last.text)
  cancelled = App.update(asked, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model
  try Test.eq([cancelled.secret, "#{cancelled.key_for}", cancelled.asking_url.to_s], ["", "none", "false"])
  stored = local.with(from: "stored", base_url: "http://127.0.0.1:9090/v1")
  done = App.update(cancelled, App.Msg.LoggedIn("local", ok(stored))).model
  Test.eq(done.entries.last.text, "local is set up at http://127.0.0.1:9090/v1: /model lists its models")
end

# A login offers a session on `local` (the fallback of a first start) the models of the provider set up, in the
# picker: Enter moves it, also while a turn runs (from the next turn on), and the footer shows it; Esc keeps it on
# `local`. With no model the note says how to name one; a session on another provider stays.
def test_a_login_offers_a_local_session_the_new_provider() -> Result[Void]
  providers = Protocol.ProviderList(
    provider: "local",
    providers: [
      Protocol.ProviderInfo(name: "local", api: "openai", models: ["qwen"]),
      Protocol.ProviderInfo(name: "box", api: "openai", models: ["m1"]),
      Protocol.ProviderInfo(name: "many", api: "openai", models: ["a", "b"]),
      Protocol.ProviderInfo(name: "bare", api: "openai", models: []),
    ],
  )

  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m1",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
    provider: "box",
  )

  changes: Channel[Protocol.UpdateSession] = Channel.new(4)
  backend = Client.unreachable_backend().with(
    session: ->(_id: String) { ok(session) },
    update_session: ->(_id: String, change: Protocol.UpdateSession) {
      _ = changes.send(change, 0)
      ok()
    },
    list_providers: -> { ok(providers) },
  )

  local = model_of(100, 12).with(backend: backend, id: "s1", serving: "local/qwen")
  status = ->(name: String) {
    ok(Protocol.LoginStatus(name: name, label: "", key_env: "KEY", from: "stored", coming: false))
  }

  offered = App.update(local.with(turn: true), App.Msg.LoggedIn("box", status.call("box"))).model
  try Test.eq(
    offered.entries.last.text,
    "box is set up (KEY would also work): pick a model of box, or Esc to stay on local",
  )

  try Test.eq(offered.picker.map { |p| p.models }, some(["box/m1"]))
  moved = App.update(offered, enter()).model
  try Test.eq(changes.recv(0), ok(Protocol.UpdateSession(provider: some("box"), model: some("m1"))))
  try Test.eq([moved.entries.last.text, moved.turn.to_s], ["model box/m1 from the next turn", "true"])
  try Test.assert(rows(moved.with(turn: false)).last.end_with?("(box) m1"), rows(moved).last)
  kept = App.update(offered, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model
  try Test.eq([kept.picker.none?.to_s, kept.serving], ["true", "local/qwen"])
  many = App.update(local, App.Msg.LoggedIn("many", status.call("many"))).model
  try Test.eq(many.picker.map { |p| p.models }, some(["many/a", "many/b"]))
  bare = App.update(local, App.Msg.LoggedIn("bare", status.call("bare"))).model
  try Test.eq(bare.entries.last.text, "bare is set up (KEY would also work): /model bare/NAME picks one of its models")
  stays = App.update(local.with(serving: "box/m1"), App.Msg.LoggedIn("many", status.call("many"))).model
  try Test.eq(stays.entries.last.text, "many is set up (KEY would also work): /model lists its models")
  Test.eq(changes.recv(0).ok?, false)
end

# A login that made its provider the default moves the session of the first start, which is on `local`, there too.
def test_a_login_that_made_the_default_moves_the_local_session() -> Result[Void]
  session = Protocol.Session(
    id: "s1",
    cwd: ".",
    model: "m1",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
    provider: "box",
  )

  changes: Channel[Protocol.UpdateSession] = Channel.new(4)
  backend = Client.unreachable_backend().with(
    session: ->(_id: String) { ok(session) },
    update_session: ->(_id: String, change: Protocol.UpdateSession) {
      _ = changes.send(change, 0)
      ok()
    },
  )

  local = model_of(100, 12).with(backend: backend, id: "s1", serving: "local/qwen", first_login: true)
  status = Protocol.LoginStatus(
    name: "box",
    label: "",
    key_env: "KEY",
    from: "stored",
    coming: false,
    made_default: true,
  )

  moved = App.update(local, App.Msg.LoggedIn("box", ok(status))).model
  try Test.eq(changes.recv(0), ok(Protocol.UpdateSession(provider: some("box"))))
  try Test.eq(moved.serving, "box/m1")
  try Test.assert(moved.entries.last.text.include?("the session is on box/m1"), moved.entries.last.text)
  later = App.update(local.with(first_login: false), App.Msg.LoggedIn("box", ok(status))).model
  Test.eq([later.serving, changes.recv(0).ok?.to_s], ["local/qwen", "false"])
end

# `finn login` says what happened on the console once the screen is closed: the provider, whether `finn` uses it now
# or needs `--provider`, and a cancel by Esc is a status 0 with its own line.
def test_finn_login_ends_with_a_line_for_the_console() -> Result[Void]
  status = Protocol.LoginStatus(name: "groq", label: "", key_env: "GROQ_API_KEY", from: "stored", coming: false)
  only = model_of(60, 12).with(login_only: true)
  made = App.update(only, App.Msg.LoggedIn("groq", ok(status.with(made_default: true)))).model
  first = try App.outcome(made)
  try Test.eq(["#{first.code}", "#{first.line}"], ["0", "some(\"finn: logged in to groq; run `finn` to start\")"])
  kept = try App.outcome(App.update(only, App.Msg.LoggedIn("groq", ok(status))).model)
  try Test.eq(kept.line, some("finn: logged in to groq; use `finn --provider groq`, or /model, to use it"))
  env = try App.outcome(App.update(only, App.Msg.LoggedIn("groq", ok(status.with(from: "env")))).model)
  try Test.eq(env.line, some("finn: logged in to groq; GROQ_API_KEY is set in the environment and wins over it"))

  keyless = Protocol.LoginList(providers: [status], first: false)
  asking = App.update(only.with(picker: some(Picker.logins(keyless))), enter()).model
  cancelled = try App.outcome(App.update(asking, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model)
  try Test.eq(["#{cancelled.code}", "#{cancelled.line}"], ["0", "some(\"finn: login cancelled\")"])
  failed = try App.outcome(App.update(only, App.Msg.LoggedIn("groq", error("refused"))).model)
  Test.eq(["#{failed.code}", "#{failed.line}"], ["1", "none"])
end

# Enter on the untouched list of `/model`, `/resume`, `/tree` and `/fork` runs the command with the first row shown
# (the session's model for `/model`): one step, no picker. Tab only completes. `/thinking` still sends the line as
# typed, and a row moved to in the list of one command does not count once the command changes.
def test_enter_on_an_argument_list_runs_the_row() -> Result[Void]
  providers = Protocol.ProviderList(
    provider: "p",
    providers: [Protocol.ProviderInfo(name: "p", api: "chat", models: ["small", "large"])],
  )

  summary = Protocol.SessionSummary(id: "s9", cwd: "/w", model: "m", api: "chat", title: "fix the tests")
  tree = Protocol.SessionTree(nodes: [Protocol.TreeNode(id: 1, text: "hello", last: 2)])
  calls: Channel[String] = Channel.new(16)
  backend = Client.unreachable_backend().with(
    list_providers: -> { ok(providers) },
    list_sessions: -> { ok(Protocol.SessionList(sessions: [summary])) },
    tree: ->(_id: String) { ok(tree) },
    session: ->(id: String) {
      _ = calls.send("session #{id}", 0)
      error("no session here")
    },
    update_session: ->(_id: String, change: Protocol.UpdateSession) {
      _ = calls.send("update #{change.model.unwrap_or("")}", 0)
      ok()
    },
    branch: ->(_id: String, entry: Int) {
      _ = calls.send("branch #{entry}", 0)
      error("no branch here")
    },
    fork: ->(_id: String, entry: Optional[Int]) {
      _ = calls.send("fork #{entry.unwrap_or(0)}", 0)
      error("no fork here")
    },
  )

  model = model_of(80, 20).with(backend: backend, id: "s1", serving: "p/large", effort: some("high"))
  kinds: List[String] = []
  for command in ["/model", "/resume", "/tree", "/fork", "/thinking"]
    asking = App.update(model.with(prompt: command, cursor: command.length), key_char(" "))
    listed = asking.model
    for cmd in asking.cmds
      listed = App.update(listed, run(cmd)[0]).model
    end

    tabbed = App.update(listed, App.Msg.Key(TUI.Event.Key(TUI.Key.Tab, TUI.Mods()))).model
    kinds = kinds.push(tabbed.prompt)
    try Test.eq(calls.recv(0).ok?, false)
    sent = App.update(listed, enter())
    after = sent.model
    for cmd in sent.cmds
      for msg in run(cmd)
        after = App.update(after, msg).model
      end
    end

    ran: List[String] = []
    while true
      case calls.recv(0)
        ok(call) -> ran = ran.push(call)
        error(_) -> break
      end
    end

    kinds = kinds.push("#{command} #{after.picker.map { |p| p.kind.to_s }.unwrap_or("none")} #{ran.join(",")}")
  end

  # A row moved to in the list of `/fork ` does not count for `/thinking ` typed after Backspace to `/`.
  forking = App.update(model.with(prompt: "/fork", cursor: 5), key_char(" "))
  edited = forking.model
  for cmd in forking.cmds
    edited = App.update(edited, run(cmd)[0]).model
  end

  edited = App.update(edited, down()).model
  for _ in 1..5
    edited = App.update(edited, backspace()).model
  end

  for c in "thinking ".split("")
    edited = App.update(edited, key_char(c)).model
  end

  sent = App.update(edited, enter())
  for cmd in sent.cmds
    _ = run(cmd)
  end

  kinds = kinds.push("#{edited.prompt} #{sent.model.effort.unwrap_or("none")}")
  Test.eq(
    kinds,
    [
      "/model p/large",
      "/model none update large,session s1",
      "/resume s9",
      "/resume none session s9",
      "/tree 1",
      "/tree none branch 1",
      "/fork 1",
      "/fork none fork 1",
      "/thinking high",
      "/thinking none session s1",
      "/thinking  high",
    ],
  )
end

# An argument typed whole is run as typed on Enter, though a row before it also matches (`/model p/gpt-5` with a
# `gpt-5-mini` above it, in any case, also after a move to a row and typing again; `/tree 2` with a node whose text
# holds a 2); a prompt of more than one line is sent as typed.
def test_enter_runs_an_argument_typed_whole_and_not_a_longer_row() -> Result[Void]
  providers = Protocol.ProviderList(
    provider: "p",
    providers: [Protocol.ProviderInfo(name: "p", api: "chat", models: ["gpt-5-mini", "gpt-5"])],
  )

  tree = Protocol.SessionTree(
    nodes: [
      Protocol.TreeNode(id: 1, text: "about 2 things", last: 2),
      Protocol.TreeNode(id: 2, text: "next", last: 2),
    ],
  )

  calls: Channel[String] = Channel.new(16)
  backend = Client.unreachable_backend().with(
    list_providers: -> { ok(providers) },
    tree: ->(_id: String) { ok(tree) },
    session: ->(_id: String) { error("no session here") },
    update_session: ->(_id: String, change: Protocol.UpdateSession) {
      _ = calls.send("update #{change.model.unwrap_or("")}", 0)
      ok()
    },
    branch: ->(_id: String, entry: Int) {
      _ = calls.send("branch #{entry}", 0)
      error("no branch here")
    },
  )

  base = model_of(80, 20).with(backend: backend, id: "s1", serving: "p/gpt-5-mini")
  ran: List[String] = []
  cases = [
    ["/model p/gpt-5", ""],
    ["/model P/GPT-5", ""],
    ["/model p/gpt-5", "down"],
    ["/tree 2", ""],
    ["/model gpt\nmore", ""],
  ]

  for each in cases
    line = each[0]
    name = line.split(" ")[0]
    asking = App.update(base.with(prompt: name, cursor: name.length), key_char(" "))
    listed = asking.model
    for cmd in asking.cmds
      listed = App.update(listed, run(cmd)[0]).model
    end

    first = line.split("\n")[0]
    typed = listed
    if each[1] == "down"
      typed = App.update(typed, down()).model
    end

    for c in first.slice(name.length + 1, first.length - name.length - 1).split("")
      typed = App.update(typed, key_char(c)).model
    end

    typed = typed.with(prompt: line)
    sent = App.update(typed, enter())
    after = sent.model
    for cmd in sent.cmds
      for msg in run(cmd)
        after = App.update(after, msg).model
      end
    end

    got: List[String] = []
    while true
      case calls.recv(0)
        ok(call) -> got = got.push(call)
        error(_) -> break
      end
    end

    ran = ran.push("#{first} #{each[1]}: #{got.join(",")}")
  end

  asking = App.update(base.with(prompt: "/model", cursor: 6), key_char(" "))
  tabbing = asking.model
  for cmd in asking.cmds
    tabbing = App.update(tabbing, run(cmd)[0]).model
  end

  for c in "P/GPT-5".split("")
    tabbing = App.update(tabbing, key_char(c)).model
  end

  tabbed = App.update(tabbing, App.Msg.Key(TUI.Event.Key(TUI.Key.Tab, TUI.Mods()))).model
  try Test.eq(tabbed.prompt, "/model p/gpt-5")
  Test.eq(
    ran,
    [
      "/model p/gpt-5 : update gpt-5",
      "/model P/GPT-5 : update gpt-5",
      "/model p/gpt-5 down: update gpt-5",
      "/tree 2 : branch 2",
      "/model gpt : update gpt\nmore",
    ],
  )
end

# The banner of the warnings of the server: none for a log without them, and the head says what closes it (a click only
# with the mouse on).
def test_the_banner_head_names_what_closes_it() -> Result[Void]
  warned = Protocol.ServerLog(lines: [], warnings: ["WARNING bad skill"], warning_count: 2)
  quiet = Protocol.ServerLog(lines: [], warnings: [], warning_count: 0)
  clicked = banner_of(warned, true)
  try Test.eq(clicked.size, 2)
  try Test.assert(clicked[0].end_with?(": click here or Esc closes this"), clicked[0])
  try Test.assert(banner_of(warned, false)[0].end_with?(": Esc closes this"), "no click without the mouse")
  Test.eq(banner_of(quiet, true), [])
end

def banner_of(log: Protocol.ServerLog, mouse: Bool) -> List[String]
  backend = Client.unreachable_backend().with(server_log: ->(_lines: Int) { ok(log) })
  App.server_notes(model_of(80, 20).with(backend: backend, mouse: mouse)).banner
end

# A coming login cannot be given a key; Esc in the key prompt drops what was typed; under `finn login` the answer to
# the login ends the app. A `/login` or `/logout` line, which may hold a key typed by mistake, is not remembered and
# drops its pastes.
def test_a_login_drops_a_coming_pick_and_a_cancelled_key() -> Result[Void]
  claude = Protocol.LoginStatus(name: "claude", label: "Claude Pro/Max", key_env: "", from: "", coming: true)
  groq = Protocol.LoginStatus(name: "groq", label: "", key_env: "GROQ_API_KEY", from: "", coming: false)
  list = Protocol.LoginList(providers: [groq, claude], first: false)
  picking = model_of(60, 12).with(picker: some(Picker.logins(list)))
  down = App.update(picking, App.Msg.Key(TUI.Event.Key(TUI.Key.Down, TUI.Mods()))).model
  coming = App.update(down, enter()).model
  try Test.eq([coming.picker.none?, coming.key_for.none?], [true, true])
  try Test.assert(coming.entries.any? { |e| e.text.include?("Claude Pro/Max: coming") }, "the coming login is said")
  asked = App.update(picking, enter()).model
  try Test.eq(asked.key_for, some("groq"))
  typed = App.update(asked, App.Msg.Key(TUI.Event.Paste("sk-1\n"))).model
  try Test.eq([typed.secret, typed.prompt], ["sk-1", ""])
  cancelled = App.update(typed, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model
  try Test.eq([cancelled.secret, "#{cancelled.key_for}"], ["", "none"])
  only = typed.with(login_only: true)
  sent = App.update(only, enter())
  try Test.eq([sent.model.secret, "#{sent.cmds.size}"], ["", "1"])
  done = App.update(sent.model, App.Msg.LoggedIn("groq", ok(groq.with(from: "stored"))))
  try Test.eq(done.model.exit, some(0))
  try Test.eq(rows(done.model).any? { |row| row.include?("sk-1") }, false)
  for line in ["/login groq [paste #1]", "/logout sk-3"]
    after = App.update(model_of(60, 12).with(prompt: line, pastes: [Input.Paste(text: "sk-2")]), enter()).model
    try Test.eq([after.history.size, after.pastes.size, after.prompt.size], [0, 0, 0])
  end

  ok()
end

# ChatGPT is a device login: the code and its URL are shown while the app asks the server where the login is; Esc
# stops waiting and drops the answers of that login. Under `finn login` the app ends with the login.
def test_a_device_login_shows_its_code_polls_and_esc_cancels() -> Result[Void]
  chatgpt = Protocol.LoginStatus(
    name: "chatgpt",
    label: "ChatGPT Plus or Pro (Codex)",
    key_env: "",
    from: "",
    coming: false,
    asks: Protocol.ASKS_DEVICE,
  )

  list = Protocol.LoginList(providers: [chatgpt], first: false)
  device = Protocol.DeviceLogin(user_code: "AbCd-1234", url: "https://auth.example/device", expires_in: 900)
  waiting = Protocol.DeviceState(state: Protocol.DEVICE_WAITING, message: "")
  done = Protocol.DeviceState(state: Protocol.DEVICE_DONE, message: "")
  picking = model_of(80, 12).with(picker: some(Picker.logins(list)))
  try Test.assert(rows(picking).any? { |row| row.include?("sign in to ChatGPT Plus or Pro (Codex)") }, "the row")
  started = App.update(picking, enter())
  try Test.eq([started.model.picker.none?, started.model.key_for.none?, started.cmds.size == 1], [true, true, true])
  serial = started.model.device_serial
  shown = App.update(started.model, App.Msg.DeviceStarted("chatgpt", serial, ok(device)))
  try Test.eq(shown.cmds.size, 1)
  dialog = rows(shown.model).join(" ")
  for label in [device.user_code, device.url, "c Copy code", "Esc stop waiting"]
    try Test.assert(dialog.include?(label), label)
  end

  try Test.eq(shown.model.entries.any? { |e| e.text.include?(device.user_code) }, false)
  polled = App.update(shown.model, App.Msg.DevicePolled("chatgpt", serial, ok(waiting)))
  try Test.eq([polled.model.device.some?, polled.cmds.size == 1], [true, true])
  typed = App.update(polled.model, App.Msg.Key(TUI.Event.Char("x", TUI.Mods()))).model
  try Test.eq(typed.prompt, "")
  cancelled = App.update(typed, App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))).model
  try Test.eq(cancelled.device.none?, true)
  late = App.update(cancelled, App.Msg.DevicePolled("chatgpt", serial, ok(done)))
  try Test.eq([late.model.device.none?, late.cmds.size == 0, late.model.exit.none?], [true, true, true])
  only = App.update(picking.with(login_only: true), enter()).model
  again = only.device_serial
  shown_again = App.update(only, App.Msg.DeviceStarted("chatgpt", again, ok(device))).model
  ended = App.update(shown_again, App.Msg.DevicePolled("chatgpt", again, ok(done))).model
  try Test.eq(ended.exit, some(0))
  try Test.eq(ended.device.none?, true)
  failed = App.update(
    shown_again,
    App.Msg.DevicePolled("chatgpt", again, ok(Protocol.DeviceState(state: Protocol.DEVICE_FAILED, message: "denied"))),
  ).model

  try Test.eq(failed.exit, some(1))
  Test.assert(
    failed.entries.any? { |e| e.text.include?("the login of chatgpt failed: denied") },
    "the failure is said",
  )
end

def test_standalone_login_uses_the_server_clipboard_and_skips_closed_requests() -> Result[Void]
  provider = Protocol.LoginStatus(
    name: "chatgpt",
    label: "ChatGPT",
    key_env: "",
    from: "",
    coming: false,
    asks: Protocol.ASKS_DEVICE,
  )

  device = Protocol.DeviceLogin(user_code: "MiX-12", url: "https://auth.example/device", expires_in: 900)
  setting = Protocol.ClipboardSetting(provider: "command", command: ["fake-copy", "--stdin"])
  base = model_of(80, 12)
  backend = base.backend.with(
    list_logins: -> { ok(Protocol.LoginList(providers: [provider], first: false)) },
    device_start: ->(_name: String) { ok(device) },
    display: -> { Client.Display(mouse: true, clipboard: setting) },
  )

  calls: Channel[String] = Channel.new(4)
  seeded = base.with(
    backend: backend,
    write: ->(text: String) { _ = calls.send(text, 0) },
    run: ->(argv: List[String], input: Bytes) {
      _ = calls.send("#{argv.join(" ")}:#{String.from_bytes(input).unwrap!}", 0)
      ok("")
    },
  )

  start = try Logins.login_only(seeded, some("chatgpt"))
  shown = App.update(start.with(effects: []), run(start.effects.last)[0]).model
  copying = App.update(shown, key_char("c"))
  try Test.eq(copying.cmds.size, 1)
  done = App.update(copying.model, run(copying.cmds[0])[0]).model
  try Test.eq(calls.recv(0), ok("fake-copy --stdin:MiX-12"))
  try Test.assert(rows(done).join(" ").include?("Code copied"), "command succeeded")
  queued = App.update(done, key_char("c"))
  stopped = App.update(queued.model, escape()).model
  try Test.assert(stopped.line.unwrap_or("").include?("stopped waiting"), "local stop only")
  _ = run(queued.cmds[0])
  try Test.error?(calls.recv(0))
  expiring = App.update(done, key_char("c"))
  expired = Protocol.DeviceState(state: Protocol.DEVICE_FAILED, message: "expired")
  _ = App.update(expiring.model, App.Msg.DevicePolled("chatgpt", done.device_serial, ok(expired)))
  _ = run(expiring.cmds[0])
  try Test.error?(calls.recv(0))
  missing = backend.with(display: base.backend.display)
  fallback = try Logins.login_only(seeded.with(backend: missing), some("chatgpt"))
  waiting = App.update(fallback.with(effects: []), run(fallback.effects.last)[0]).model
  unavailable = App.update(waiting, key_char("c"))
  try Test.eq(unavailable.cmds.size, 0)
  try Test.assert(rows(unavailable.model).join(" ").include?("Copy unavailable"), "no automatic fallback")
  Test.error?(calls.recv(0))
end

def test_device_copy_feedback_keeps_the_code_visible_at_46_by_7() -> Result[Void]
  device = Protocol.DeviceLogin(user_code: "AbCd-1234", url: "https://auth.example/device", expires_in: 900)
  base = model_of(46, 7).with(
    clipboard: Protocol.ClipboardSetting(provider: "osc52"),
    write: ->(_text: String) { nil },
  )

  shown = App.update(base, App.Msg.DeviceStarted("chatgpt", base.device_serial, ok(device))).model
  for known in [false, true]
    copied = App.update(shown.with(clipboard_known: known), key_char("c")).model
    screen = rows(copied).join(" ")
    for label in [device.user_code, device.url, "c Copy code", "Esc stop waiting"]
      try Test.assert(screen.include?(label), label)
    end

    if known
      try Test.assert(screen.include?("OSC 52") and screen.include?("unconfirmed"), "terminal copy")
    else
      try Test.assert(screen.include?("Copy unavailable"), "manual entry")
    end
  end

  ok()
end

def test_device_copy_preserves_the_draft_and_ignores_late_results() -> Result[Void]
  device = Protocol.DeviceLogin(user_code: "AbCd-1234", url: "https://auth.example/device", expires_in: 900)
  serial = 1
  start = model_of(80, 12).with(device_serial: serial)
  shown = App.update(start, App.Msg.DeviceStarted("chatgpt", serial, ok(device)))
  draft = shown.model.with(
    prompt: "draft",
    clipboard: Protocol.ClipboardSetting(provider: "tmux"),
    run: ->(argv: List[String], input: Bytes) {
      return ok("clipboard") if argv[1] == "display"
      return ok("") if argv == ["tmux", "load-buffer", "-w", "-"] and input == "AbCd-1234".bytes

      error("wrong copy")
    },
  )

  copying = App.update(draft, key_char("c"))
  try Test.eq(copying.cmds.size, 1)
  try Test.eq(App.update(copying.model, key_char("c")).cmds.size, 0)
  waiting = Protocol.DeviceState(state: Protocol.DEVICE_WAITING, message: "")
  polling = App.update(copying.model, App.Msg.DevicePolled("chatgpt", serial, ok(waiting)))
  try Test.eq(polling.cmds.size, 1)
  reply = run(copying.cmds[0])[0]
  copied = App.update(polling.model, reply).model
  try Test.assert(rows(copied).join(" ").include?("tmux buffer set; copy unconfirmed"), "tmux cannot confirm")
  try Test.eq(copied.prompt, "draft")
  broken = copied.with(run: ->(_argv: List[String], _input: Bytes) { error("unavailable") })
  retry = App.update(broken, key_char("c"))
  manual = App.update(retry.model, run(retry.cmds[0])[0]).model
  for height in [5, 6, 12]
    screen = rows(manual.with(height: height)).join(" ")
    for label in [device.user_code, device.url, "Copy failed", "c Copy code", "Esc stop waiting"]
      try Test.assert(screen.include?(label), "#{height} rows: #{label}")
    end
  end

  try Test.assert(rows(manual.with(height: 4)).join(" ").include?("Resize"), "not enough room for login")
  try Test.eq(manual.entries, shown.model.entries)
  expired = Protocol.DeviceState(state: Protocol.DEVICE_FAILED, message: "#{device.user_code} expired")
  closed = App.update(manual, App.Msg.DevicePolled("chatgpt", serial, ok(expired))).model
  late_copy = App.update(closed, reply).model
  try Test.eq(late_copy.prompt, "draft")
  try Test.eq(App.update(late_copy, key_char("c")).cmds.size, 0)
  for label in [device.user_code, "Copy code", "Code copied"]
    try Test.eq(rows(late_copy).join(" ").include?(label), false)
  end

  next = Session.fresh(closed)
  restarted = next.with(device_serial: next.device_serial + 1)
  reopened = App.update(restarted, App.Msg.DeviceStarted("chatgpt", restarted.device_serial, ok(device))).model
  stale = App.update(reopened, reply).model
  Test.eq(rows(stale).join(" ").include?("tmux buffer set"), false)
end

def test_child_tool_calls_are_dropped_from_the_main_transcript() -> Result[Void]
  model = model_of(60, 10).with(id: "s1", generation: 1, turn: true)
  parent_start = Protocol.ToolStarted(call_id: "c0", name: "agent", summary: "run task")
  child_start = Protocol.ToolStarted(call_id: "c1", name: "bash", summary: "ls", session: some("s2"))
  child_done = Protocol.ToolFinished(
    call_id: "c1",
    ok: true,
    summary: "ok",
    duration_ms: 4,
    output: some("file.txt"),
    session: some("s2"),
  )

  parent_done = Protocol.ToolFinished(call_id: "c0", ok: true, summary: "done", duration_ms: 9)
  items = [
    Client.Item.Event(some(1), Protocol.Event.ToolStarted(parent_start)),
    Client.Item.Event(some(2), Protocol.Event.ToolStarted(child_start)),
    Client.Item.Event(some(3), Protocol.Event.ToolFinished(child_done)),
    Client.Item.Event(some(4), Protocol.Event.ToolFinished(parent_done)),
  ]

  step = App.update(model, App.Msg.Stream(1, items))
  try Test.eq(step.model.entries.map { |e| e.call_id }, ["c0"])
  Test.assert(not rows(step.model).any? { |row| row.include?("child s2") }, "no child row in transcript")
end

def test_child_approval_request_still_adds_a_labelled_prompt() -> Result[Void]
  model = model_of(80, 12).with(id: "s1", generation: 1, turn: true)
  req = Protocol.ApprovalRequested(
    approval_id: "a1",
    call_id: "c1",
    tool: "bash",
    preview: "rm -rf /tmp/x",
    detail: "rm -rf /tmp/x",
    session: some("s2"),
  )

  asked = App.update(
    model,
    App.Msg.Stream(1, [Client.Item.Event(some(1), Protocol.Event.ApprovalRequested(req))]),
  ).model

  try Test.eq(asked.approvals.pending.size, 1)
  Test.assert(
    rows(asked).any? { |row| row.include?("child s2") and row.include?("rm -rf /tmp/x") },
    "child approval is shown: #{rows(asked)}",
  )
end

def test_running_subagents_line_shows_while_running_and_hides_when_idle() -> Result[Void]
  c1 = Protocol.AgentSummary(
    id: "s2",
    state: "running",
    provider: "anthropic",
    model: "claude",
    profile: "coder",
    cwd: ".",
    retained: false,
  )

  c2 = Protocol.AgentSummary(
    id: "s3",
    state: "running",
    provider: "anthropic",
    model: "claude",
    profile: "reviewer",
    cwd: ".",
    retained: true,
  )

  idle_c1 = c1.with(state: "idle")
  model = model_of(80, 10).with(id: "s1")
  try Test.assert(not rows(model).any? { |row| row.include?("subagent") }, "no running line when 0 children run")

  one = App.update(model, App.Msg.AgentsRead(0, ok(Protocol.AgentList(agents: [c1, idle_c1.with(id: "s9")])))).model
  try Test.assert(rows(one).include?("◉ 1 subagent · s2 coder (claude)"), "one running line: #{rows(one)}")

  two = App.update(one, App.Msg.AgentsRead(0, ok(Protocol.AgentList(agents: [c1, c2])))).model
  try Test.assert(
    rows(two).include?("◉ 2 subagents · s2 coder (claude) · s3 reviewer (claude)"),
    "two running line: #{rows(two)}",
  )

  job = Protocol.JobSummary(id: "j1", command: "make\rtest", state: "running", status: "")
  listed = Protocol.JobList(jobs: [job, job.with(id: "j2", state: "exited")], total: 2)
  both = two.with(width: 44, screen_width: 44, jobs: State.Jobs(list: some(listed)))
  try Test.eq(rows(both).drop(3).take(2), ["◉ 1 job · j1 make test", "◉ 2 subagents · s2 coder (claude) · +1 more"])

  # StatusTick polls list_agents while running children exist; when none run, the line disappears.
  idle_backend = two.backend.with(list_agents: ->(_id) { ok(Protocol.AgentList(agents: [idle_c1])) })
  ticked = App.update(two.with(backend: idle_backend), App.Msg.StatusTick)
  try Test.eq(ticked.cmds.size, 1)
  stopped = App.update(ticked.model, run(ticked.cmds[0])[0]).model
  Test.assert(
    not rows(stopped).any? { |row| row.include?("subagent") },
    "running line disappears when none run: #{rows(stopped)}",
  )
end

def test_each_poll_brings_the_run_time_of_a_subagent() -> Result[Void]
  agent = Protocol.AgentSummary(
    id: "s2",
    state: "running",
    provider: "anthropic",
    model: "claude",
    profile: "coder",
    cwd: ".",
    retained: false,
  )

  list = ->(ms: Int) { ok(Protocol.AgentList(agents: [agent.with(running_ms: some(ms))])) }
  model = App.update(model_of(80, 10).with(id: "s1"), App.Msg.AgentsRead(0, list.call(59_999))).model
  try Test.assert(rows(model).include?("◉ 1 subagent · s2 coder <1m (claude)"), "#{rows(model)}")

  shown_at = {185_000: "3m", 3_900_000: "1h 5m"}
  for ms in shown_at.keys
    backend = model.backend.with(list_agents: ->(_id) { list.call(ms) })
    ticked = App.update(model.with(backend: backend), App.Msg.StatusTick)
    model = App.update(ticked.model, run(ticked.cmds[0])[0]).model
    try Test.assert(rows(model).include?("◉ 1 subagent · s2 coder #{shown_at[ms]} (claude)"), "#{rows(model)}")
  end

  ok()
end

def test_agents_modal_lists_opens_transcript_and_stops_with_confirmation() -> Result[Void]
  c1 = Protocol.AgentSummary(
    id: "s2",
    state: "running",
    provider: "anthropic",
    model: "claude",
    profile: "coder",
    cwd: ".",
    retained: false,
    worktree: some("feat-a"),
    running_ms: some(185_000),
  )

  c2 = Protocol.AgentSummary(
    id: "s3",
    state: "idle",
    provider: "openai",
    model: "gpt-5",
    profile: "tester",
    cwd: "/other",
    retained: true,
  )

  child_session = Protocol.Session(
    id: "s2",
    cwd: ".",
    model: "claude",
    last_event_id: 2,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [
      Protocol.Message(role: Protocol.Role.User, text: "check tests"),
      Protocol.Message(role: Protocol.Role.Assistant, text: "all green"),
    ],
  )

  calls: Channel[String] = Channel.new(10)
  after_stop: Channel[Bool] = Channel.new(1)
  backend = Client.unreachable_backend().with(
    list_agents: ->(id: String) {
      _ = calls.send("list:#{id}", 0)
      agents = [c1, c2]
      if after_stop.recv(0).ok?
        agents = [c1.with(state: "idle"), c2]
      end

      ok(Protocol.AgentList(agents: agents))
    },
    session: ->(id: String) {
      _ = calls.send("session:#{id}", 0)
      ok(child_session)
    },
    stop_agent: ->(id: String, child: String) {
      _ = calls.send("stop:#{id}:#{child}", 0)
      _ = after_stop.send(true, 0)
      ok(true)
    },
  )

  model = model_of(95, 16).with(id: "s1", cwd: ".", backend: backend, prompt: "/agents", cursor: 7)
  opened = App.update(model, enter())
  try Test.eq(opened.model.agents_panel.some?, true)
  try Test.eq(opened.cmds.size, 1)
  loaded = App.update(opened.model, run(opened.cmds[0])[0]).model
  screen = rows(loaded).join("\n")
  try Test.assert(
    screen.include?("s2 · running 3m · anthropic/claude · coder · worktree (feat-a) · (ephemeral)"),
    screen,
  )

  try Test.assert(screen.include?("s3 · idle · openai/gpt-5 · tester · /other · (retained)"), screen)

  # Enter opens the selected child's read-only transcript; Esc returns to the roster.
  viewing = App.update(loaded, enter())
  try Test.eq(viewing.cmds.size, 1)
  shown = App.update(viewing.model, run(viewing.cmds[0])[0]).model
  transcript_screen = rows(shown).join("\n")
  try Test.assert(transcript_screen.include?("Subagent s2 · running · worktree (feat-a)"), transcript_screen)
  try Test.assert(transcript_screen.include?("check tests"), transcript_screen)
  try Test.assert(transcript_screen.include?("all green"), transcript_screen)
  back = App.update(shown, escape()).model
  try Test.eq(back.agents_panel.map { |p| p.view }, some(""))

  # `s` on a running child asks for confirmation; `n` cancels, then `s` + `y` stops and refreshes.
  asked = App.update(back, key_char("s")).model
  try Test.eq(asked.agents_panel.map { |p| p.confirming_stop }, some(some("s2")))
  cancelled = App.update(asked, key_char("n")).model
  try Test.eq(cancelled.agents_panel.map { |p| p.confirming_stop }, some(none))
  asked_again = App.update(cancelled, key_char("s")).model
  confirmed = App.update(asked_again, key_char("y"))
  try Test.eq(confirmed.cmds.size, 1)
  stopped = App.update(confirmed.model, run(confirmed.cmds[0])[0])
  try Test.eq(stopped.cmds.size, 1)
  refreshed = App.update(stopped.model, run(stopped.cmds[0])[0]).model
  seen: List[String] = []
  while true
    case calls.recv(0)
      ok(item) -> seen = seen.push(item)
      error(_) -> break
    end
  end

  try Test.eq(seen, ["list:s1", "session:s2", "stop:s1:s2", "list:s1"])
  try Test.assert(rows(refreshed).join("\n").include?("s2 · idle"), "roster refreshed after stop")

  closed = App.update(refreshed, escape()).model
  Test.eq([closed.agents_panel.none?, closed.side.none?], [true, true])
end

def test_jobs_panel_reads_and_confirms_a_kill_and_polls_while_closed() -> Result[Void]
  job = Protocol.JobSummary(id: "job-2", command: "build\rnow", state: "running", status: "")
  listed = Protocol.JobList(jobs: [job.with(id: "job-1", state: "lost"), job], total: 2)
  calls: Channel[String] = Channel.new(1)
  app = model_of(90, 14)
  backend = app.backend.with(
    list_jobs: ->(_id) { ok(listed) },
    job_output: ->(id, key) { ok(Protocol.JobText(text: "#{id}:#{key}\n    line\rend")) },
    kill_job: ->(id, key) {
      _ = calls.send("#{id}:#{key}", 0)
      ok(Protocol.JobText(text: "stopping"))
    },
  )

  opened = App.update(app.with(id: "s1", backend: backend, prompt: "/jobs", cursor: 5), enter())
  loaded = App.update(opened.model, run(opened.cmds[0])[0]).model
  narrow = rows(loaded).join(" ")
  try Test.assert(narrow.include?("build now"), narrow)
  wide = App.update(loaded, App.Msg.Key(TUI.Event.Resize(110, 14))).model
  cells = TUI.layout(App.view(wide), wide.screen_width, wide.height)
  right = cells.select { |cell| cell.x > wide.width }.map { |cell| cell.char }.join("")
  try Test.assert(right.include?("job-2 running"), right)
  selected = App.update(loaded, down()).model
  reading = App.update(selected, enter())
  output = run(reading.cmds[0])[0]
  shown = App.update(reading.model, output).model
  try Test.eq(shown.side.unwrap!.lines.first, "s1:job-2")
  drawn = TUI.layout(App.view(shown), shown.width, shown.height)
  line = drawn.select { |cell| cell.y == 2 }.map { |cell| cell.char }.join("")
  try Test.assert(line.start_with?("    line end"), line.inspect)
  back = App.update(shown, escape()).model
  try Test.eq(App.update(back, output).model.side.unwrap!.lines, back.side.unwrap!.lines)
  typing = back
  for char in "sync".split("")
    step = App.update(typing, key_char(char))
    try Test.eq(step.cmds.size, 0)
    typing = step.model
  end

  try Test.eq(typing.prompt, "sync")
  delete = key(TUI.Key.Delete, TUI.Mods())
  asked = App.update(back, delete)
  try Test.assert(rows(asked.model).join(" ").include?("Kill job-2?"), "show the selected job before killing it")
  try Test.eq(asked.cmds.size, 0)
  both = listed.with(jobs: [job.with(id: "job-1"), job])
  short = selected.with(jobs: selected.jobs.with(list: some(both)))
  resized = App.update(short, App.Msg.Key(TUI.Event.Resize(80, 7))).model
  confirm = rows(App.update(resized, delete).model)
  try Test.assert(confirm.any? { |row| row.include?("Kill job-2?") }, "#{confirm}")
  # Ctrl+C quits while the question waits, and any other key leaves it up.
  try Test.eq(App.update(asked.model, ctrl("c")).model.exit, some(0))
  try Test.eq(App.update(asked.model, key_char("x")).model.jobs_panel.unwrap!.confirming, "job-2")
  cancelled = App.update(asked.model, escape()).model
  try Test.eq(cancelled.side.unwrap!.lines, back.side.unwrap!.lines)
  poll = App.update(cancelled, App.Msg.JobsTick)
  confirmed = App.update(App.update(poll.model, delete).model, key_char("y"))
  killed = run(confirmed.cmds[0])[0]
  try Test.eq(try calls.recv(0), "s1:job-2")
  closed = App.update(confirmed.model, escape()).model
  closed_rows = rows(closed)
  try Test.assert(closed_rows.include?("◉ 1 job · job-2 build now"), "#{closed_rows}")
  try Test.assert(not closed_rows.last.include?("1 job"), closed_rows.last)
  other = closed.with(id: "s2", opened: 2, jobs: State.Jobs())
  try Test.eq(App.update(other, killed).cmds.size, 0)
  try Test.eq(App.update(other, run(poll.cmds[0])[0]).model.jobs.list, none)
  refreshed = App.update(closed, killed)
  try Test.eq(refreshed.cmds.size, 1)
  after = App.update(refreshed.model, run(refreshed.cmds[0])[0]).model
  idle = backend.with(list_jobs: ->(_id) { ok(Protocol.JobList(jobs: [], total: 0)) })
  tick = App.update(after.with(backend: idle), App.Msg.JobsTick)
  try Test.eq(App.update(tick.model, App.Msg.JobsTick).cmds.size, 0)
  done = App.update(tick.model, run(tick.cmds[0])[0]).model
  late = App.update(done, run(poll.cmds[0])[0]).model
  finished = rows(late)
  Test.assert(not finished.any? { |row| row.include?("◉ 1 job") }, "#{finished}")
end

# A poll that fails keeps the last list: the activity row stays visible and the panel shows the failure over
# the rows it read last. With no job and no panel the list waits on the status heartbeat instead of a poll of its own.
def test_a_failed_jobs_poll_keeps_the_last_list_and_its_count() -> Result[Void]
  job = Protocol.JobSummary(id: "job-1", command: "make", state: "running", status: "")
  listed = Protocol.JobList(jobs: [job], total: 1)
  app = model_of(90, 14)
  backend = app.backend.with(list_jobs: ->(_id) { ok(listed) })
  opened = App.update(app.with(id: "s1", backend: backend, prompt: "/jobs", cursor: 5), enter())
  loaded = App.update(opened.model, run(opened.cmds[0])[0]).model
  try Test.eq(loaded.jobs.failure, "")
  try Test.eq(ticks(loaded), [JobsPanel.POLL_MS])

  gone = loaded.with(backend: backend.with(list_jobs: ->(_id) { error("connection lost") }))
  tick = App.update(gone, App.Msg.JobsTick)
  try Test.eq(tick.cmds.size, 1)
  failed = App.update(tick.model, run(tick.cmds[0])[0]).model
  shown = rows(failed).join(" ")
  try Test.assert(shown.include?("error: connection lost"), shown)
  try Test.assert(shown.include?("job-1 running"), shown)
  try Test.assert(rows(failed).include?("◉ 1 job · job-1 make"), "#{rows(failed)}")

  healed = App.update(failed.with(backend: backend), App.Msg.JobsTick)
  read = App.update(healed.model, run(healed.cmds[0])[0]).model
  try Test.eq(read.jobs.failure, "")
  try Test.eq(read.jobs.list, some(listed))

  # The panel closed, and nothing left to count: the list is read at the status heartbeat, not every two seconds.
  empty = Protocol.JobList(jobs: [], total: 0)
  closed = App.update(read, escape()).model.with(jobs: State.Jobs(list: some(empty)))
  Test.eq(ticks(closed), [Status.STATUS_MS])
end

# A kill that fails says so, ends the confirmation and reads the list again: the panel is usable at once.
def test_a_failed_jobs_kill_says_so_and_reads_the_list_again() -> Result[Void]
  job = Protocol.JobSummary(id: "job-1", command: "make", state: "running", status: "")
  listed = Protocol.JobList(jobs: [job], total: 1)
  app = model_of(90, 14)
  backend = app.backend.with(list_jobs: ->(_id) { ok(listed) }, kill_job: ->(_id, _job) { error("no such job job-1") })

  opened = App.update(app.with(id: "s1", backend: backend, prompt: "/jobs", cursor: 5), enter())
  loaded = App.update(opened.model, run(opened.cmds[0])[0]).model
  asked = App.update(loaded, key(TUI.Key.Delete, TUI.Mods()))
  try Test.eq(asked.model.jobs_panel.unwrap!.confirming, "job-1")
  confirm = App.update(asked.model, key_char("y"))
  try Test.eq(confirm.model.jobs_panel.unwrap!.confirming, "")
  try Test.eq(confirm.model.jobs.killing, true)
  killed = App.update(confirm.model, run(confirm.cmds[0])[0]).model
  try Test.eq(killed.jobs.killing, false)
  try Test.eq(killed.jobs.reading, true)
  try Test.eq(killed.jobs.failure, "")
  try Test.assert(killed.entries.last.text.include?("error: kill job: no such job job-1"), killed.entries.last.text)
  Test.assert(rows(killed).join(" ").include?("job-1 running"), rows(killed).join(" "))
end

# A job's output opens at its end and follows it; reading it again with Enter keeps the place it was scrolled to.
def test_the_job_output_opens_at_its_end_and_keeps_its_place() -> Result[Void]
  job = Protocol.JobSummary(id: "job-1", command: "make", state: "exited", status: "exit 0")
  listed = Protocol.JobList(jobs: [job], total: 1)
  lines = (0...30).to_a.map { |i| "row #{i}" }
  app = model_of(60, 10)
  backend = app.backend.with(
    list_jobs: ->(_id) { ok(listed) },
    job_output: ->(_id, _key) { ok(Protocol.JobText(text: lines.join("\n"))) },
  )

  opened = App.update(app.with(id: "s1", backend: backend, prompt: "/jobs", cursor: 5), enter())
  loaded = App.update(opened.model, run(opened.cmds[0])[0]).model
  reading = App.update(loaded, enter())
  shown = App.update(reading.model, run(reading.cmds[0])[0]).model
  drawn = rows(shown).join(" ")
  try Test.assert(drawn.include?("row 29"), drawn)
  try Test.assert(not drawn.include?("row 0 "), drawn)

  away = App.update(shown, key(TUI.Key.PageUp, TUI.Mods())).model
  top = away.side.unwrap!.top
  try Test.assert(top > 0, "the page never scrolled the output: #{top}")
  again = App.update(away, enter())
  try Test.eq(again.model.jobs_panel.unwrap!.loading, true)
  try Test.eq(again.cmds.size, 1)
  refreshed = App.update(again.model, run(again.cmds[0])[0]).model
  try Test.eq(refreshed.side.unwrap!.top, top)
  Test.eq(refreshed.side.unwrap!.follow, false)
end

# `/jobs` without a session says so and opens no panel.
def test_the_jobs_command_needs_a_session() -> Result[Void]
  typed = App.update(model_of(90, 14).with(prompt: "/jobs", cursor: 5), enter()).model
  try Test.eq([typed.side.none?, typed.jobs_panel.none?], [true, true])
  Test.assert(typed.entries.last.text.include?("no active session"), typed.entries.last.text)
end

# The periods of the ticks the app asks for, in order.
def ticks(model: App.Model) -> List[Int]
  App.subscriptions(model).flat_map do |sub|
    case sub
      TUI.Sub.Tick(ms, _) -> [ms]
      _ -> []
    end
  end
end

def rows(model: App.Model) -> List[String]
  cells = TUI.layout(App.view(model), model.width, model.height)
  (0...model.height).to_a.map do |y| cells.select { |cell| cell.y == y }.map { |cell| cell.char }.join("").strip end
end

def f2() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.F(2), TUI.Mods()))

def tab() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Tab, TUI.Mods()))

def escape() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Escape, TUI.Mods()))

def backspace() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Backspace, TUI.Mods()))

def down() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Down, TUI.Mods()))

def up() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Up, TUI.Mods()))

def alt_left() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Left, TUI.Mods(alt: true)))

def alt_right() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Right, TUI.Mods(alt: true)))

def ctrl(c: String) -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Ctrl(c), TUI.Mods()))

def key(k: TUI.Key, mods: TUI.Mods) -> App.Msg = App.Msg.Key(TUI.Event.Key(k, mods))

def key_char(c: String) -> App.Msg = App.Msg.Key(TUI.Event.Char(c, TUI.Mods()))

def enter() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Enter, TUI.Mods()))

def alt_enter() -> App.Msg = App.Msg.Key(TUI.Event.Key(TUI.Key.Enter, TUI.Mods(alt: true)))

def branch?(msg: App.Msg) -> Bool
  case msg
    App.Msg.Branch(_, _) -> true
    _ -> false
  end
end

# A stream reader that reads nothing.
def idle() -> Task[Void]
  Task.spawn(
    -> {
    },
  )
end

def run(cmd: TUI.Cmd[App.Msg]) -> List[App.Msg]
  case cmd
    TUI.Cmd.Run(work) -> [work.call()]
    TUI.Cmd.Suspend(work) -> [work.call()]
    _ -> []
  end
end

def texts(outbox: List[State.Outgoing]) -> List[String] = outbox.map { |outgoing| outgoing.text }

def sent_text(msg: App.Msg) -> String
  case msg
    App.Msg.Sent(_, outgoing, _) -> outgoing.text
    _ -> ""
  end
end

def quit?(cmd: TUI.Cmd[App.Msg]) -> Bool
  case cmd
    TUI.Cmd.Quit -> true
    _ -> false
  end
end

def moved?(msg: App.Msg) -> Bool
  case msg
    App.Msg.Moved(_) -> true
    _ -> false
  end
end
