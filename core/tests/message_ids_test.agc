import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Translate from "../src/http/opencode_sessions"
import Config from "../src/config/config"
import Sessions from "../src/session/session"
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
    try Test.eq(again, queued)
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

# Messages that wait for the next turn start it together, and each keeps the id its sender was given: the display
# has one
# item each, a repeat of any of them starts nothing, also after a restart, and the app reads them in order.
def test_messages_that_start_a_turn_together_keep_their_ids() -> Result[Void]
  setup = H.Setup(
    replies: ["write_file.sse@hold", "text.sse", "text.sse"],
    approvals: false,
    max_rounds: some(1),
    compat_password: "secret",
  )

  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send_as(h, id, "Write hello.txt.", "msg_a")
    _ = try H.send_as(h, id, "Then say hi.", "msg_b")
    _ = try H.send_as(h, id, "And bye.", "msg_c")
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    sub = try H.until(sub.with(seen: []), Protocol.EventKind.TurnFinished)
    H.close(sub)
    shown = (try H.session(h, id)).history
    try Test.eq(
      shown.select { |m| m.role == Protocol.Role.User }.map { |m| m.id },
      [some("msg_a"), some("msg_b"), some("msg_c")],
    )

    try Test.eq(shown.select { |m| m.queued }.map { |m| m.text }, ["And bye."])
    expected = [
      "user msg_a",
      "assistant msg_a.a",
      "idle msg_a.idle",
      "user msg_b",
      "user msg_c",
      "assistant msg_c.a",
      "idle msg_c.idle",
    ]

    try Test.eq(try read_ids(h, id), expected)
    for again in ["msg_b", "msg_c"]
      accepted = try Protocol.decode_message_accepted((try H.send_as(h, id, "Other.", again)).text)
      try Test.eq(accepted.id, some(again))
    end

    try Test.eq((try H.session(h, id)).history.size, shown.size)
    try Test.eq((try H.session(h, id)).turn_id, none)
    older = try Protocol.decode_message_accepted((try H.send_as(h, id, "Other.", "msg_a")).text)
    try Test.eq(older.turn_id, "")
    H.restarted(h, setup, "") do |r|
      try Test.eq(try read_ids(r, id), expected)
      _ = try H.send_as(r, id, "Other.", "msg_b")
      Test.eq((try H.session(r, id)).history.size, shown.size)
    end
  end
end

# A client id names the session file once: a repeat, also at the same time, finds the session and never rewrites its
# file; an id that is no safe file name, or that the compat ids could not tell from another, is refused; one
# that differs
# from another only in case is refused with `409`, also when they are made at the same time, as is a file the registry
# does not know, with no path in the answer.
def test_a_session_id_names_the_file_once() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"])) do |h|
    for bad in ["../x", "a b", "", "con", "Lpt1", "x" * 65, "a.jsonl", "ses_s1-0123abcd", "ses_x_a"]
      refused = try create_as(h, bad)
      try Test.eq(refused.status, 400)
    end

    tasks = (1..8).to_a.map { |n| Task.spawn(-> { create_as(h, variant(n)) }) }

    statuses: List[Int] = []
    ids: List[String] = []
    for task in tasks
      case Task.await(task, 20_000)
        Await.Done(ok(answered)) ->
          statuses = statuses.push(answered.status)
          if answered.status < 300
            ids = ids.push((try Protocol.decode_session_created(answered.text)).id)
          end

        _ -> try Test.assert(false, "a create did not answer")
      end
    end

    names = (try Dir.list(H.sessions(h))).select { |name| name.end_with?(".jsonl") }
    try Test.eq(names.size, 1)
    winner = names[0].slice(0, names[0].length - ".jsonl".length)
    try Test.eq(ids.uniq, [winner])
    try Test.eq(statuses.select { |status| status == 201 }.size, 1)
    try Test.eq(statuses.size, 8)
    try Test.assert(statuses.all? { |status| [200, 201, 409].include?(status) }, statuses.to_s)
    try Test.eq(statuses.select { |status| status == 409 }.size + ids.size, 8)
    other = variant(0)
    if winner == other
      other = variant(1)
    end

    try Test.eq((try create_as(h, other)).status, 409)

    sub = try H.subscribe(h, winner)
    _ = try H.send(h, winner, "Say hello.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    size = (try File.stat("#{H.sessions(h)}/#{winner}.jsonl")).size_bytes
    again = try H.post(h, Protocol.SESSIONS_PATH, "{\"cwd\":\"/tmp\",\"id\":\"#{winner}\"}")
    try Test.eq(again.status, 200)
    try Test.eq((try File.stat("#{H.sessions(h)}/#{winner}.jsonl")).size_bytes, size)
    try Test.eq((try H.session(h, winner)).cwd, h.work)
    planned = try H.post(
      h,
      Protocol.SESSIONS_PATH,
      "{\"cwd\":\"#{h.work}\",\"id\":\"#{winner}\",\"profile\":\"plan\"}",
    )

    try Test.eq(planned.status, 409)
    try File.write_text("#{H.sessions(h)}/stray.jsonl", "")
    stray = try create_as(h, "stray")
    try Test.eq(stray.status, 409)
    try Test.assert(not stray.text.include?(h.base), stray.text)
    Test.assert(try H.new_session(h) != winner, "a made id is another")
  end
end

def variant(n: Int) -> String
  return "ses_AbCd" if n % 2 == 0

  "ses_abcd"
end

def create_as(h: H.Harness, id: String) -> Result[H.Answer]
  H.post(h, Protocol.SESSIONS_PATH, "{\"cwd\":\"#{h.work}\",\"id\":#{JSON.encode(JSON.from(id))}}")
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

    # A change that cannot all be made makes none of it: the profile is refused while the turn runs.
    both = Protocol.UpdateSession(title: some("Another"), profile: some("plan"))
    try Test.eq((try H.update(h, id, both)).status, 409)
    _ = try H.approve(h, id, (try H.approval(sub)).approval_id, Protocol.Decision.Allow)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    try Test.eq((try H.session(h, id)).title, some("Hello files"))
    try Test.eq(try listed_titles(h, id), ["Hello files"])
    fork = try Protocol.decode_branched((try H.post(h, Protocol.fork_path(id), "{}")).text)
    try Test.eq((try H.session(h, fork.id)).title, some("Hello files"))
    try Test.eq((try H.call(h, "DELETE", Protocol.session_path(fork.id), "", H.auth(h))).status, 200)
    sides = (try Dir.list(H.sessions(h))).select { |name| name.start_with?(fork.id) }
    try Test.eq(sides, [])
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

# A title whose side file cannot be written is an error, not a success with a stale list; a load writes the side
# file again from the record, so a crash between the two heals.
def test_the_title_side_file_is_written_again_from_the_record() -> Result[Void]
  port = Store.memory(["/s"])
  file = try Store.create(port, "/s", Store.Header(id: "s1", cwd: "/w", model: "m", created_ms: 1))
  side = "/s/s1.title.json"
  broken = Store.Ref(
    port: port.with(replace: ->(_path: String, _text: String) { error("disk full") }),
    path: file.path,
  )

  try Test.assert(not Store.append_title(broken, "Kept").ok?, "a failed side file is reported")
  try Test.eq((try Store.load(file)).title, some("Kept"))
  try Test.assert((try port.read_text.call(side)).include?("Kept"), "the load wrote the side file")
  try port.replace.call(side, "{\"title\":\"Stale\"}")
  try Test.eq((try Store.listing(file)).named, some("Stale"))
  _ = try Store.load(file)
  try Test.eq((try Store.listing(file)).named, some("Kept"))
  try Store.remove(file)
  Test.assert(not port.read_text.call(side).ok?, "a delete takes the side file")
end

# The archive state reads back as it was written, belongs to the whole file and stays out of a copy; a failed record
# leaves the side file as it was, and a load writes the side file again from the record.
def test_the_archive_state_round_trips_and_is_not_copied() -> Result[Void]
  port = Store.memory(["/s"])
  header = Store.Header(id: "s1", cwd: "/w", model: "m", created_ms: 1)
  file = try Store.create(port, "/s", header)
  side = "/s/s1.archived.json"
  try Test.eq((try Store.load(file)).archived_ms, none)
  try Store.append_archived(file, some(5))
  saved = try Store.load(file)
  try Test.eq([saved.archived_ms, (try Store.listing(file)).archived_ms], [some(5), some(5)])
  try Test.eq(saved.skipped, 0)

  copy = try Store.copy(file, "/s", header.with(id: "s2"), 1)
  try Test.eq([(try Store.load(copy)).archived_ms, (try Store.listing(copy)).archived_ms], [none, none])

  broken = Store.Ref(port: port.with(append: ->(_path: String, _text: String) { error("disk full") }), path: file.path)
  try Test.assert(not Store.append_archived(broken, none).ok?, "a failed record is reported")
  try Test.eq((try Store.listing(file)).archived_ms, some(5))

  try port.replace.call(side, "{}")
  _ = try Store.load(file)
  try Test.eq((try Store.listing(file)).archived_ms, some(5))
  try Store.append_archived(file, none)
  try Test.eq([(try Store.load(file)).archived_ms, (try Store.listing(file)).archived_ms], [none, none])
  try Store.remove(file)
  Test.assert(not port.read_text.call(side).ok?, "a delete takes the side file")
end

# The ids of OpenCode sessions: every session id of the server has one, no two have the same, and each gives back
# its own.
def test_the_compat_session_ids_are_one_to_one() -> Result[Void]
  ids = ["s1-0123abcd", "one", "ses_one", "Ses_One", "ses_s1", "x_one", "s1-0123ABCD", "ses_Ab0", "S12-0123abcd"]
  made = ids.map { |id| Translate.session_id(id) }
  try Test.eq(made.uniq.size, ids.size)
  try Test.eq(made.map { |id| Translate.finn_session_id(id) }, ids)
  try Test.eq(made[0], "ses_s1-0123abcd")
  # An alias that would map to another id finds nothing.
  try Test.eq(
    ["ses_x_ses_a", "ses_x_s1-0123abcd", "one"].map { |alias| Translate.finn_session_id(alias) },
    ["", "", ""],
  )

  try Test.assert(made.all? { |id| id.start_with?("ses_") }, made.to_s)
  Test.assert(ids.all? { |id| Protocol.valid_session_id?(id) or id == "s1-0123abcd" }, "ids")
end

# The registry takes no id of a child session or of a session that differs from one only in case,
# answers `session.exists`
# for a file it does not know with no path, and makes ids that no client has.
def test_the_registry_keeps_its_ids() -> Result[Void]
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
  _ = try Store.create(port, dir, parent.with(id: "child1", parent: some("p1"), retained: true))
  sessions = Sessions.start(options, some(port))
  kinds = [
    Sessions.create(sessions, Protocol.NewSession(cwd: "/", model: none, id: some("child1"))),
    Sessions.create(sessions, Protocol.NewSession(cwd: "/", model: none, id: some("P1"))),
  ].map { |made| made.message }

  Sessions.stop(sessions)
  try Test.eq(kinds, ["session id child1 is in use", "session id P1 is in use"])
  taken = ["s1-aaaaaaaa", "S2-BBBBBBBB"]
  Test.eq(Sessions.unused_id(taken, &made_id), "s3-cccccccc")
end

# The first id it makes is a case variant of a taken one.
def made_id(count: Int) -> String
  return "s2-bbbbbbbb" if count == 2

  "s#{count}-cccccccc"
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
  try Test.eq(groups.map { |g| Translate.id_of(g, "s1") }, ["msg_000000_s1", "msg_000001_s1", "msg_000001_s1.idle"])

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
