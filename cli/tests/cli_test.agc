# The line client as a child process on pipes, against a fake protocol server that streams recorded events.

import Protocol from "pkg/protocol/protocol"
import Args from "../src/args"
import Driver from "support/driver"
import Fake from "support/fake_server"
import Routes from "support/routes"

PLAIN = ["--cwd", "/work"]
PROMPT = Routes.PROMPT
# A gap with nothing on the stream; that no timeout cuts a quiet one is checked in client_test.
QUIET_MS = 1_000

def test_a_turn_streams_text_tools_and_usage() -> Result[Void]
  Driver.within([Routes.created(), Routes.held_events(), Routes.accepting(["turn.sse"])], &a_turn)
end

# A resumed session prints its turns as they were printed live: the tool calls with their ends and how a turn ended
# (the thinking only when it is shown). Leaving it says how to come back.
def test_a_resumed_session_prints_what_its_turns_did() -> Result[Void]
  Driver.within([Routes.session([Fake.Reply(session: "session_worked.json")]), Routes.held_events()]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN + ["--session", "s1"])
    lines = try Driver.read_until(cli, "[turn finished] max_rounds: the turn reached its limit of tool rounds")

    done = try Driver.finish(cli)
    expected = [
      "[session s1]",
      "user: Read missing.txt.",
      "[tool] read_file missing.txt",
      "[tool failed] path does not exist (2 ms)",
      "assistant: Hello!",
      "[turn finished] max_tokens: the reply hit the model's output limit (8192 tokens)",
      "[turn finished] max_rounds: the turn reached its limit of tool rounds",
    ]

    try Test.eq(lines, expected)
    Test.eq(done.lines, ["[to come back: finn chat --session s1]"])
  end
end

# A resumed session prints the children's calls of its history under their labels, apart on overlapping call ids.
def test_a_resumed_session_prints_the_children_calls() -> Result[Void]
  Driver.within([Routes.session([Fake.Reply(session: "session_child.json")]), Routes.held_events()]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN + ["--session", "s1"])
    lines = try Driver.read_until(cli, "assistant: Done.")
    done = try Driver.finish(cli)
    expected = [
      "[session s1]",
      "user: Research this.",
      "[tool] agent 2 tasks",
      "[tool ok] s2 (p/m): done (120 ms)",
      "  [tool] [child s2] bash ls",
      "  [tool ok] [child s2] ok (4 ms)",
      "  [tool] [child s3] read_file notes.txt",
      "  [tool failed] [child s3] denied (0 ms)",
      "assistant: Done.",
    ]

    try Test.eq(lines, expected)
    Test.eq(done.lines, ["[to come back: finn chat --session s1]"])
  end
end

# A turn of subagents labels the children's calls apart on overlapping call ids: a woken start reads as who
# answered, a child's approval names it while the routed id stays its own, a child's usage carries its id, and a
# queued, delivered or parked wake never reads as typed text.
def test_a_turn_of_subagents_labels_children_and_wakes() -> Result[Void]
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.accepting(["child.sse"]),
    Routes.answering("s3:a9", Fake.Reply(push: ["child_rest.sse"])),
  ]

  Driver.within(routes, &subagents)
end

def subagents(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "research this")
  first = try Driver.read_until(cli, PROMPT)
  try Driver.say(cli, "n")
  last = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  answer = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "s3:a9"))
  expected = [
    "[session s1]",
    "[child s2 answered]",
    "[tool] agent 2 tasks",
    "  [tool] [child s2] bash ls",
    "  [tool] [child s3] read_file notes.txt",
    "  [tool ok] [child s2] ok (4 ms)",
    "[approval s3:a9] [child s3] bash: rm -r build",
    PROMPT,
    "[approval s3:a9] deny (client)",
    "  [tool failed] [child s3] denied by the user (0 ms)",
    "[usage] input 100, output (session) 60, cache read 0, cache write 0, context 1285 [child s2]",
    "[tool ok] s2 (p/m): done (120 ms)",
    "[queued child s3 answered]",
    "[delivered child s3 answered]",
    "[parked extension answered]",
    "[turn finished] end_turn",
  ]

  try Test.eq(first + last, expected)
  try Test.eq(Protocol.decode_approve(answer.body), ok(Protocol.Approve(decision: Protocol.Decision.Deny)))
  Test.eq(done.code, 0)
end

# A session whose snapshot is over 1 MiB (here 300 long thinking blocks, not printed) is still resumed.
def test_a_big_session_is_resumed() -> Result[Void]
  thought = (1..300).to_a.map { |_n|
    Protocol.Message(role: Protocol.Role.Assistant, text: "x" * 5000, thinking: true)
  }

  said = thought.push(Protocol.Message(role: Protocol.Role.Assistant, text: "done"))
  big = Protocol.Session(
    id: "s1",
    cwd: "/work",
    model: "m",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: said,
  )

  body = Protocol.encode_session(big)
  Driver.within([Routes.session([Fake.Reply(body: body)]), Routes.held_events()]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN + ["--session", "s1"])
    lines = try Driver.read_until(cli, "assistant: done")
    _ = try Driver.finish(cli)
    Test.eq([(body.bytes.size > 1_048_576).to_s, lines.size.to_s], ["true", "2"])
  end
end

def test_a_new_session_names_its_model_api_and_profile() -> Result[Void]
  Driver.within([Routes.created(), Routes.held_events()]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN + ["--model", "m", "--api", "openai_responses", "--profile", "plan"])
    try Driver.read_until(cli, "[session")
    _ = try Driver.finish(cli)
    create = try Fake.request(rig.fake, "POST", Protocol.SESSIONS_PATH)
    asked = Protocol.NewSession(
      cwd: "/work",
      model: some("m"),
      api: some("openai_responses"),
      profile: some("plan"),
      remember: some(true),
    )

    Test.eq(Protocol.decode_new_session(create.body), ok(asked))
  end
end

def a_turn(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "hello")
  lines = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  create = try Fake.request(rig.fake, "POST", Protocol.SESSIONS_PATH)
  message = try Fake.request(rig.fake, "POST", Protocol.messages_path("s1"))
  events = try Fake.request(rig.fake, "GET", Protocol.events_path("s1"))
  health = try Fake.request(rig.fake, "GET", Protocol.HEALTH_PATH)
  expected = [
    "[session s1]",
    "I'll read the file.",
    "[tool] read_file README.md",
    "[tool ok] read 120 bytes (8 ms)",
    "It says \"agc-agent\".",
    "[usage] input 1200, output (session) 85, cache read 1000, cache write 0, context 1285",
    "[turn finished] end_turn",
  ]

  try Test.eq(lines, expected)
  try Test.eq(done.code, 0)
  try Test.eq(done.lines, ["[to come back: finn chat --session s1]"])
  try Test.eq(
    Protocol.decode_new_session(create.body),
    ok(Protocol.NewSession(cwd: "/work", model: none, remember: some(true))),
  )

  try Test.eq(Protocol.decode_send_message(message.body), ok(Protocol.SendMessage(text: "hello")))
  try Test.eq(Driver.header(events, Protocol.LAST_EVENT_ID_HEADER), ["0"])
  try Test.assert(Driver.authorized?(create) and Driver.authorized?(message), "every request carries the token")
  try Test.assert(Driver.authorized?(events) and Driver.authorized?(health), "every request carries the token")
  Test.eq(Fake.strays(rig.fake), 0)
end

def test_approvals_are_answered_with_y_n_and_a() -> Result[Void]
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.accepting(["approval_1.sse"]),
    Routes.answering("a1", Fake.Reply(push: ["approval_2.sse"])),
    Routes.answering("a2", Fake.Reply(push: ["approval_3.sse"])),
    Routes.answering("a3", Fake.Reply(push: ["approval_4.sse"])),
  ]

  Driver.within(routes, &approvals)
end

def approvals(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "clean up")
  first = try Driver.read_until(cli, PROMPT)
  try Driver.say(cli, "y")
  second = try Driver.read_until(cli, PROMPT)
  try Driver.say(cli, "n")
  third = try Driver.read_until(cli, PROMPT)
  try Driver.say(cli, "a")
  last = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  a1 = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a1"))
  a2 = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a2"))
  a3 = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a3"))
  expected = [
    "[session s1]",
    "I need to run commands.",
    "[tool] bash rm -r build",
    "[approval a1] bash: rm -r build",
    PROMPT,
    "[approval a1] allow (client)",
    "[tool ok] exit 0 (31 ms)",
    "[tool] write_file notes.txt",
    "[approval a2] write_file: notes.txt, 12 bytes",
    "  line one",
    "  line two",
    PROMPT,
    "[approval a2] deny (client)",
    "[tool failed] denied by the user (0 ms)",
    "[tool] bash make test",
    "[approval a3] bash: make test",
    PROMPT,
    "[approval a3] allow_session (client)",
    "[tool ok] exit 0 (950 ms)",
    "All done.",
    "[turn finished] end_turn",
  ]

  try Test.eq(first + second + third + last, expected)
  try Test.eq(done.code, 0)
  try Test.assert(Driver.authorized?(a1) and Driver.authorized?(a2) and Driver.authorized?(a3), "the token")
  try Test.eq(Protocol.decode_approve(a1.body), ok(Protocol.Approve(decision: Protocol.Decision.Allow)))
  try Test.eq(Protocol.decode_approve(a2.body), ok(Protocol.Approve(decision: Protocol.Decision.Deny)))
  Test.eq(Protocol.decode_approve(a3.body), ok(Protocol.Approve(decision: Protocol.Decision.AllowSession)))
end

# Each question is asked in turn, a number names an option, and the answers go together after the last one.
def test_the_questions_of_the_model_are_answered_by_lines() -> Result[Void]
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.accepting(["question.sse"]),
    Routes.answering_question(Fake.Reply(push: ["question_answered.sse"])),
  ]

  Driver.within(routes) do |rig|
    cli = try Driver.start(rig.dir, PLAIN)
    try Driver.say(cli, "set it up")
    first = try Driver.read_until(cli, "answer? a number, or your own text (/stop to stop)")
    try Test.eq(
      first.drop(first.size - 4).take(3),
      ["[question 1/2] Database: Which database?", "  1. Postgres — One server", "  2. SQLite"],
    )

    try Driver.say(cli, "MySQL, please")
    _ = try Driver.read_until(cli, "answer? numbers such as 1,3, or your own text (/stop to stop)")
    try Driver.say(cli, "1, 2")
    _ = try Driver.read_until(cli, "[turn finished]")
    done = try Driver.finish(cli)
    answer = try Fake.request(rig.fake, "POST", Protocol.question_path("s1", "q1"))
    given = Protocol.AnswerQuestion(answers: some([["MySQL, please"], ["Lint", "Tests"]]))
    try Test.eq(Protocol.decode_answer_question(answer.body), ok(given))
    Test.eq(done.code, 0)
  end
end

def test_a_one_shot_run_tells_the_model_that_nobody_can_answer() -> Result[Void]
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.accepting(["question.sse"]),
    Routes.answering_question(Fake.Reply(push: ["question_dismissed.sse"])),
  ]

  Driver.within(routes) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", "set it up"]))
    answer = try Fake.request(rig.fake, "POST", Protocol.question_path("s1", "q1"))
    told = Protocol.AnswerQuestion(
      dismiss: some(true),
      message: some("nobody can answer: go on with your best judgement"),
    )

    try Test.eq(Protocol.decode_answer_question(answer.body), ok(told))
    Test.eq(done.code, 0)
  end
end

# The turn waits with no limit: a run that cannot tell the model ends, and fails.
def test_a_one_shot_run_that_cannot_dismiss_a_question_fails() -> Result[Void]
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.accepting(["question.sse"]),
    Routes.answering_question(Routes.failing()),
  ]

  Driver.within(routes) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", "set it up"]))
    Test.eq(done.code, 1)
  end
end

def test_an_approval_another_client_answered_first_is_not_asked_again() -> Result[Void]
  Driver.within([Routes.created(), Routes.held_events(), Routes.accepting(["approval_1.sse"])], &answered_elsewhere)
end

def answered_elsewhere(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "clean up")
  asked = try Driver.read_until(cli, PROMPT)
  try Fake.push(rig.fake, "approval_elsewhere.sse")
  rest = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  try Test.eq(rest, ["[approval a1] allow (client)", "[tool ok] exit 0 (31 ms)", "[turn finished] end_turn"])
  try Test.assert(asked.size == 5, "the request was asked once")
  try Test.eq(done.code, 0)
  Test.eq(Fake.strays(rig.fake), 0)
end

def test_a_late_answer_is_not_a_failure() -> Result[Void]
  failure = Protocol.Failure(kind: Protocol.KIND_APPROVAL_RESOLVED, message: "the approval is resolved")
  late = Fake.Reply(status: 409, body: Protocol.encode_failure(failure), push: ["approval_elsewhere.sse"])
  routes = [Routes.created(), Routes.held_events(), Routes.accepting(["approval_1.sse"]), Routes.answering("a1", late)]
  Driver.within(routes, &late_answer)
end

def late_answer(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "clean up")
  try Driver.read_until(cli, PROMPT)
  try Driver.say(cli, "y")
  rest = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  answer = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a1"))
  expected = [
    "[approval a1] already answered",
    "[approval a1] allow (client)",
    "[tool ok] exit 0 (31 ms)",
    "[turn finished] end_turn",
  ]

  try Test.eq(rest, expected)
  try Test.eq(Protocol.decode_approve(answer.body), ok(Protocol.Approve(decision: Protocol.Decision.Allow)))
  try Test.eq(done.code, 0)
  Test.eq(done.errors, "")
end

def test_a_failed_answer_keeps_the_question_pending() -> Result[Void]
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.accepting(["approval_1.sse"]),
    Fake.Route(
      method: "POST",
      path: Protocol.approval_path("s1", "a1"),
      replies: [Routes.failing(), Fake.Reply(push: ["approval_elsewhere.sse"])],
    ),
  ]

  Driver.within(routes, &failed_answer)
end

def failed_answer(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "clean up")
  try Driver.read_until(cli, PROMPT)
  try Driver.say(cli, "y")
  failed = try Driver.read_until(cli, "[error]")
  try Driver.say(cli, "y")
  rest = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  try Test.assert(failed.last.include?("the answer was not sent"), "the failure is said: #{failed.last}")
  try Test.eq(rest[0], "[approval a1] allow (client)")
  Test.eq(done.code, 0)
end

def test_ctrl_c_stops_the_turn() -> Result[Void]
  stop = Fake.Reply(status: 202, push: ["cancelled.sse"])
  routes = [Routes.created(), Routes.held_events(), Routes.accepting(["working.sse"]), Routes.stopping(stop)]
  Driver.within(routes, &stopped)
end

def stopped(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "start")
  try Driver.read_until(cli, "Working on it...")
  try Process.signal(cli, System.Signal.Int)
  rest = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  request = try Fake.request(rig.fake, "POST", Protocol.stop_path("s1"))
  try Test.eq(rest, ["[stopping the turn: Ctrl+C again leaves]", "[turn finished] cancelled"])
  try Test.assert(Driver.authorized?(request), "the stop carries the token")
  Test.eq(done.code, 0)
end

# `!cmd` and `!!cmd` go to the shell route: the output is printed, `/stop` stops a command, and a refusal is shown.
def test_a_bang_line_runs_a_shell_command() -> Result[Void]
  busy = Protocol.Failure(kind: Protocol.KIND_SESSION_BUSY, message: "a turn is running")
  replies = [
    Fake.Reply(status: 202, body: "{\"shell_id\": \"sh1\"}", push: ["shell.sse"]),
    Fake.Reply(status: 202, body: "{\"shell_id\": \"sh2\"}", push: ["shell_running.sse"]),
    Fake.Reply(status: 409, body: Protocol.encode_failure(busy)),
  ]

  running = Fake.Route(method: "POST", path: Protocol.shell_path("s1"), replies: replies)
  stop = Routes.stopping(Fake.Reply(push: ["shell_stopped.sse"]))
  Driver.within([Routes.created(), Routes.held_events(), running, stop]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN)
    try Driver.say(cli, "!echo one")
    shown = try Driver.read_until(cli, "[shell ok] (5 ms)")
    try Test.eq(shown.drop(shown.size - 3), ["[shell] echo one", "one", "[shell ok] (5 ms)"])
    try Driver.say(cli, "!sleep 9")
    try Driver.read_until(cli, "[shell] sleep 9")
    try Driver.say(cli, "/stop")
    stopped = try Driver.read_until(cli, "[shell failed, not for the model] (0 ms)")
    try Test.eq(
      stopped,
      [
        "[stopping the command: Ctrl+C again leaves]", "stopped by the user",
        "[shell failed, not for the model] (0 ms)",
      ],
    )

    try Driver.say(cli, "!! ls")
    try Driver.read_until(cli, "[not run] a turn is running")
    # A session that only ran commands has something in it too.
    try Test.eq((try Driver.finish(cli)).lines, ["[to come back: finn chat --session s1]"])
    sent: List[Fake.Seen] = []
    for _i in 1..3
      sent = sent.push(try Fake.request(rig.fake, "POST", Protocol.shell_path("s1")))
    end

    expected = [
      Protocol.RunShell(command: "echo one", context: true),
      Protocol.RunShell(command: "sleep 9", context: true),
      Protocol.RunShell(command: "ls", context: false),
    ]

    Test.eq(sent.map { |seen| Protocol.decode_run_shell(seen.body) }, expected.map { |r| ok(r) })
  end
end

# A session whose snapshot names a running command waits for it: `/stop` stops the command, and its end clears it.
def test_a_command_running_on_attach_is_stopped_and_ends() -> Result[Void]
  running = idle("s1", []).with(shell_id: some("sh2"))
  routes = [
    Routes.session([Fake.Reply(body: Protocol.encode_session(running))]),
    Routes.held_events(),
    Routes.stopping(Fake.Reply(push: ["shell_stopped.sse"])),
  ]

  Driver.within(routes) do |rig|
    cli = try Driver.start(rig.dir, ["--session", "s1"])
    try Driver.read_until(cli, "[session s1]")
    try Driver.say(cli, "/stop")
    try Driver.read_until(cli, "[stopping the command: Ctrl+C again leaves]")
    try Driver.read_until(cli, "[shell failed, not for the model] (0 ms)")
    try Driver.say(cli, "/stop")
    try Driver.read_until(cli, "[no turn is running]")
    Test.eq((try Driver.finish(cli)).code, 0)
  end
end

# The model's todo list prints one item a line, without the escape sequence or the bidi control of its text.
def test_a_todo_list_prints_without_control_characters() -> Result[Void]
  Driver.within([Routes.created(), Routes.held_events(), Routes.accepting(["todos.sse"])], &todo_list)
end

def todo_list(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "plan")
  rest = try Driver.read_until(cli, "[turn finished]")
  shown = ["[todos]", "  [x] Fix the bug", "  [>] red  [31m alert", "  [ ]  evil", "[turn finished] end_turn"]
  try Test.eq(rest.drop(rest.size - 5), shown)
  Test.eq((try Driver.finish(cli)).code, 0)
end

# A line typed while a turn runs is sent, and shown as queued.
def test_a_line_sent_during_a_turn_is_queued() -> Result[Void]
  replies = [
    Fake.Reply(status: 202, body: "{\"turn_id\": \"t1\"}", push: ["working.sse"]),
    Fake.Reply(status: 202, body: "{\"turn_id\": \"t1\", \"message_id\": \"t1.1\"}", push: ["queued.sse"]),
  ]

  sending = Fake.Route(method: "POST", path: Protocol.messages_path("s1"), replies: replies)
  Driver.within([Routes.created(), Routes.held_events(), sending], &queued)
end

def queued(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "start")
  try Driver.read_until(cli, "Working on it...")
  try Driver.say(cli, "also the docs")
  rest = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  try Test.eq(Fake.unread(rig.fake, "POST", Protocol.messages_path("s1")), 2)
  try Test.eq(rest, ["[queued] also the docs", "[delivered] also the docs", "Docs too.", "[turn finished] end_turn"])
  Test.eq(done.code, 0)
end

def test_a_second_ctrl_c_leaves() -> Result[Void]
  routes = [Routes.created(), Routes.held_events(), Routes.accepting(["working.sse"])]
  Driver.within(routes + [Routes.stopping(Fake.Reply(status: 202))], &left_after_stop)
end

def left_after_stop(rig: Driver.Rig) -> Result[Void] = left_after_ctrl_c(rig, "[stopping")

def test_a_second_ctrl_c_leaves_when_the_stop_failed() -> Result[Void]
  routes = [Routes.created(), Routes.held_events(), Routes.accepting(["working.sse"])]
  Driver.within(routes + [Routes.stopping(Routes.failing())], &left_after_failed_stop)
end

def left_after_failed_stop(rig: Driver.Rig) -> Result[Void] = left_after_ctrl_c(rig, "the stop was not sent")

def left_after_ctrl_c(rig: Driver.Rig, marker: String) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "start")
  try Driver.read_until(cli, "Working on it...")
  try Process.signal(cli, System.Signal.Int)
  try Driver.read_until(cli, marker)
  try Process.signal(cli, System.Signal.Int)
  done = try Driver.finish(cli)
  try Test.eq(done.code, 130)
  Test.eq(done.lines, ["[interrupted]", "[to come back: finn chat --session s1]"])
end

def test_resuming_mid_turn_replays_the_whole_turn() -> Result[Void]
  routes = [
    Routes.session([Fake.Reply(session: "session_running.json")]),
    Routes.events([Fake.Reply(fixture: "turn_running.sse", hold: true)]),
  ]

  Driver.within(routes, &resumed)
end

def resumed(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, ["--session", "s1", "--thinking"], "")
  replayed = try Driver.read_until(cli, "[tool] bash")
  try Fake.push(rig.fake, "turn_rest.sse")
  rest = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  request = try Fake.request(rig.fake, "GET", Protocol.events_path("s1"))
  dim = String.from_code(27)
  expected = [
    "[session s1]",
    "user: run the tests",
    "#{dim}[2mChecking the tests.#{dim}[0m",
    "Running the tests.",
    "[tool] bash make test",
  ]

  try Test.eq(replayed, expected)
  try Test.eq(rest, ["[tool ok] exit 0 (950 ms)", "All pass.", "[turn finished] end_turn"])
  try Test.eq(Driver.header(request, Protocol.LAST_EVENT_ID_HEADER), ["4"])
  Test.eq(done.code, 0)
end

def test_an_approval_resolved_inside_the_replay_is_never_asked() -> Result[Void]
  routes = [
    Routes.session([Fake.Reply(session: "session_running.json")]),
    Routes.events([Fake.Reply(fixture: "replay_approval.sse", hold: true)]),
  ]

  Driver.within(routes, &replayed_approval)
end

def replayed_approval(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, ["--session", "s1"])
  replayed = try Driver.read_until(cli, "(rule)")
  try Fake.push(rig.fake, "turn_rest.sse")
  rest = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  all = replayed + rest
  try Test.assert(not all.include?(PROMPT), "no question: #{all}")
  try Test.assert(not all.any? { |line| line.include?("[approval a1] bash") }, "no question: #{all}")
  try Test.eq(done.code, 0)
  Test.eq(Fake.strays(rig.fake), 0)
end

def test_the_end_of_the_input_denies_every_approval() -> Result[Void]
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.accepting(["approvals_two.sse"]),
    Routes.answering("a1", Fake.Reply()),
    Routes.answering("a2", Fake.Reply(push: ["approvals_denied.sse"])),
  ]

  Driver.within(routes, &denied_at_the_end)
end

def denied_at_the_end(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "clean up")
  done = try Driver.finish(cli)
  a1 = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a1"))
  a2 = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a2"))
  deny = ok(Protocol.Approve(decision: Protocol.Decision.Deny))
  try Test.eq(Protocol.decode_approve(a1.body), deny)
  try Test.eq(Protocol.decode_approve(a2.body), deny)
  try Test.assert(not done.lines.include?(PROMPT), "nobody was asked: #{done.lines}")
  try Test.eq(
    done.lines.drop(done.lines.size - 2),
    ["[turn finished] end_turn", "[to come back: finn chat --session s1]"],
  )

  Test.eq(done.code, 0)
end

def test_a_quiet_stream_stays_open() -> Result[Void]
  Driver.within([Routes.created(), Routes.held_events(), Routes.accepting([])], &quiet)
end

def quiet(rig: Driver.Rig) -> Result[Void]
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.say(cli, "hello")
  _ = try Fake.request(rig.fake, "GET", Protocol.events_path("s1"))
  Task.sleep(QUIET_MS)
  try Fake.push(rig.fake, "turn.sse")
  lines = try Driver.read_until(cli, "[turn finished]")
  done = try Driver.finish(cli)
  try Test.eq(lines.last, "[turn finished] end_turn")
  try Test.eq(Fake.unread(rig.fake, "GET", Protocol.events_path("s1")), 0)
  Test.eq(done.code, 0)
end

# `--delete ID` deletes that session and exits; a refusal (a turn runs) is an error.
def test_delete_removes_a_session_and_exits() -> Result[Void]
  busy = Protocol.Failure(kind: Protocol.KIND_SESSION_BUSY, message: "a turn is running")
  routes = [
    Fake.Route(method: "DELETE", path: Protocol.session_path("s1"), replies: [Fake.Reply(status: 200, body: "{}")]),
    Fake.Route(
      method: "DELETE",
      path: Protocol.session_path("s2"),
      replies: [Fake.Reply(status: 409, body: Protocol.encode_failure(busy))],
    ),
  ]

  Driver.within(routes, &deletes)
end

def deletes(rig: Driver.Rig) -> Result[Void]
  done = try Driver.exited(try Driver.start(rig.dir, ["--delete", "s1"]))
  try Test.eq([done.lines, [done.code.to_s]], [["[session s1 deleted]"], ["0"]])
  deleted = try Fake.request(rig.fake, "DELETE", Protocol.session_path("s1"))
  try Test.assert(Driver.authorized?(deleted), "the delete carries the token")
  refused = try Driver.exited(try Driver.start(rig.dir, ["--delete", "s2"]))
  try Test.eq([refused.lines, [refused.code.to_s]], [[], ["1"]])
  try Test.assert(refused.errors.include?("a turn is running"), refused.errors)
  Test.eq(Fake.strays(rig.fake), 0)
end

# `finn export ID PATH` and `/export PATH` write the session's branch to a Markdown file made 0600; a file that exists
# is refused unless --force.
def test_export_writes_the_session_to_a_markdown_file() -> Result[Void]
  exported = Protocol.SessionExport(
    id: "s1",
    title: "Hi",
    created_ms: 0,
    entries: [
      Protocol.ExportEntry(kind: "user", text: "Hi"),
      Protocol.ExportEntry(kind: "assistant", text: "x" * 1_200_000),
    ],
    todos: [],
  )

  reply = Fake.Reply(body: Protocol.encode_session_export(exported))
  routes = [
    Fake.Route(method: "GET", path: Protocol.export_path("s1"), replies: [reply, reply, reply]),
    Routes.created(),
    Routes.held_events(),
  ]

  Driver.within(routes, &exports)
end

def exports(rig: Driver.Rig) -> Result[Void]
  path = "#{rig.dir}/out.md"
  done = try Driver.exited(try Driver.start(rig.dir, ["export", "s1", path]))
  try Test.eq([done.lines, [done.code.to_s]], [["[session s1 exported to #{path}]"], ["0"]])
  try Test.eq([(try File.stat(path)).mode.to_s, ((try File.stat(path)).size_bytes > 1_200_000).to_s], ["384", "true"])
  refused = try Driver.exited(try Driver.start(rig.dir, ["export", "s1", path]))
  try Test.eq([refused.code.to_s, refused.errors.include?("#{path} exists: add --force").to_s], ["1", "true"])
  try File.write_text(path, "old")
  cli = try Driver.start(rig.dir, PLAIN)
  try Driver.read_until(cli, "[session s1]")
  try Driver.say(cli, "/export --force #{path}")
  try Driver.read_until(cli, "[exported to #{path}]")
  try Driver.say(cli, "/quit")
  try Test.eq((try Driver.finish(cli)).code, 0)
  first: Result[String] = File.open(path) do |file| File.read_line(file) end
  try Test.eq(first, ok("# Hi"))
  Test.eq(Fake.strays(rig.fake), 0)
end

# `-p` sends one task, reads no line, prints only the answer on stdout and exits with the status of the turn.
def test_one_shot_prints_the_answer_on_stdout_and_the_rest_on_stderr() -> Result[Void]
  Driver.within([Routes.created(), Routes.held_events(), Routes.accepting(["turn.sse"])]) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", "hello"]))
    message = try Fake.request(rig.fake, "POST", Protocol.messages_path("s1"))
    try Test.eq(Protocol.decode_send_message(message.body), ok(Protocol.SendMessage(text: "hello")))
    try Test.eq(done.lines, ["I'll read the file.", "It says \"agc-agent\"."])
    try Test.assert(done.errors.include?("[session s1]\n[tool] read_file README.md\n"), "stderr: #{done.errors}")
    try Test.assert(done.errors.include?("[turn finished] end_turn"), "stderr: #{done.errors}")
    Test.eq(done.code, 0)
  end
end

# `-p --json` writes the session line, then the result line: the last message, the stop reason and the turn's usage.
# Each message goes to stderr whole, and the thinking too, with no empty line on stdout. A task that is not sent, or
# a run with no session, still ends with a result line, with its error.
def test_one_shot_json_writes_the_session_and_the_result() -> Result[Void]
  try Driver.within([Routes.created(), Routes.held_events(), Routes.accepting(["turn_thinking.sse"])]) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["--json", "--thinking", "-p", "hello"]))
    usage = "{\"input\":1200,\"output\":85,\"cache_read\":1000,\"cache_write\":0,\"context\":1285,\"cost\":null}"
    result = (
      "{\"type\":\"result\",\"session\":\"s1\",\"turn_id\":\"t1\",\"stop_reason\":\"end_turn\"," +
      "\"answer\":\"It says \\\"agc-agent\\\".\",\"usage\":#{usage},\"error\":null,\"exit\":0}"
    )

    try Test.eq(done.lines, ["{\"type\":\"session\",\"session\":\"s1\"}", result])
    shown = "assistant: I'll read the file.\n[tool] read_file README.md"
    try Test.assert(done.errors.include?(shown), "stderr: #{done.errors}")
    try Test.assert(done.errors.include?("assistant: It says \"agc-agent\".\n"), "stderr: #{done.errors}")
    Test.eq(done.code, 0)
  end

  failure = Protocol.Failure(kind: Protocol.KIND_SESSION_BUSY, message: "a turn runs")
  sending = Fake.Route(
    method: "POST",
    path: Protocol.messages_path("s1"),
    replies: [Fake.Reply(status: 409, body: Protocol.encode_failure(failure))],
  )

  try Driver.within([Routes.created(), Routes.held_events(), sending]) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["--json", "-p", "hello"]))
    busy = "{\"kind\":\"session.busy\",\"message\":\"a turn runs\"}"
    try Test.eq(done.lines.size, 2)
    try Test.assert(done.lines[1].include?("\"stop_reason\":null,\"answer\":\"\""), done.lines[1])
    try Test.assert(done.lines[1].end_with?("\"error\":#{busy},\"exit\":1}"), done.lines[1])
    Test.eq(done.code, 1)
  end

  try Driver.within([Routes.created()]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN + ["--json", "-p", "-"])
    try Driver.say(cli, "")
    empty = try Driver.finish(cli)
    unknown = try Driver.exited(try Driver.start(rig.dir, ["--json", "--session", "nope", "-p", "hi"]))
    for done in [empty, unknown]
      try Test.eq([done.lines.size, done.code], [1, 1])
      try Test.assert(done.lines[0].start_with?("{\"type\":\"result\",\"session\":null,"), done.lines[0])
    end

    Test.assert(empty.lines[0].include?("\"kind\":\"cli.usage\""), empty.lines[0])
  end

  for flag in ["--json", "--detach"]
    case Args.parse(PLAIN + [flag])
      ok(_) -> return error("#{flag} without -p is refused")
      error(e) -> try Test.eq(e.message, "#{flag} goes with -p")
    end
  end

  case Args.parse(PLAIN + ["--detach", "--yolo", "-p", "x"])
    ok(_) -> return error("--yolo with --detach is refused")
    error(e) -> try Test.eq(e.message, "--yolo does not go with --detach")
  end

  ok()
end

# `--detach` exits once the server took the task, without reading the session or waiting for the turn: queued into the
# running turn of a resumed session, or the first turn of a new one, with `detach` set. A send that fails ends with the
# result line.
def test_one_shot_detach_leaves_the_turn_to_the_server() -> Result[Void]
  queued = Fake.Reply(status: 202, body: "{\"turn_id\": \"t1\", \"message_id\": \"t1.1\"}")
  missing = Protocol.Failure(kind: "session.not_found", message: "no session s1")
  routes = [
    Fake.Route(
      method: "POST",
      path: Protocol.messages_path("s1"),
      replies: [queued, Fake.Reply(status: 404, body: Protocol.encode_failure(missing))],
    ),
  ]

  try Driver.within(routes) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, ["--session", "s1", "--detach", "--json", "-p", "also this"]))
    accepted = "{\"type\":\"accepted\",\"session\":\"s1\",\"turn_id\":\"t1\",\"message_id\":\"t1.1\"}"
    try Test.eq(done.lines, ["{\"type\":\"session\",\"session\":\"s1\"}", accepted])
    try Test.assert(done.errors.include?("[queued into turn t1 as t1.1]"), "stderr: #{done.errors}")
    try Test.eq(done.code, 0)
    lost = try Driver.exited(try Driver.start(rig.dir, ["--session", "s1", "--detach", "--json", "-p", "again"]))
    try Test.eq([lost.lines.size, lost.code], [2, 1])
    Test.assert(lost.lines[1].end_with?("\"message\":\"no session s1\"},\"exit\":1}"), lost.lines[1])
  end

  Driver.within([Routes.created(), Routes.accepting([])]) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["--detach", "-p", "hello"]))
    try Test.eq(done.lines, [])
    try Test.assert(done.errors.include?("[turn t1 started]"), "stderr: #{done.errors}")
    try Test.assert(not done.errors.include?("[turn finished]"), "stderr: #{done.errors}")
    # The send marks itself as detached work, so the server never takes it for a client that reads the turn.
    sent = try Fake.request(rig.fake, "POST", Protocol.messages_path("s1"))
    try Test.eq(Protocol.decode_send_message(sent.body), ok(Protocol.SendMessage(text: "hello", detach: some(true))))
    Test.eq(done.code, 0)
  end
end

# On a server whose approvals are off, `--yolo` says it changes nothing.
def test_yolo_says_it_changes_nothing_when_the_approvals_are_off() -> Result[Void]
  status = Protocol.ServerStatus(
    pid: 1,
    version: "0.0.1",
    started_s: 0,
    sessions: 0,
    running_turns: 0,
    stopping: false,
    approvals: some(false),
  )

  off = Fake.Route(
    method: "GET",
    path: Protocol.SERVER_PATH,
    replies: [Fake.Reply(status: 200, body: Protocol.encode_server_status(status))],
  )

  Driver.within([off, Routes.created(), Routes.held_events(), Routes.accepting(["turn.sse"])]) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["--yolo", "-p", "hello"]))
    try Test.assert(done.errors.include?("--yolo changes nothing: the approvals of this server are off"), done.errors)
    Test.eq(done.code, 0)
  end
end

# A server of this client's protocol but another version serves it, with one line that says which side is older; an
# older server's line names the restart. Equal versions say nothing.
def test_a_server_of_another_version_serves_the_client_with_a_note() -> Result[Void]
  client = "20261118000000"
  restart = "`finn server restart --state-dir "
  cases = [
    ["20260101000000", "the server runs an older Finn (20260101000000) than this client (#{client}): #{restart}"],
    ["0.0.1", "the server runs an older Finn (0.0.1) than this client (#{client})"],
    ["20270101000000", "this client (#{client}) is older than the server (20270101000000): start the client again"],
    [client, ""],
  ]

  for pair in cases
    health = Protocol.encode_health(Protocol.Health(version: pair[0], wire: some(Protocol.wire_digest())))
    answers = [Fake.Reply(body: health), Fake.Reply(body: health), Fake.Reply(body: health)]
    routes = [
      Fake.Route(method: "GET", path: Protocol.HEALTH_PATH, replies: answers),
      Routes.created(),
      Routes.held_events(),
      Routes.accepting(["turn.sse"]),
    ]

    try Driver.within(routes) do |rig|
      done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", "hello"], extra: {"FINN_VERSION": client}))
      try Test.eq(done.code, 0)
      try Test.eq(done.lines, ["I'll read the file.", "It says \"agc-agent\"."])
      if pair[1].empty?
        try Test.assert(not done.errors.include?("Finn ("), "no note: #{done.errors}")
      else
        try Test.assert(done.errors.include?(pair[1]), "the note: #{done.errors}")
      end

      ok()
    end
  end

  ok()
end

# `finn server status` shows how the server's version stands to the client's, and a version that is neither dated nor
# dotted as `another version`.
def test_the_status_compares_the_versions() -> Result[Void]
  client = "20261118000000"
  cases = [
    [
      "20260101000000",
      "  version 20260101000000 (older than this client, #{client}: `finn server restart --state-dir ",
    ],
    ["20270101000000", "  version 20270101000000 (newer than this client, #{client})"],
    ["#{String.from_code(27)}[2Jx", "  version another version"],
  ]

  for pair in cases
    health = Protocol.encode_health(Protocol.Health(version: pair[0], wire: some(Protocol.wire_digest())))
    status = Protocol.ServerStatus(
      pid: 1,
      version: pair[0],
      started_s: 0,
      sessions: 0,
      running_turns: 0,
      stopping: false,
    )

    routes = [
      Fake.Route(method: "GET", path: Protocol.HEALTH_PATH, replies: [Fake.Reply(body: health)]),
      Fake.Route(
        method: "GET",
        path: Protocol.SERVER_PATH,
        replies: [Fake.Reply(body: Protocol.encode_server_status(status))],
      ),
    ]

    try Driver.within(routes) do |rig|
      done = try Driver.finish(try Driver.start_server(rig.dir, ["status"], [], {"FINN_VERSION": client}))
      try Test.eq(done.code, 0)
      shown = done.lines.find { |line| line.start_with?("  version ") }.unwrap_or("")
      Test.assert(shown.start_with?(pair[1]), "the version line: #{done.lines}")
    end
  end

  ok()
end

def test_one_shot_denies_approvals_and_yolo_allows_them() -> Result[Void]
  for yolo in [false, true]
    end_pushes = ["denied_end.sse"]
    decision = Protocol.Decision.Deny
    args = PLAIN + ["--prompt", "clean up"]
    if yolo
      end_pushes = ["approval_elsewhere.sse"]
      decision = Protocol.Decision.Allow
      args = args + ["--yolo"]
    end

    routes = [
      Routes.created(),
      Routes.held_events(),
      Routes.accepting(["approval_1.sse"]),
      Routes.answering("a1", Fake.Reply(push: end_pushes)),
    ]

    try Driver.within(routes) do |rig|
      done = try Driver.exited(try Driver.start(rig.dir, args))
      answer = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a1"))
      try Test.eq(Protocol.decode_approve(answer.body), ok(Protocol.Approve(decision: decision)))
      try Test.assert(not done.errors.include?(PROMPT), "nothing is asked: #{done.errors}")
      try Test.eq(
        done.errors.include?("--yolo: the tool calls of the turns this client starts run without asking"),
        yolo,
      )

      Test.eq(done.code, 0)
    end
  end

  ok()
end

# 0 for a turn that ends normally, 130 for a cancelled one, 1 for any other end.
def test_one_shot_exits_130_when_cancelled_and_1_when_the_turn_fails() -> Result[Void]
  for pair in [["cancelled.sse", "130"], ["failed.sse", "1"]]
    try Driver.within([Routes.created(), Routes.held_events(), Routes.accepting([pair[0]])]) do |rig|
      done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", "start"]))
      Test.eq(done.code.to_s, pair[1])
    end
  end

  ok()
end

# A task that cannot be sent fails at once: a busy session, a failed request, an empty task (sent never).
def test_one_shot_fails_when_the_task_is_not_sent() -> Result[Void]
  failure = Protocol.Failure(kind: Protocol.KIND_SESSION_BUSY, message: "a turn runs")
  busy = Fake.Reply(status: 409, body: Protocol.encode_failure(failure))
  for reply in [busy, Routes.failing()]
    sending = Fake.Route(method: "POST", path: Protocol.messages_path("s1"), replies: [reply])
    try Driver.within([Routes.created(), Routes.held_events(), sending]) do |rig|
      done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", "start"]))
      try Test.assert(done.errors.include?("[error]"), "the failure is said on stderr: #{done.errors}")
      try Test.eq(done.lines, [])
      Test.eq(done.code, 1)
    end
  end

  Driver.within([Routes.created(), Routes.held_events(), Routes.accepting(["turn.sse"])]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN + ["-p", "-"])
    try Driver.say(cli, "")
    done = try Driver.finish(cli)
    try Test.assert(done.errors.include?("the task is empty"), "stderr: #{done.errors}")
    try Test.eq(Fake.unread_requests(rig.fake, "POST", Protocol.messages_path("s1")).size, 0)
    Test.eq(done.code, 1)
  end
end

# An image file named with `@` goes beside the text; one that is not there stays text.
def test_one_shot_sends_the_image_files_that_the_task_names_with_an_at() -> Result[Void]
  Driver.within([Routes.created(), Routes.held_events(), Routes.accepting(["turn.sse"])]) do |rig|
    photo = "#{rig.dir}/photo.png"
    try File.write_text(photo, "not really a png")
    task = "what is in @#{photo} and in @#{rig.dir}/gone.png?"
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", task]))
    message = try Fake.request(rig.fake, "POST", Protocol.messages_path("s1"))
    image = Protocol.ImageInput(data: Base64.strict_encode64("not really a png".bytes), name: some("photo.png"))
    try Test.eq(
      Protocol.decode_send_message(message.body),
      ok(Protocol.SendMessage(text: task, images: some([image]))),
    )

    Test.eq(done.code, 0)
  end
end

# A model that takes no images gets the task as text alone, once, with a note: its tools read the file.
def test_one_shot_sends_the_text_alone_when_the_model_takes_no_images() -> Result[Void]
  refusal = Protocol.Failure(kind: Protocol.KIND_IMAGE_UNSUPPORTED, message: "the model takes no images")
  sending = Fake.Route(
    method: "POST",
    path: Protocol.messages_path("s1"),
    replies: [
      Fake.Reply(status: 409, body: Protocol.encode_failure(refusal)),
      Fake.Reply(status: 202, body: "{\"turn_id\": \"t1\"}", push: ["turn.sse"]),
    ],
  )

  Driver.within([Routes.created(), Routes.held_events(), sending]) do |rig|
    photo = "#{rig.dir}/logo.png"
    try File.write_text(photo, "not really a png")
    task = "why does @#{photo} look blurry"
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", task]))
    sent = Fake.unread_requests(rig.fake, "POST", Protocol.messages_path("s1")).map { |seen| seen.body }
    try Test.eq(sent.size, 2)
    try Test.eq(Protocol.decode_send_message(sent[1]), ok(Protocol.SendMessage(text: task)))
    try Test.assert(
      done.errors.include?("[sent as text, without its images: the model takes no images]"),
      "stderr: #{done.errors}",
    )

    Test.eq(done.code, 0)
  end
end

# `-p -` keeps the task as typed: only the newlines at its end go.
def test_one_shot_reads_the_task_from_stdin_with_a_dash() -> Result[Void]
  Driver.within([Routes.created(), Routes.held_events(), Routes.accepting(["turn.sse"])]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN + ["-p", "-"])
    try Driver.say(cli, "  indented code")
    try Driver.say(cli, "and sum it up")
    try Driver.say(cli, "")
    done = try Driver.finish(cli)
    message = try Fake.request(rig.fake, "POST", Protocol.messages_path("s1"))
    expected = Protocol.SendMessage(text: "  indented code\nand sum it up")
    try Test.eq(Protocol.decode_send_message(message.body), ok(expected))
    Test.eq(done.code, 0)
  end
end

# `--yolo` asks the rest of an own turn once another client queued a message into it; one-shot denies it.
def test_yolo_denies_a_turn_another_client_steers() -> Result[Void]
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.accepting(["steered_approval.sse"]),
    Routes.answering("a1", Fake.Reply(push: ["denied_end.sse"])),
  ]

  Driver.within(routes) do |rig|
    done = try Driver.exited(try Driver.start(rig.dir, PLAIN + ["-p", "clean up", "--yolo"]))
    answer = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a1"))
    try Test.eq(Protocol.decode_approve(answer.body), ok(Protocol.Approve(decision: Protocol.Decision.Deny)))
    Test.eq(done.code, 0)
  end
end

# `--yolo` allows the approvals of its own turns only: one of a turn that ran before the client attached is asked.
def test_yolo_asks_an_approval_of_a_turn_it_did_not_start() -> Result[Void]
  routes = [
    Routes.session([Fake.Reply(session: "session_running_approval.json")]),
    Routes.events([Fake.Reply(fixture: "replay_pending.sse", hold: true)]),
    Routes.answering("a1", Fake.Reply(push: ["turn_rest.sse"])),
  ]

  Driver.within(routes) do |rig|
    cli = try Driver.start(rig.dir, ["--session", "s1", "--yolo"])
    try Driver.read_until(cli, PROMPT)
    try Driver.say(cli, "n")
    try Driver.read_until(cli, "[turn finished]")
    done = try Driver.finish(cli)
    answer = try Fake.request(rig.fake, "POST", Protocol.approval_path("s1", "a1"))
    try Test.eq(Protocol.decode_approve(answer.body), ok(Protocol.Approve(decision: Protocol.Decision.Deny)))
    Test.eq(done.code, 0)
  end
end

# The session commands: /model and /thinking change the session, a bad level is refused before any request,
# /resume lists the sessions but the empty ones and its own and switches to the one picked, /new makes another one, and
# /help lists
# them all with
# the session's slash commands.
def test_session_commands() -> Result[Void]
  catalog = Protocol.ProviderList(
    provider: "local",
    providers: [Protocol.ProviderInfo(name: "chatgpt", api: "openai_responses", models: ["gpt-6.3-astra"])],
  )

  list = Protocol.SessionList(
    sessions: [
      Protocol.SessionSummary(id: "s1", cwd: "/work", model: "m", api: "openai"),
      Protocol.SessionSummary(id: "s0", cwd: "/empty", model: "m", api: "openai", empty: true),
      Protocol.SessionSummary(id: "s2", cwd: "/other", model: "m2", api: "openai"),
    ],
  )

  custom = Protocol.CommandList(
    commands: [Protocol.CommandInfo(name: "review", source: "user", description: "Review a change")],
  )

  routes = [
    Fake.Route(
      method: "POST",
      path: Protocol.SESSIONS_PATH,
      replies: [Fake.Reply(status: 201, body: "{\"id\": \"s1\"}"), Fake.Reply(status: 201, body: "{\"id\": \"s3\"}")],
    ),
    Routes.held_events(),
    Fake.Route(
      method: "PATCH",
      path: Protocol.session_path("s1"),
      replies: [Fake.Reply(body: "{}"), Fake.Reply(body: "{}")],
    ),
    providers_route(),
    Fake.Route(
      method: "POST",
      path: Protocol.PROVIDERS_PATH,
      replies: [Fake.Reply(body: Protocol.encode_provider_list(catalog))],
    ),
    Fake.Route(method: "GET", path: Protocol.session_path("s1"), replies: [Fake.Reply(session: "session_idle.json")]),
    Fake.Route(
      method: "GET",
      path: Protocol.SESSIONS_PATH,
      replies: [
        Fake.Reply(body: Protocol.encode_session_list(list)),
        Fake.Reply(body: Protocol.encode_session_list(list)),
      ],
    ),
    Fake.Route(method: "GET", path: Protocol.session_path("s2"), replies: [Fake.Reply(session: "session_idle.json")]),
    Fake.Route(method: "GET", path: Protocol.events_path("s2"), replies: [Fake.Reply(hold: true)]),
    Fake.Route(method: "GET", path: Protocol.events_path("s3"), replies: [Fake.Reply(hold: true)]),
    Fake.Route(
      method: "GET",
      path: Protocol.commands_path("s3"),
      replies: [Fake.Reply(body: Protocol.encode_command_list(custom))],
    ),
  ]

  Driver.within(routes) do |rig|
    cli = try Driver.start(rig.dir, PLAIN)
    try Driver.read_until(cli, "[session s1]")
    try Driver.say(cli, "/model refresh")
    try Driver.read_until(cli, "ChatGPT models: gpt-6.3-astra")
    try Driver.say(cli, "/model fireworks/qwen3")
    try Driver.read_until(cli, "[model fireworks/qwen3 from the next turn]")
    try Driver.say(cli, "/thinking max")
    try Driver.read_until(cli, "[error] the thinking level is one of low, medium, high, default")
    try Driver.say(cli, "/thinking high")
    try Driver.read_until(cli, "[thinking high from the next turn]")
    try Driver.say(cli, "/resume")
    try Driver.read_until(cli, "1. s2  m2  /other")
    try Driver.say(cli, "/resume 1")
    try Driver.read_until(cli, "[session s2]")
    try Driver.say(cli, "/new")
    try Driver.read_until(cli, "[session s3]")
    try Driver.say(cli, "/help")
    try Driver.read_until(cli, "/review [TEXT]             Review a change")
    try Driver.say(cli, "/quit")
    done = try Driver.finish(cli)
    try Test.eq(done.code, 0)
    first = try Fake.request(rig.fake, "PATCH", Protocol.session_path("s1"))
    moved = Protocol.UpdateSession(provider: some("fireworks"), model: some("qwen3"))
    try Test.eq(Protocol.decode_update_session(first.body), ok(moved))
    second = try Fake.request(rig.fake, "PATCH", Protocol.session_path("s1"))
    try Test.eq(Protocol.decode_update_session(second.body), ok(Protocol.UpdateSession(effort: some("high"))))
    Test.eq(Fake.strays(rig.fake), 0)
  end
end

# /profile lists the profiles with the session's marked; /profile NAME changes it and shows the server's warnings, or
# why it cannot now.
def test_the_profile_command() -> Result[Void]
  warned = Protocol.Profile(name: "ro", source: "user", warnings: ["profile ro: no tool is named gerp"])
  session = Protocol.Session(
    id: "s1",
    cwd: "/work",
    model: "m",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: [],
    provider: "local",
    profile: some(warned),
  )

  listed = Protocol.ProfileList(
    profiles: [Protocol.Profile(name: "build", source: "built-in", description: "every tool"), warned],
  )

  snapshot = Fake.Reply(body: Protocol.encode_session(session))
  busy = Protocol.Failure(kind: Protocol.KIND_SESSION_BUSY, message: "a turn is running: change the profile after it")
  routes = [
    Routes.created(),
    Routes.held_events(),
    Routes.session([snapshot, snapshot]),
    Fake.Route(
      method: "GET",
      path: Protocol.profiles_path("s1"),
      replies: [Fake.Reply(body: Protocol.encode_profile_list(listed))],
    ),
    Fake.Route(
      method: "PATCH",
      path: Protocol.session_path("s1"),
      replies: [Fake.Reply(status: 409, body: Protocol.encode_failure(busy)), Fake.Reply(body: "{}")],
    ),
  ]

  Driver.within(routes) do |rig|
    cli = try Driver.start(rig.dir, PLAIN)
    try Driver.read_until(cli, "[session s1]")
    try Driver.say(cli, "/profile ro")
    try Driver.read_until(cli, "a turn is running: change the profile after it")
    try Driver.say(cli, "/profile")
    try Driver.read_until(cli, "* ro (user)")
    try Driver.say(cli, "/profile ro")
    try Driver.read_until(cli, "[profile ro from the next turn: local/m]")
    try Driver.read_until(cli, "[warning: profile ro: no tool is named gerp]")
    try Driver.say(cli, "/quit")
    _ = try Driver.finish(cli)
    for _i in 1..2
      patch = try Fake.request(rig.fake, "PATCH", Protocol.session_path("s1"))
      try Test.eq(Protocol.decode_update_session(patch.body), ok(Protocol.UpdateSession(profile: some("ro"))))
    end

    ok()
  end
end

# /tree lists the messages and goes back before one of that listing (a session drawn again needs a new listing),
# drawing the session again with the message it went back before;
# /fork starts a new session from a message and /clone copies the session.
def test_tree_fork_and_clone() -> Result[Void]
  nodes = [
    Protocol.TreeNode(id: 1, text: "One.", answer: "A1", last: 7, active: true),
    Protocol.TreeNode(id: 8, parent: some(1), text: "Two.", answer: "A2", last: 14, active: true),
  ]

  tree = Fake.Reply(body: Protocol.encode_session_tree(Protocol.SessionTree(nodes: nodes)))
  one = [
    Protocol.Message(role: Protocol.Role.User, text: "One."),
    Protocol.Message(role: Protocol.Role.Assistant, text: "A1"),
  ]

  routes = [
    Routes.created(),
    Routes.events([Fake.Reply(hold: true), Fake.Reply(hold: true)]),
    Fake.Route(method: "GET", path: Protocol.tree_path("s1"), replies: [tree, tree]),
    Fake.Route(
      method: "POST",
      path: Protocol.branch_path("s1"),
      replies: [Fake.Reply(body: Protocol.encode_branched(Protocol.Branched(id: "s1", text: "Two.")))],
    ),
    Routes.session([Fake.Reply(body: Protocol.encode_session(idle("s1", one)))]),
    Fake.Route(
      method: "POST",
      path: Protocol.fork_path("s1"),
      replies: [Fake.Reply(status: 201, body: Protocol.encode_branched(Protocol.Branched(id: "s2", text: "One.")))],
    ),
    Fake.Route(
      method: "POST",
      path: Protocol.fork_path("s2"),
      replies: [Fake.Reply(status: 201, body: Protocol.encode_branched(Protocol.Branched(id: "s3")))],
    ),
    Fake.Route(
      method: "GET",
      path: Protocol.session_path("s2"),
      replies: [Fake.Reply(body: Protocol.encode_session(idle("s2", [])))],
    ),
    Fake.Route(method: "GET", path: Protocol.events_path("s2"), replies: [Fake.Reply(hold: true)]),
    Fake.Route(
      method: "GET",
      path: Protocol.session_path("s3"),
      replies: [Fake.Reply(body: Protocol.encode_session(idle("s3", one)))],
    ),
    Fake.Route(method: "GET", path: Protocol.events_path("s3"), replies: [Fake.Reply(hold: true)]),
  ]

  Driver.within(routes) do |rig|
    cli = try Driver.start(rig.dir, PLAIN)
    try Driver.read_until(cli, "[session s1]")
    try Driver.say(cli, "/tree")
    try Driver.read_until(cli, "2. * Two.  -> A2")
    try Driver.say(cli, "/tree 3")
    try Driver.read_until(cli, "[error] no message 3: /tree lists them")
    try Driver.say(cli, "/tree 2")
    shown = try Driver.read_until(cli, "[went back before: Two.]")
    try Test.assert(shown.include?("assistant: A1"), "the branch is drawn again: #{shown}")
    try Driver.say(cli, "/fork 1")
    try Driver.read_until(cli, "[list the messages first: /tree]")
    try Driver.say(cli, "/tree")
    try Driver.read_until(cli, "2. * Two.  -> A2")
    try Driver.say(cli, "/fork 1")
    try Driver.read_until(cli, "[went back before: One.]")
    try Driver.say(cli, "/clone")
    try Driver.read_until(cli, "[session s3]")
    try Driver.say(cli, "/quit")
    try Test.eq((try Driver.finish(cli)).code, 0)
    branch = try Fake.request(rig.fake, "POST", Protocol.branch_path("s1"))
    try Test.eq(Protocol.decode_branch(branch.body), ok(Protocol.Branch(entry: 8)))
    fork = try Fake.request(rig.fake, "POST", Protocol.fork_path("s1"))
    try Test.eq(Protocol.decode_fork(fork.body), ok(Protocol.Fork(entry: some(1))))
    clone = try Fake.request(rig.fake, "POST", Protocol.fork_path("s2"))
    try Test.eq(Protocol.decode_fork(clone.body), ok(Protocol.Fork()))
    Test.eq(Fake.strays(rig.fake), 0)
  end
end

# A line that starts with `/` but is no client command (a path, a skill, `/` alone) goes to the agent as text. While a
# turn runs, /new and /resume are refused; a call that fails after /model warns about the name.
def test_slash_text_busy_switches_and_the_model_warning() -> Result[Void]
  accepted = Fake.Reply(status: 202, body: "{\"turn_id\": \"t1\"}")
  routes = [
    Routes.created(),
    Routes.held_events(),
    Fake.Route(method: "PATCH", path: Protocol.session_path("s1"), replies: [Fake.Reply(body: "{}")]),
    providers_route(),
    Fake.Route(method: "GET", path: Protocol.session_path("s1"), replies: [Fake.Reply(session: "session_idle.json")]),
    Fake.Route(
      method: "POST",
      path: Protocol.messages_path("s1"),
      replies: [accepted.with(push: ["working.sse"]), accepted],
    ),
    Routes.stopping(Fake.Reply(status: 202, push: ["model_failed.sse"])),
  ]

  Driver.within(routes) do |rig|
    cli = try Driver.start(rig.dir, PLAIN)
    try Driver.read_until(cli, "[session s1]")
    try Driver.say(cli, "/model qwen3")
    try Driver.read_until(cli, "[model qwen3 from the next turn]")
    try Driver.say(cli, "/")
    try Driver.read_until(cli, "Working on it...")
    for command in ["/new", "/resume 2"]
      try Driver.say(cli, command)
      try Driver.read_until(cli, "[a turn is running: /stop it first]")
    end

    try Driver.say(cli, "/stop")
    try Driver.read_until(cli, "[warning] the call failed after /model qwen3")
    try Driver.read_until(cli, "[turn finished]")
    try Driver.say(cli, "/etc/hosts has a bad entry")
    try Driver.say(cli, "/quit")
    done = try Driver.finish(cli)
    try Test.eq(done.code, 0)
    first = try Fake.request(rig.fake, "POST", Protocol.messages_path("s1"))
    second = try Fake.request(rig.fake, "POST", Protocol.messages_path("s1"))
    try Test.eq(
      [Protocol.decode_send_message(first.body), Protocol.decode_send_message(second.body)],
      [ok(Protocol.SendMessage(text: "/")), ok(Protocol.SendMessage(text: "/etc/hosts has a bad entry"))],
    )

    Test.eq(Fake.strays(rig.fake), 0)
  end
end

def providers_route() -> Fake.Route
  list = Protocol.ProviderList(
    provider: "local",
    providers: [Protocol.ProviderInfo(name: "fireworks", api: "openai", models: [])],
  )

  Fake.Route(
    method: "GET",
    path: Protocol.PROVIDERS_PATH,
    replies: [Fake.Reply(body: Protocol.encode_provider_list(list))],
  )
end

def idle(id: String, history: List[Protocol.Message]) -> Protocol.Session
  Protocol.Session(
    id: id,
    cwd: "/work",
    model: "m",
    last_event_id: 0,
    turn_id: none,
    turn_from_event_id: none,
    pending_approvals: [],
    history: history,
  )
end

# `finn docs` lists the pages of the install (its `docs/content`, `FINN_HOME`), prints one without its front
# matter, and
# lists them when the name is not one; it needs no server.
def test_docs_lists_and_prints_the_pages_of_the_install() -> Result[Void] = Driver.within_dir(&docs_pages)

def docs_pages(dir: String) -> Result[Void]
  install = "#{dir}/install"
  pages = "#{install}/docs/content"
  try Dir.mkdir(install)
  try Dir.mkdir("#{install}/docs")
  try Dir.mkdir(pages)
  try File.write_text(
    "#{pages}/extensions.md",
    "---\ntitle: Extensions\ndescription: Extend Finn.\n---\n\n# Extensions\n\nText.\n",
  )

  try File.write_text("#{pages}/tools.md", "---\ndescription: \"What: the model calls.\"\n---\n\n# Tools\n")
  try File.write_text("#{pages}/mcp.md", "---\ndescription: >\n  Connect\n  servers.\n---\n")
  try File.write_text("#{pages}/_index.md", "---\ntitle: Finn\ndescription: Home.\n---\nHome text.\n")
  try File.write_text("#{dir}/secret.md", "secret text\n")
  try Process.wait(try Process.spawn("ln", ["-s", "#{dir}/secret.md", "#{pages}/secret.md"]), 5000)
  env = {"FINN_HOME": install}
  listed = try docs(dir, [], env)
  expected = [
    "extensions.md  Extend Finn.", "mcp.md         Connect servers.", "tools.md       What: the model calls.",
  ]

  try Test.eq([listed.lines, [listed.code.to_s]], [expected, ["0"]])
  page = try docs(dir, ["extensions"], env)
  try Test.eq([page.lines, [page.code.to_s]], [["# Extensions", "", "Text."], ["0"]])
  suffixed = try docs(dir, ["extensions.md"], env)
  try Test.eq(suffixed.lines, page.lines)
  for name in ["nope", "../install/docs/content/tools", "#{pages}/tools", "_index", "_index.md", "secret", "secret.md"]
    refused = try docs(dir, [name], env)
    try Test.eq(
      [refused.code.to_s, refused.lines.size.to_s, refused.errors.include?("no page").to_s],
      ["1", "0", "true"],
    )

    listed_pages = refused.errors.split("\n").drop(1).join("\n")
    try Test.assert(listed_pages.include?("tools.md") and not listed_pages.include?("secret"), refused.errors)
  end

  lost = try docs(dir, [], {"FINN_HOME": ""})
  try Test.eq([lost.code.to_s, lost.errors.include?("FINN_HOME").to_s], ["1", "true"])
  help = try docs(dir, ["--help"], env)
  Test.assert(not help.lines.any? { |line| line.include?("state-dir") }, "#{help.lines}")
end

# `/reload` asks the server to read its config, skills and MCP servers again, and says in one line what changed, with a
# line for each warning.
def test_the_chat_reload_command_reports_what_the_server_read_again() -> Result[Void]
  done = Protocol.Reloaded(
    skills_added: ["lint"],
    config: "reloaded",
    extensions: ["restarting 1 MCP server(s)"],
    rules: 3,
    approvals: true,
    sessions: 1,
    warnings: ["config: kept: bad file"],
  )

  reload = Fake.Route(
    method: "POST",
    path: Protocol.RELOAD_PATH,
    replies: [Fake.Reply(body: Protocol.encode_reloaded(done))],
  )

  Driver.within([Routes.created(), Routes.held_events(), reload]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN)
    try Driver.say(cli, "/reload")
    try Driver.read_until(
      cli,
      "skills: 1 added (lint); config reloaded (3 rules, approvals on); restarting 1 MCP server(s); the next turn of 1 running session uses it",
    )

    try Driver.read_until(cli, "warning: config: kept: bad file")
    try Driver.say(cli, "/quit")
    _ = try Driver.finish(cli)
    ok()
  end
end

def docs(dir: String, args: List[String], env: Map[String, String]) -> Result[Driver.Done]
  Driver.exited(try Driver.start(dir, ["docs"] + args, extra: env, state_dir: false))
end

# A session that starts on a server with load warnings shows the last of them as notes, `/logs N` shows the end of the
# log, and leaving prints the report with the way to the whole log.
def test_the_chat_shows_the_server_warnings_and_logs() -> Result[Void]
  warning = "2026-11-18T10:00:01.000000Z WARNING bad skill"
  log = Protocol.ServerLog(
    lines: ["2026-11-18T10:00:00.000000Z INFO older", warning],
    warnings: [warning],
    warning_count: 4,
  )

  answer = Fake.Reply(body: Protocol.encode_server_log(log))
  logs = Fake.Route(method: "GET", path: Protocol.LOGS_PATH, replies: [answer, answer, answer])
  Driver.within([Routes.created(), Routes.held_events(), logs]) do |rig|
    cli = try Driver.start(rig.dir, PLAIN)
    try Driver.read_until(cli, "[4 warnings when the server started: /logs shows them]")
    try Driver.say(cli, "/logs 2")
    try Driver.read_until(cli, "INFO older")
    try Driver.say(cli, "/quit")
    done = try Driver.finish(cli)
    try Test.assert(done.lines.any? { |line| line == "finn server logs shows all of them" }, "#{done.lines}")
    Test.assert(done.lines.any? { |line| line == "4 warnings in the server log, the last 1:" }, "#{done.lines}")
  end
end
