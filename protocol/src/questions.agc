## The questions the model asks the user (the tool `question`), and the answers.

import Kinds from "kinds"
import Wire from "wire"

## The most characters that the answers of one request, or its `message`, have together.
MAX_ANSWER = 100_000

struct QuestionOption
  label: String
  description: String = ""
end

## `header` is a short label. Without `options` the answer is free text, which every question takes beside its options.
## `multiple` lets the user pick more than one.
struct Question
  question: String
  header: String
  options: List[QuestionOption] = []
  multiple: Bool = false
end

## The turn waits, with no time limit, until a client answers or dismisses the questions or the turn stops.
struct QuestionAsked
  question_id: String
  call_id: String
  questions: List[Question]
end

## `POST /v1/sessions/ID/questions/QID`: either `answers`, one list for each question in order (empty for one that is
## left unanswered), or `dismiss`. A dismissal stops the turn, unless `message` tells the model why nobody answers: it
## then goes on.
struct AnswerQuestion
  answers: Optional[List[List[String]]] = none
  dismiss: Optional[Bool] = none
  message: Optional[String] = none
end

def encode_answer_question(request: AnswerQuestion) -> String = JSON.encode(request)

def decode_answer_question(text: String) -> Result[AnswerQuestion]
  request = try Wire.decode_strict(text, AnswerQuestion.codec)
  dismissed = request.dismiss.unwrap_or(false)
  return error("give either answers or dismiss: true", kind: Kinds.KIND_INVALID) if request.answers.some? == dismissed

  return error("message comes with dismiss: true", kind: Kinds.KIND_INVALID) if request.message.some? and not dismissed

  try Wire.non_empty_if_present("message", request.message)
  if request.message.unwrap_or("").length > MAX_ANSWER
    return error("message is over #{MAX_ANSWER} characters", kind: Kinds.KIND_INVALID)
  end

  ok(request)
end

## Why `answers` do not answer `questions`; none when they do.
def answers_problem(questions: List[Question], answers: List[List[String]]) -> Optional[String]
  if answers.size != questions.size
    return some("#{questions.size} questions need as many answers, not #{answers.size}")
  end

  size = answers.map { |given| given.map { |text| text.length }.sum }.sum
  return some("the answers are over #{MAX_ANSWER} characters") if size > MAX_ANSWER

  for i in 0...questions.size
    return some("question #{i + 1} takes one answer") if answers[i].size > 1 and not questions[i].multiple
    return some("question #{i + 1} has an empty answer") if answers[i].any? { |text| text.strip.empty? }
  end

  none
end
