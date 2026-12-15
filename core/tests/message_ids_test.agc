import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Translate from "../src/http/opencode_sessions"
import Store from "../src/session/store"
import H from "support/harness"

def compat_get(h: H.Harness, path: String) -> Result[String]
  headers = [HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")]
  got = try Exchange.whole("GET", "#{h.compat_url}#{path}", "".bytes, headers, HTTP.ClientOptions(timeout_ms: 10000))
  String.from_bytes(got.body)
end

def texts_of(json: JSON.Value, key: String) -> List[String]
  case JSON.node(json)
    JSON.Node.Array(items) ->
      items.map { |item| JSON.string(JSON.get(item, key).unwrap_or(JSON.null())).unwrap_or("") }
    _ -> []
  end
end

# What the app reads of a session: the ids and types of its messages, oldest first.
def read_ids(h: H.Harness, id: String) -> Result[List[String]]
  body = try JSON.parse(try compat_get(h, "/api/session/ses_#{id}/message?order=asc"))
  data = JSON.get(body, "data").unwrap_or(JSON.null())
  kinds = texts_of(data, "type")
  ids = texts_of(data, "id")
  ok((0...kinds.size).to_a.map { |at| "#{kinds[at]} #{ids[at]}" })
end

def user_ids(h: H.Harness, id: String) -> Result[List[String]]
  history = (try H.session(h, id)).history
  ok(history.select { |m| m.role == Protocol.Role.User }.map { |m| m.id.unwrap_or("") })
end

# A message id the client picks is the message's, also after a restart; the same id again starts no turn, before
# and after it; the app's ids follow from it.
def test_a_client_message_id_is_kept_and_a_repeat_starts_no_turn() -> Result[Void]
  setup = H.Setup(replies: ["text.sse", "text.sse"], compat_password: "secret")
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    first = try Protocol.decode_message_accepted((try H.send_as(h, id, "Say hello.", "msg_Abc-1")).text)
    try Test.eq(first.id, some("msg_Abc-1"))
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    again = try H.send_as(h, id, "Another text.", "msg_Abc-1")
    try Test.eq(again.status, 202)
    try Test.eq((try Protocol.decode_message_accepted(again.text)).id, some("msg_Abc-1"))
    try Test.eq((try H.session(h, id)).history.size, 2)
    try Test.eq((try H.send_as(h, id, "x", "bad.id")).status, 400)

    minted = try Protocol.decode_message_accepted((try H.send(h, id, "And again.")).text)
    sub = try H.until(sub.with(seen: []), Protocol.EventKind.TurnFinished)
    H.close(sub)
    try Test.assert(minted.id.unwrap_or("").start_with?("msg_"), "a made id: #{minted.id}")
    try Test.assert(minted.id != some("msg_Abc-1"), "a made id is its own")
    ids = [first.id.unwrap_or(""), minted.id.unwrap_or("")]
    try Test.eq(try user_ids(h, id), ids)
    expected = [
      "user msg_Abc-1",
      "assistant msg_Abc-1.a",
      "idle msg_Abc-1.idle",
      "user #{ids[1]}",
      "assistant #{ids[1]}.a",
      "idle #{ids[1]}.idle",
    ]

    try Test.eq(try read_ids(h, id), expected)
    H.restarted(h, setup, "") do |r|
      try Test.eq(try user_ids(r, id), ids)
      try Test.eq(try read_ids(r, id), expected)
      repeat = try Protocol.decode_message_accepted((try H.send_as(r, id, "Again?", ids[1])).text)
      try Test.eq(repeat.id, some(ids[1]))
      Test.eq((try H.session(r, id)).history.size, 4)
    end
  end
end

# A message sent into a running turn keeps the id it came with, is read as a user message, and does not end the
# execution: the app gets one idle row, at the end of the turn.
def test_a_steered_message_has_its_id_and_closes_no_execution() -> Result[Void]
  H.using(H.Setup(replies: ["write_file.sse", "text.sse"], compat_password: "secret")) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send_as(h, id, "Write hello.txt.", "msg_one")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    queued = try Protocol.decode_message_accepted((try H.send_as(h, id, "Also say hi.", "msg_two")).text)
    try Test.eq(queued.id, some("msg_two"))
    try Test.assert(queued.message_id.some?, "queued into the turn")
    again = try Protocol.decode_message_accepted((try H.send_as(h, id, "Also say hi.", "msg_two")).text)
    try Test.eq(again.message_id, none)
    _ = try H.approve(h, id, (try H.approval(sub)).approval_id, Protocol.Decision.Allow)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)

    shown = (try H.session(h, id)).history
    try Test.eq(shown.select { |m| m.queued }.map { |m| m.id }, [some("msg_two")])
    Test.eq(
      try read_ids(h, id),
      ["user msg_one", "assistant msg_one.a", "user msg_two", "assistant msg_two.a", "idle msg_two.idle"],
    )
  end
end

# A client id names the session file once: a repeat, also at the same time, finds the session and never rewrites
# its file; an id that is no safe file name is refused.
def test_a_session_id_names_the_file_once() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"])) do |h|
    for bad in ["../x", "A", "a b", "", "con", "x" * 65, "a.jsonl"]
      refused = try H.post(h, Protocol.SESSIONS_PATH, "{\"cwd\":\"#{h.work}\",\"id\":#{JSON.encode(JSON.from(bad))}}")
      try Test.eq(refused.status, 400)
    end

    tasks = (1..8).to_a.map { |_n| Task.spawn(-> { H.new_session_in(h, h.work, id: some("ses-one")) }) }
    for task in tasks
      case Task.await(task, 20_000)
        Await.Done(ok(created)) -> try Test.eq(created, "ses-one")
        _ -> try Test.assert(false, "a create did not answer")
      end
    end

    names = (try Dir.list(H.sessions(h))).select { |name| name.end_with?(".jsonl") }
    try Test.eq(names, ["ses-one.jsonl"])
    sub = try H.subscribe(h, "ses-one")
    _ = try H.send(h, "ses-one", "Say hello.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    size = (try File.stat("#{H.sessions(h)}/ses-one.jsonl")).size_bytes
    try Test.eq(try H.new_session_in(h, "/tmp", id: some("ses-one")), "ses-one")
    try Test.eq((try File.stat("#{H.sessions(h)}/ses-one.jsonl")).size_bytes, size)
    try Test.eq((try H.session(h, "ses-one")).cwd, h.work)
    H.close(sub)
    Test.assert(try H.new_session(h) != "ses-one", "a made id is another")
  end
end

def listed_titles(h: H.Harness, id: String) -> Result[List[String]]
  listed = try Protocol.decode_session_list((try H.get(h, Protocol.SESSIONS_PATH)).text)
  ok(listed.sessions.select { |s| s.id == id }.map { |s| s.title })
end

# A title set while a turn runs is kept in the file, shown by the lists of `/v1` and of the app instead of the first
# message, also after a restart, and a fork keeps it; a title with a control character or over the limit is refused.
def test_a_rename_is_kept_listed_and_forked() -> Result[Void]
  setup = H.Setup(replies: ["write_file.sse", "text.sse"], compat_password: "secret")
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    renamed = try H.update(h, id, Protocol.UpdateSession(title: some("  Hello files  ")))
    try Test.eq(renamed.status, 200)
    for bad in ["", "two\nlines", "x" * 201]
      change = "{\"title\":#{JSON.encode(JSON.from(bad))}}"
      try Test.eq((try H.call(h, "PATCH", Protocol.session_path(id), change, H.auth(h))).status, 400)
    end

    _ = try H.approve(h, id, (try H.approval(sub)).approval_id, Protocol.Decision.Allow)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    try Test.eq((try H.session(h, id)).title, some("Hello files"))
    try Test.eq(try listed_titles(h, id), ["Hello files"])
    fork = try Protocol.decode_branched((try H.post(h, Protocol.fork_path(id), "{}")).text)
    try Test.eq((try H.session(h, fork.id)).title, some("Hello files"))
    detail = try JSON.parse(try compat_get(h, "/api/session/ses_#{id}"))
    try Test.eq(
      JSON.string(JSON.get(JSON.get(detail, "data").unwrap_or(JSON.null()), "title").unwrap_or(JSON.null())),
      ok("Hello files"),
    )

    H.restarted(h, setup, "") do |r|
      try Test.eq(try listed_titles(r, id), ["Hello files"])
      Test.eq((try H.session(r, id)).title, some("Hello files"))
    end
  end
end

# A file made before ids and titles loads, and reads give its messages ids made from their place; the records of
# ids, queued messages and titles come back as they were written, and a title is the whole file's.
def test_a_file_without_ids_loads_and_the_new_records_round_trip() -> Result[Void]
  port = Store.memory(["/s"])
  header = Store.Header(id: "s1", cwd: "/w", model: "m", created_ms: 1)
  file = try Store.create(port, "/s", header)
  try Store.append_user(file, "Old question.")
  try Store.append_answer(file, "Old answer.")
  old = try Store.load(file)
  try Test.eq(old.shown.map { |m| m.id }, [none, none])
  groups = Translate.groups_of(old.shown, 0)
  try Test.eq(groups.map { |g| Translate.id_of(g, "s1") }, ["msg_s1_000000", "msg_s1_000001", "msg_s1_000001_idle"])

  try Store.append_user(file, "New question.", id: some("msg_new"))
  try Store.append_queued(file, "Steer.", id: some("msg_steer"))
  try Store.append_title(file, "First name")
  try Store.append_title(file, "Second name")
  saved = try Store.load(file)
  try Test.eq(saved.shown.map { |m| m.id }, [none, none, some("msg_new"), some("msg_steer")])
  try Test.eq(saved.shown.map { |m| m.queued }, [false, false, false, true])
  try Test.eq(saved.title, some("Second name"))
  try Test.eq(saved.skipped, 0)
  try Test.eq((try Store.listing(file)).named, some("Second name"))

  copy = try Store.copy(file, "/s", header.with(id: "s2"), 3)
  try Test.eq((try Store.load(copy)).title, some("Second name"))
  Test.eq((try Store.listing(copy)).named, some("Second name"))
end
