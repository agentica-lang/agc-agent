## The tool `question`: the turn waits for the user, and an answer, a dismissal, a stop or a restart ends the wait.

import Protocol from "pkg/protocol/protocol"
import Core from "../src/core"
import H from "support/harness"

def test_the_model_gets_the_answers_and_the_history_keeps_them() -> Result[Void]
  H.using(H.Setup(replies: ["question.sse", "text.sse"], questions: true, monty: "script.json")) do |h|
    id = try H.new_session(h)
    a = try asked(h, id, "Set it up.")
    first = try H.next_request(h)
    try Test.assert(first.body.include?("\"name\":\"question\""), "the tool is not offered")
    try Test.assert(not first.body.include?("question("), "a script may ask")
    waiting = (try H.session(h, id)).pending_questions
    try Test.eq(waiting.map { |w| [w.question_id, w.call_id] }, [["q1", "call_question"]])
    try Test.eq(
      waiting[0].questions.map { |q| [q.header, q.multiple.to_s] },
      [["Database", "false"], ["Checks", "true"]],
    )

    # An answer that does not fit is refused, and the question still waits.
    long = "a" * 100_001
    for bad in ["[[\"#{long}\"], []]", "[[\"SQLite\"]]", "[[\"SQLite\", \"Postgres\"], []]", "[[\" \"], []]"]
      try Test.eq(try failed(h, id, "q1", "{\"answers\": #{bad}}"), "400 protocol.invalid")
    end

    try Test.eq(try failed(h, id, "q2", "{\"dismiss\": true}"), "404 question.not_found")
    answers = [["MySQL, please"], ["Lint", "Tests"]]
    given = Protocol.encode_answer_question(Protocol.AnswerQuestion(answers: some(answers)))
    try Test.eq((try H.post(h, Protocol.question_path(id, "q1"), given)).status, 200)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq([H.stop_reason(a), try resolution(a)], ["end_turn", "client MySQL, please|Lint+Tests"])
    told = (try H.next_request(h)).body
    try Test.assert(told.include?("MySQL, please") and told.include?("Lint, Tests"), told)
    try Test.eq(try failed(h, id, "q1", given), "409 question.resolved")
    after = try H.session(h, id)
    call = try after.history.find { |m| m.tool.some? }
    try Test.eq(call.tool.unwrap!.questions, some(waiting[0].questions))
    try Test.eq(call.done.unwrap!.answers, some(answers))
    Test.eq(after.pending_questions.size, 0)
  end
end

# A dismissal stops the turn; one with a message tells the model, which goes on.
def test_a_dismissal_stops_the_turn_unless_it_has_a_message() -> Result[Void]
  H.using(H.Setup(replies: ["question.sse", "question.sse", "text.sse"], questions: true)) do |h|
    id = try H.new_session(h)
    a = try asked(h, id, "Set it up.")
    try Test.eq((try H.post(h, Protocol.question_path(id, "q1"), "{\"dismiss\": true}")).status, 200)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq([H.stop_reason(a), try resolution(a)], ["cancelled", "client none"])
    _ = try H.next_request(h)
    b = try asked(h, id, "Again.")
    _ = try H.next_request(h)
    body = "{\"dismiss\": true, \"message\": \"nobody is here\"}"
    try Test.eq((try H.post(h, Protocol.question_path(id, "q2"), body)).status, 200)
    b = try H.until(b, Protocol.EventKind.TurnFinished)
    H.close(b)
    try Test.eq([H.stop_reason(b), try resolution(b)], ["end_turn", "client none"])
    Test.assert((try H.next_request(h)).body.include?("nobody is here"), "the model is not told")
  end
end

# As after a stop, what a background job or child sends waits for the user.
def test_a_wake_does_not_restart_a_dismissed_turn() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(1)
  registry = Core.registry() |> Core.add_tool(spawn_tool(calls))
  replies = ["spawn.sse", "text.sse", "question.sse", "text.sse"]
  H.using(H.Setup(replies: replies, questions: true, registry: some(registry))) do |h|
    id = try H.new_session(h)
    _ = try H.send(h, id, "Go.")
    host = try (try calls.recv(5000)).host.to_result("the call has no host")
    _ = try H.idle(h, id)
    H.close(try asked(h, id, "Set it up."))
    try Test.eq((try H.post(h, Protocol.question_path(id, "q1"), "{\"dismiss\": true}")).status, 200)
    _ = try H.idle(h, id)
    Test.eq(try host.send.call(id, "the job ended"), Protocol.MessageAccepted(turn_id: ""))
  end
end

def test_a_deny_rule_refuses_the_question() -> Result[Void]
  H.using(H.Setup(replies: ["question.sse", "text.sse"], questions: true, deny: ["question"])) do |h|
    _ = try H.send(h, try H.new_session(h), "Set it up.")
    _ = try H.next_request(h)
    Test.assert((try H.next_request(h)).body.include?("denied by a rule of the config"), "the model is not told")
  end
end

def test_a_stop_and_a_restart_end_the_questions() -> Result[Void]
  setup = H.Setup(replies: ["question.sse", "question.sse"], questions: true)
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try asked(h, id, "Set it up.")
    _ = try H.post(h, Protocol.stop_path(id), "")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(try resolution(a), "stop none")
    H.close(try asked(h, id, "Again."))
    before = try H.session(h, id)
    H.restarted(h, setup, "") do |r|
      try Test.eq((try H.session(r, id)).pending_questions.size, 0)
      b = try H.until(try H.subscribe(r, id, some(before.last_event_id)), Protocol.EventKind.TurnFinished)
      H.close(b)
      try Test.eq(try resolution(b), "stop none")
      Test.eq(try failed(r, id, "q2", "{\"dismiss\": true}"), "409 question.resolved")
    end
  end
end

def test_the_tool_is_off_without_the_setting() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse"])) do |h|
    _ = try H.send(h, try H.new_session(h), "Hi.")
    Test.assert(not (try H.next_request(h)).body.include?("\"name\":\"question\""), "offered while it is off")
  end
end

# A subagent has no user.
def test_a_subagent_cannot_ask() -> Result[Void]
  calls: Channel[Core.Call] = Channel.new(1)
  registry = Core.registry() |> Core.add_tool(spawn_tool(calls))
  H.using(H.Setup(replies: ["spawn.sse", "text.sse", "text.sse"], questions: true, registry: some(registry))) do |h|
    _ = try H.send(h, try H.new_session(h), "Go.")
    host = try (try calls.recv(5000)).host.to_result("the call has no host")
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    child = try host.create.call(Core.NewChild())
    _ = try host.send.call(child, "Hi, child.")
    body = (try H.next_request(h)).body
    try Test.assert(body.include?("Hi, child."), body)
    Test.assert(not body.include?("\"name\":\"question\""), "offered to a subagent")
  end
end

private

def spawn_tool(calls: Channel[Core.Call]) -> Core.Tool
  Core.Tool(
    name: "spawn",
    description: "Gives the test its call, with its handle.",
    input_schema: JSON.object({"type": JSON.from("object")}),
    asks: false,
    run: ->(call: Core.Call) {
      _ = calls.send(call, 1000)
      ok("ok")
    },
    target: ->(_call: Core.Call) { ok("") },
  )
end

def asked(h: H.Harness, id: String, text: String) -> Result[H.Sub]
  a = try H.subscribe(h, id, some((try H.session(h, id)).last_event_id))
  _ = try H.send(h, id, text)
  H.until(a, Protocol.EventKind.QuestionAsked)
end

def failed(h: H.Harness, id: String, question: String, body: String) -> Result[String]
  answer = try H.post(h, Protocol.question_path(id, question), body)
  ok("#{answer.status} #{(try Protocol.decode_failure(answer.text)).kind}")
end

def resolution(sub: H.Sub) -> Result[String]
  for seen in sub.seen
    case seen.event
      Protocol.Event.QuestionResolved(done) ->
        answers = done.answers.map { |given| given.map { |one| one.join("+") }.join("|") }.unwrap_or("none")
        return ok("#{Protocol.source_name(done.source)} #{answers}")
      _ -> nil
    end
  end

  error("no question_resolved")
end
