import HTTP from "std/http"
import Protocol from "pkg/protocol/protocol"
import Exchange from "../src/providers/exchange"
import Translate from "../src/http/opencode_sessions"
import H from "support/harness"

ROUND = ["reasoning:Let me think.", "text:I will run a tool. "]

def good() -> List[HTTP.Header] = [HTTP.Header(name: "Authorization", value: "Basic b3BlbmNvZGU6c2VjcmV0")]

def compat(h: H.Harness, path: String) -> Result[HTTP.Response]
  Exchange.whole("GET", "#{h.compat_url}#{path}", "".bytes, good(), HTTP.ClientOptions(timeout_ms: 10000))
end

def body_of(response: HTTP.Response) -> Result[String] = String.from_bytes(response.body)

def oc_session(id: String) -> String = "ses_#{id}"

def field(json: JSON.Value, key: String) -> JSON.Value = JSON.get(json, key).unwrap_or(JSON.object({}))

def text_of(json: JSON.Value, key: String) -> String = JSON.string(field(json, key)).unwrap_or("")

def object_keys(json: JSON.Value) -> List[String]
  case JSON.node(json)
    JSON.Node.Object(map) -> map.keys.sort
    _ -> []
  end
end

def array_items(json: JSON.Value) -> List[JSON.Value]
  case JSON.node(json)
    JSON.Node.Array(items) -> items
    _ -> []
  end
end

# The body of the recorded response with `label`, from the OpenCode 2.5.1 recording `file`.
def recorded(file: String, label: String) -> Result[JSON.Value]
  timeline = field(try JSON.parse(try File.read_text("tests/fixtures/opencode/#{file}")), "timeline")
  answers = array_items(timeline).select { |item|
    text_of(item, "kind") == "response" and text_of(item, "label") == label
  }

  try Test.assert(answers.size == 1, "no recorded response #{label} in #{file}")
  ok(field(answers[0], "body"))
end

def of_type(items: List[JSON.Value], kind: String) -> List[JSON.Value]
  items.select { |item| text_of(item, "type") == kind }
end

# Every key we write is a key the real server wrote, and each of `needed` is written.
def keys_within(ours: JSON.Value, real: JSON.Value, needed: List[String]) -> Result[Void]
  have = object_keys(ours)
  extra = have.select { |key| not object_keys(real).include?(key) }
  try Test.assert(extra.empty?, "keys the recording lacks: #{extra}, ours: #{JSON.encode(ours)}")
  missing = needed.select { |key| not have.include?(key) }
  Test.assert(missing.empty?, "keys missing: #{missing}, ours: #{JSON.encode(ours)}")
end

def tool_of(message: JSON.Value) -> JSON.Value
  array_items(field(message, "content")).select { |part| text_of(part, "type") == "tool" }[0]
end

def read_all(h: H.Harness, id: String) -> Result[List[JSON.Value]]
  body = try body_of(try compat(h, "/api/session/#{oc_session(id)}/message?order=asc"))
  ok(array_items(field(try JSON.parse(body), "data")))
end

# A finished tool turn reads as the recorded one: the user message, the assistant message with the call under
# the id of the call and the tool's name for the app, and the idle row that closes the turn. A message is read
# by id, an unknown id is MessageNotFoundError, and the inbox is empty.
def test_a_tool_turn_reads_as_the_recorded_messages() -> Result[Void]
  real = array_items(field(try recorded("message.tool.json", "messages"), "data"))
  H.using(H.Setup(replies: ["bash_echo.sse", "text.sse"], compat_password: "secret")) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello with echo.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(sub)).approval_id, Protocol.Decision.Allow)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)

    messages = try read_all(h, id)
    try Test.eq(messages.map { |message| text_of(message, "type") }, ["user", "assistant", "idle"])
    try Test.eq(messages.select { |message| JSON.get(message, "sessionID").ok? }.size, 0)
    try keys_within(messages[0], of_type(real, "user")[0], ["id", "time", "text", "type"])
    try Test.eq(object_keys(messages[2]), object_keys(of_type(real, "idle")[0]))
    try Test.eq(text_of(messages[2], "outcome"), "succeeded")

    needed = ["id", "time", "type", "agent", "model", "content", "finish"]
    try keys_within(messages[1], of_type(real, "assistant")[0], needed)
    try keys_within(field(messages[1], "time"), field(of_type(real, "assistant")[0], "time"), ["created", "completed"])
    try Test.eq(text_of(messages[1], "finish"), "stop")
    parts = array_items(field(messages[1], "content"))
    try Test.eq(parts.map { |part| text_of(part, "type") }, ["tool", "text"])
    try keys_within(parts[1], array_items(field(of_type(real, "assistant")[0], "content"))[1], ["type", "text"])

    real_tool = tool_of(of_type(real, "assistant")[0])
    tool = tool_of(messages[1])
    try keys_within(tool, real_tool, ["type", "id", "name", "state", "time"])
    try Test.eq(text_of(tool, "id"), "call_echo")
    try Test.eq(text_of(tool, "name"), "shell")
    state = field(tool, "state")
    try keys_within(state, field(real_tool, "state"), ["status", "input", "content"])
    try Test.eq(text_of(state, "status"), "completed")
    try Test.eq(text_of(field(state, "input"), "command"), "echo other | tee other.txt")

    one = try JSON.parse(
      try body_of(try compat(h, "/api/session/#{oc_session(id)}/message/#{text_of(messages[1], "id")}")),
    )

    try Test.eq(JSON.encode(field(one, "data")), JSON.encode(messages[1]))
    idle = try JSON.parse(
      try body_of(try compat(h, "/api/session/#{oc_session(id)}/message/#{text_of(messages[2], "id")}")),
    )

    try Test.eq(JSON.encode(field(idle, "data")), JSON.encode(messages[2]))
    only_idle = try body_of(try compat(h, "/api/session/#{oc_session(id)}/message?type=idle"))
    try Test.eq(
      array_items(field(try JSON.parse(only_idle), "data")).map { |each| JSON.encode(each) },
      [JSON.encode(messages[2])],
    )

    missing = try compat(h, "/api/session/#{oc_session(id)}/message/msg_nope")
    try Test.eq(missing.status, 404)
    real_missing = try recorded("message.not_found.json", "fork_bad_before")
    answer = try JSON.parse(try body_of(missing))
    try Test.eq(object_keys(answer), object_keys(real_missing))
    try Test.eq(text_of(answer, "_tag"), "MessageNotFoundError")
    try Test.eq(text_of(answer, "messageID"), "msg_nope")
    try Test.eq(text_of(answer, "sessionID"), oc_session(id))
    try Test.eq((try compat(h, "/api/session/ses_nope/message/msg_nope")).status, 404)

    inbox = try body_of(try compat(h, "/api/session/#{oc_session(id)}/inbox"))
    try Test.eq(inbox, JSON.encode(try recorded("inbox.json", "inbox_list_end")))
    Test.eq((try compat(h, "/api/session/ses_nope/inbox")).status, 404)
  end
end

# A tool that fails reads with the type of the recorded error and its message, and its input where Finn knows it.
def test_a_failed_tool_reads_as_the_recorded_error() -> Result[Void]
  real = array_items(field(try recorded("message.interrupt.json", "messages_after_interrupt_tool"), "data"))
  real_state = field(tool_of(of_type(real, "assistant")[1]), "state")
  H.using(H.Setup(replies: ["read_file.sse", "text.sse"], compat_password: "secret")) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Read it.")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)

    state = field(tool_of((try read_all(h, id))[1]), "state")
    try keys_within(state, real_state, ["status", "input", "error"])
    try Test.eq(text_of(state, "status"), "error")
    try Test.eq(text_of(field(state, "error"), "type"), text_of(field(real_state, "error"), "type"))
    try Test.eq(text_of(field(state, "error"), "type"), "tool.execution")
    try Test.assert(not text_of(field(state, "error"), "message").empty?, "the error message: #{JSON.encode(state)}")
    Test.assert(not text_of(field(state, "input"), "path").empty?, "the input: #{JSON.encode(state)}")
  end
end

# A stopped turn reads as the recorded interrupt: the step errors as aborted, the idle row is interrupted, and
# so is the outcome of the session.
def test_a_stopped_turn_reads_as_the_recorded_interrupt() -> Result[Void]
  real = array_items(field(try recorded("message.interrupt.json", "messages_after_interrupt_tool"), "data"))
  real_assistant = of_type(real, "assistant")[0]
  H.using(H.Setup(replies: ["write_file.sse"], compat_password: "secret")) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    try Test.eq((try H.post(h, Protocol.stop_path(id), "")).status, 200)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)

    messages = try read_all(h, id)
    try Test.eq(messages.map { |message| text_of(message, "type") }, ["user", "assistant", "idle"])
    try keys_within(messages[1], real_assistant, ["id", "time", "type", "content", "finish", "error"])
    try Test.eq(text_of(messages[1], "finish"), text_of(real_assistant, "finish"))
    try Test.eq(JSON.encode(field(messages[1], "error")), JSON.encode(field(real_assistant, "error")))
    try Test.eq(text_of(messages[2], "outcome"), "interrupted")
    stopped_call = field(tool_of(messages[1]), "state")
    try Test.eq(text_of(stopped_call, "status"), "error")
    try keys_within(stopped_call, field(tool_of(of_type(real, "assistant")[1]), "state"), ["status", "input", "error"])
    session = field(try JSON.parse(try body_of(try compat(h, "/api/session/#{oc_session(id)}"))), "data")
    real_session = field(try recorded("message.interrupt.json", "session_get"), "data")
    try Test.eq(text_of(session, "outcome"), text_of(real_session, "outcome"))
    Test.assert(
      not object_keys(session).include?("time") or not object_keys(field(session, "time")).include?("idle"),
      "idle time is not known",
    )
  end
end

def parts_as_text(message: JSON.Value) -> List[String]
  array_items(field(message, "content")).map { |part| "#{text_of(part, "type")}:#{part_text(part)}" }
end

def part_text(part: JSON.Value) -> String
  case text_of(part, "type")
    "tool" -> text_of(part, "id")
    _ -> text_of(part, "text")
  end
end

# What a round said before its call is read before the call, as it was said, and not after it with the answer: the
# reasoning, the text before the call, the call, the text after it.
def test_the_text_before_a_call_is_read_before_it() -> Result[Void]
  setup = H.Setup(replies: ["live_tool.sse", "live_done.sse"], compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    _ = try H.send(h, id, "Run it.")
    _ = try H.idle(h, id)
    messages = try read_all(h, id)
    try Test.eq(
      parts_as_text(messages[1]),
      ["reasoning:Let me think.", "text:I will run a tool. ", "tool:call_live", "text:The tool finished."],
    )

    Test.eq(text_of(messages[1], "finish"), "stop")
  end
end

# A turn stopped while its call runs reads the same after a restart as before: the text it said before the call stays
# before it with its thinking (the file names the call it led), and the call is an error.
def test_a_stopped_round_reads_the_same_after_a_restart() -> Result[Void]
  setup = H.Setup(replies: ["live_slow_tool.sse"], compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Run it.")
    sub = try H.until(sub, Protocol.EventKind.ToolStarted)
    _ = try H.post(h, Protocol.stop_path(id), "")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    before = try read_all(h, id)
    try Test.eq(parts_as_text(before[1]), ["reasoning:Let me think.", "text:I will run a tool. ", "tool:call_slow"])

    H.restarted(h, setup, "") do |r|
      after = try read_all(r, id)
      try Test.eq(parts_as_text(after[1]), parts_as_text(before[1]))
      Test.eq(text_of(after[1], "finish"), "error")
    end
  end
end

# Providers that send no call id give `call_0` to the first call of every round: the app finds a tool by its id within
# its message, so the second and third get `call_0.1` and `call_0.2`. The text each round said stays before
# its own call, and a round that a stop cut keeps its text and its thinking with its own call and no other, before and
# after a restart (the file names the lines of the cut round, not a call id).
def test_repeated_call_ids_keep_each_rounds_text_with_its_call() -> Result[Void]
  replies = ["live_tool_0.sse", "live_tool_0.sse", "live_slow_tool_0.sse"]
  setup = H.Setup(replies: replies, compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Run it.")
    sub = try H.until(sub, Protocol.EventKind.ToolFinished)
    sub = try H.until(sub, Protocol.EventKind.ToolFinished)
    sub = try H.until(sub, Protocol.EventKind.ToolStarted)
    _ = try H.post(h, Protocol.stop_path(id), "")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    before = try read_all(h, id)
    wanted = ROUND + ["tool:call_0"] + ROUND + ["tool:call_0.1"] + ROUND + ["tool:call_0.2"]
    try Test.eq(parts_as_text(before[1]), wanted)
    H.restarted(h, setup, "") do |r|
      after = try read_all(r, id)
      try Test.eq(parts_as_text(after[1]), wanted)
      Test.eq(text_of(after[1], "finish"), "error")
    end
  end
end

# The turn's answer is its rounds' texts joined by a blank line: the history holds the leads of the calls and the
# answer, and `without_leads` takes the leads off that join, so a change to either side fails here.
def test_the_answer_joins_the_leads_as_without_leads_takes_them_off() -> Result[Void]
  setup = H.Setup(replies: ["live_tool_0.sse", "live_done.sse"], compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    _ = try H.send(h, id, "Run it.")
    history = (try H.idle(h, id)).history
    leads = history.select { |m| m.tool.some? }.map { |m| m.lead.unwrap_or("") }
    answer = history.select { |m| m.tool.none? and m.role == Protocol.Role.Assistant and not m.thinking }
    try Test.eq(leads, ["I will run a tool. "])
    try Test.eq(answer.map { |m| m.text }, ["I will run a tool. \n\nThe tool finished."])
    Test.eq(Translate.without_leads(answer[0].text, leads), some("The tool finished."))
  end
end

# A round that starts a subagent reads in order: the child's lines come after the call in the parent's lines, with ids
# that may equal the parent's, and they do not take the thinking or the text of the round. The parent's second call of
# the round waits for its approval until the child has started its own, so the child's lines are inside the round when
# it is committed.
def test_a_round_that_starts_a_subagent_reads_in_order() -> Result[Void]
  replies = ["live_agent_bash.sse", "read_file_0.sse", "live_done.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, compat_password: "secret", max_rounds: some(2))
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Ask a helper.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    while not child_started?(sub)
      sub = try H.until(sub, Protocol.EventKind.ToolStarted)
    end

    _ = try H.approve(h, id, (try H.approval(sub)).approval_id, Protocol.Decision.Allow)
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    wanted = ROUND + ["tool:call_0", "tool:call_1"]
    try Test.eq(parts_as_text((try read_all(h, id))[1]).take(4), wanted)
    H.restarted(h, setup, "") do |r| Test.eq(parts_as_text((try read_all(r, id))[1]).take(4), wanted) end
  end
end

def child_started?(sub: H.Sub) -> Bool
  sub.seen.any? { |seen|
    case seen.event
      Protocol.Event.ToolStarted(started) -> started.session.some?
      _ -> false
    end
  }
end

# The same round stopped when the child's lines are inside it reads in the same order, also after a restart: the
# round that a stop cut is the last lines of the turn, the child's included.
def test_a_round_stopped_while_its_subagent_runs_reads_in_order() -> Result[Void]
  replies = ["live_agent_bash.sse", "read_file_0.sse", "live_done.sse"]
  setup = H.Setup(replies: replies, compat_password: "secret", max_rounds: some(2))
  H.using(setup) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Ask a helper.")
    sub = try H.until(sub, Protocol.EventKind.ApprovalRequested)
    while not child_started?(sub)
      sub = try H.until(sub, Protocol.EventKind.ToolStarted)
    end

    _ = try H.post(h, Protocol.stop_path(id), "")
    _ = try H.until(sub, Protocol.EventKind.TurnFinished)
    wanted = ROUND + ["tool:call_0", "tool:call_1"]
    try Test.eq(parts_as_text((try read_all(h, id))[1]), wanted)
    H.restarted(h, setup, "") do |r| Test.eq(parts_as_text((try read_all(r, id))[1]), wanted) end
  end
end

# A round whose text is only blank (a new line before a call) has no lead, and the answer keeps no blank piece: the
# read has the thinking, the call and the answer.
def test_a_blank_text_before_a_call_is_no_part() -> Result[Void]
  setup = H.Setup(replies: ["live_blank_tool.sse", "live_done.sse"], compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    _ = try H.send(h, id, "Run it.")
    _ = try H.idle(h, id)
    wanted = ["reasoning:Let me think.", "tool:call_0", "text:The tool finished."]
    try Test.eq(parts_as_text((try read_all(h, id))[1]), wanted)
    H.restarted(h, setup, "") do |r| Test.eq(parts_as_text((try read_all(r, id))[1]), wanted) end
  end
end

# A message sent into a running turn: the text of the round before it and its call stay together, the
# message is its own row, and the rounds after it read in order too, as the turn goes on and after a restart.
def test_a_steered_turn_reads_in_order_also_after_a_restart() -> Result[Void]
  replies = ["live_tool.sse@hold", "live_tool.sse", "live_done.sse"]
  setup = H.Setup(replies: replies, compat_password: "secret", approvals: false)
  H.using(setup) do |h|
    id = try H.new_session(h)
    _ = try H.send(h, id, "Run it.")
    _ = try H.send(h, id, "And again.")
    H.release(h)
    _ = try H.idle(h, id)
    first = ROUND + ["tool:call_live"]
    wanted = [["user"], first, ["user"], ROUND + ["tool:call_live", "text:The tool finished."]]
    try Test.eq(try shown_read(h, id), wanted)
    H.restarted(h, setup, "") do |r| Test.eq(try shown_read(r, id), wanted) end
  end
end

# The rows of the read that are not the idle one: a user row as `user`, an assistant row as its parts.
def shown_read(h: H.Harness, id: String) -> Result[List[List[String]]]
  rows = (try read_all(h, id)).select { |message| text_of(message, "type") != "idle" }
  ok(rows.map { |message| shown_row(message) })
end

def shown_row(message: JSON.Value) -> List[String]
  if text_of(message, "type") == "user"
    ["user"]
  else
    parts_as_text(message)
  end
end

# A call that a child session made is shown in the child's session, not in the parent's message: the parent shows only
# the call that started the child. The child's lines are not parts, and they decide neither the finish of the message
# nor whether there is one.
def test_a_childs_calls_are_not_parts_of_the_parents_message() -> Result[Void]
  child = Protocol.ToolStarted(call_id: "k1", name: "bash", summary: "ls", session: some("s2"))
  inside = Protocol.Message(role: Protocol.Role.Assistant, text: "", tool: some(child))
  user = Protocol.Message(role: Protocol.Role.User, text: "Go.")
  answer = Protocol.Message(role: Protocol.Role.Assistant, text: "Done.")
  rows = [
    [user, called("agent", "explore"), inside],
    [user, called("agent", "explore"), inside, answer, inside],
    [user, inside],
  ]

  seen: List[List[String]] = []
  for history in rows
    kinds: List[String] = []
    for group in Translate.groups_of(history, 0, false)
      message = try JSON.parse(Translate.encode_group(group, "s1", "build", none, "", 5).text)
      kinds = kinds.push("#{text_of(message, "type")} #{text_of(message, "finish")} #{parts_as_text(message).size}")
    end

    seen = seen.push(kinds)
  end

  try Test.eq(
    seen,
    [["user  0", "assistant tool-calls 1", "idle  0"], ["user  0", "assistant stop 2", "idle  0"], ["user  0"]],
  )

  # a message saved before ids is named after its first line, a child's late line included, as it was
  late = Translate.groups_of([user, inside, called("agent", "explore")], 0, false)
  Test.eq(late.map { |group| group.first_index }, [0, 1, 1])
end

def called(name: String, summary: String) -> Protocol.Message
  started = Protocol.ToolStarted(call_id: "c_#{name}", name: name, summary: summary)
  Protocol.Message(role: Protocol.Role.Assistant, text: "", tool: some(started))
end

# The translation alone: a turn still running has no idle row and no `completed`; a name or input is never made up.
def test_a_running_turn_and_the_tool_names() -> Result[Void]
  history = [
    Protocol.Message(role: Protocol.Role.User, text: "Go."),
    called("bash", "ls -la"),
    called("bash", "printf 'a\tb'"),
    called("read_file", "src/a.agc"),
    called("web_fetch", "https://example.com/\tPOST abc"),
    called("grep", "grep"),
    called("job", "list"),
  ]

  encoded = Translate.groups_of(history, 0, true).map { |group|
    Translate.encode_group(group, "s1", "build", none, "", 5).text
  }

  try Test.eq(encoded.size, 2)
  message = try JSON.parse(encoded[1])
  try Test.eq(object_keys(field(message, "time")), ["created"])
  try Test.eq(object_keys(message).include?("finish"), false)
  parts = array_items(field(message, "content"))
  try Test.eq(parts.map { |part| text_of(part, "name") }, ["shell", "shell", "read", "webfetch", "grep", "job"])
  inputs = parts.map { |part| JSON.encode(field(field(part, "state"), "input")) }
  try Test.eq(
    inputs,
    ["{\"command\":\"ls -la\"}", "{\"command\":\"printf 'a\\tb'\"}", "{\"path\":\"src/a.agc\"}", "{}", "{}", "{}"],
  )

  try Test.eq(
    parts.map { |part| text_of(field(part, "state"), "status") },
    ["running", "running", "running", "running", "running", "running"],
  )

  settled = Translate.groups_of(history, 0, false).map { |group|
    Translate.encode_group(group, "s1", "build", none, "", 5).text
  }

  try Test.eq(settled.size, 3)
  closed = try JSON.parse(settled[1])
  try Test.eq(text_of(closed, "finish"), "tool-calls")
  try Test.eq(object_keys(field(closed, "time")), ["completed", "created"])
  Test.eq(text_of(try JSON.parse(settled[2]), "outcome"), "succeeded")
end
