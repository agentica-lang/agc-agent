## The questions of Finn (the tool `question`) as the OpenCode app's forms: a form has a field for each question (`q0`,
## `q1`…), `string`, or `multiselect` when it takes several answers, and every field takes text of the user's own.

import Protocol from "pkg/protocol/protocol"
import Wire from "opencode_wire"
import Sessions from "../session/session"

KIND_INVALID_ANSWER = "compat.form_invalid_answer"

## The name of the tool, the same for the app.
TOOL = "question"

## What the app looks for in the error of a call to show it as dismissed.
DISMISSED = "The user dismissed this question"

## The id of the form for the app (it must start with `frm_`). A session never gives the id of a question twice.
def form_id(session: String, question_id: String) -> String = "#{prefix_of(session)}#{question_id}"

## `form.created` and the item of the lists. `oc_session` is the id the app knows the session `session` by.
def encode_form(oc_session: String, session: String, asked: Protocol.QuestionAsked, more: String = "") -> String
  head = "{\"id\":#{Wire.quoted(form_id(session, asked.question_id))},\"sessionID\":#{Wire.quoted(oc_session)}"
  metadata = "{\"kind\":\"question\",\"tool\":{\"id\":#{Wire.quoted(asked.call_id)}}}"
  fields = (0...asked.questions.size).to_a.map { |i| encode_field(i, asked.questions[i]) }.join(",")
  "#{head},\"title\":\"Questions\",\"metadata\":#{metadata},\"fields\":[#{fields}]#{more}}"
end

## The form with its state, for the read of one: only a form that waits can be read.
def encode_detail(oc_session: String, session: String, asked: Protocol.QuestionAsked) -> String
  encode_form(oc_session, session, asked, ",\"state\":{\"status\":\"pending\"}")
end

## The end of a form: `form.replied` has `answers`, `form.cancelled` has none.
def encode_ended(
  oc_session: String,
  form: String,
  questions: List[Protocol.Question],
  answers: Optional[List[List[String]]],
) -> String
  head = "{\"id\":#{Wire.quoted(form)},\"sessionID\":#{Wire.quoted(oc_session)}"
  case answers
    some(given) -> "#{head},\"answer\":{#{encode_answers(questions, given).join(",")}}}"
    none -> "#{head}}"
  end
end

## The question of the session `session` that waits with the id `form` of the app.
def waiting(snapshot: Protocol.Session, form: String) -> Optional[Protocol.QuestionAsked]
  case snapshot.pending_questions.find { |asked| form_id(snapshot.id, asked.question_id) == form }
    ok(asked) -> some(asked)
    error(_) -> none
  end
end

## Answers a form with the app's `body`, `{"answer": {"q0": "A", "q1": ["B"]}}`: a key that is left out is a question
## that the user did not answer.
def reply(sessions: Sessions.Sessions, session: String, form: String, body: String) -> Result[Void]
  given = try answer_of(body)
  answers: List[List[String]] = []
  case waiting(try Sessions.snapshot(sessions, session), form)
    some(asked) -> answers = try answers_of(asked.questions, given)
    # The session tells an old form from an unknown one.
    none -> nil
  end

  case settle(sessions, session, form, Protocol.AnswerQuestion(answers: some(answers)))
    ok(_) -> ok()
    error(e) if e.kind == Protocol.KIND_INVALID -> error(e.message, kind: KIND_INVALID_ANSWER)
    error(e) -> error(e.message, kind: e.kind)
  end
end

## Dismisses a form: the turn stops, or goes on when `message` tells the model why nobody answered.
def cancel(sessions: Sessions.Sessions, session: String, form: String, message: String) -> Result[Void]
  told: Optional[String] = none
  if not message.strip.empty?
    told = some(message)
  end

  # An unknown session is told before an unknown form.
  _ = try Sessions.snapshot(sessions, session)
  settle(sessions, session, form, Protocol.AnswerQuestion(dismiss: some(true), message: told))
end

private

def prefix_of(session: String) -> String = "frm_#{session}_"

def settle(
  sessions: Sessions.Sessions,
  session: String,
  form: String,
  request: Protocol.AnswerQuestion,
) -> Result[Void]
  prefix = prefix_of(session)
  return error("no form #{form}", kind: Protocol.KIND_QUESTION_NOT_FOUND) if not form.start_with?(prefix)

  # The decoder holds the limits of what `/v1` takes.
  checked = try Protocol.decode_answer_question(Protocol.encode_answer_question(request))
  Sessions.answer_question(sessions, session, form.slice(prefix.length, form.length - prefix.length), checked)
end

def encode_field(index: Int, question: Protocol.Question) -> String
  type = "string"
  if question.multiple
    type = "multiselect"
  end

  options = question.options.map do |option|
    label = Wire.quoted(option.label)
    "{\"value\":#{label},\"label\":#{label},\"description\":#{Wire.quoted(option.description)}}"
  end

  head = "{\"key\":\"q#{index}\",\"title\":#{Wire.quoted(question.header)}"
  head = "#{head},\"description\":#{Wire.quoted(question.question)},\"type\":\"#{type}\""
  "#{head},\"options\":[#{options.join(",")}],\"custom\":true}"
end

def encode_answers(questions: List[Protocol.Question], answers: List[List[String]]) -> List[String]
  fields: List[String] = []
  for i in 0...answers.size
    next if answers[i].empty? or i >= questions.size

    value = Wire.quoted(answers[i][0])
    if questions[i].multiple
      value = JSON.encode(answers[i])
    end

    fields = fields.push("\"q#{i}\":#{value}")
  end

  fields
end

def answer_of(body: String) -> Result[Map[String, JSON.Value]]
  parsed = JSON.parse(body)
  return error("Expected a valid JSON body", kind: Protocol.KIND_INVALID) if not parsed.ok?

  case JSON.get(parsed.unwrap!, "answer")
    ok(value) ->
      case JSON.node(value)
        JSON.Node.Object(fields) -> ok(fields)
        _ -> error("Expected object\n  at [\"answer\"]", kind: Protocol.KIND_INVALID)
      end

    error(_) -> error("Missing key\n  at [\"answer\"]", kind: Protocol.KIND_INVALID)
  end
end

def answers_of(questions: List[Protocol.Question], given: Map[String, JSON.Value]) -> Result[List[List[String]]]
  keys = (0...questions.size).to_a.map { |i| "q#{i}" }
  for key in given.keys
    return error("Unknown form field: #{key}", kind: KIND_INVALID_ANSWER) if not keys.include?(key)
  end

  answers: List[List[String]] = []
  for i in 0...questions.size
    picked: List[String] = []
    case given.get(keys[i])
      some(value) -> picked = try picked_of(keys[i], questions[i].multiple, value)
      none -> nil
    end

    answers = answers.push(picked)
  end

  ok(answers)
end

# Blank text is no answer.
def picked_of(key: String, multiple: Bool, value: JSON.Value) -> Result[List[String]]
  texts: List[String] = []
  if multiple
    case JSON.decode(value, List[String])
      ok(several) -> texts = several
      error(_) -> return error("Expected string array for form field: #{key}", kind: KIND_INVALID_ANSWER)
    end
  else
    case JSON.string(value)
      ok(one) -> texts = [one]
      error(_) -> return error("Expected string for form field: #{key}", kind: KIND_INVALID_ANSWER)
    end
  end

  ok(texts.select { |text| not text.strip.empty? })
end
