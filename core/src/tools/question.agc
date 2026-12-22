## `question`: the model asks the user, and the turn waits for the answer. The agent runs it through the session
## (`Agent.Link.ask`), which has the clients.

import Protocol from "pkg/protocol/protocol"
import Spec from "spec"

NAME = "question"
MAX_QUESTIONS = 10
MAX_OPTIONS = 20
MAX_LABEL = 200
MAX_TEXT = 2000

struct OptionArgs
  label: String
  description: Optional[String] = none
end

struct AskArgs
  question: String
  header: String
  options: Optional[List[OptionArgs]] = none
  multiple: Optional[Bool] = none
end

struct QuestionArgs
  questions: List[AskArgs]
end

## What came back: the answers, one list for each question, or why nobody answers.
enum Reply
  Answered(List[List[String]])
  Declined(String)
end

def tool() -> Spec.Tool
  Spec.Tool(
    name: NAME,
    description: (
      "Ask the user, and wait for the answer: a preference, an instruction that is not clear, or a decision that is " +
      "theirs. Do not ask what you can find out yourself. `header` is a very short label (at most 30 characters). " +
      "Give each question `options` with a `label` of 1 to 5 words and a `description`; the user can always type " +
      "another answer, so add no option for that, and leave `options` out for free text. `multiple` lets the user " +
      "pick several. If you recommend an option, put it first and end its label with \"(Recommended)\"."
    ),
    input_schema: JSON.schema(QuestionArgs),
    asks: false,
    run: ->(_ctx: Spec.Context, _input: JSON.Value) { error("nobody can be asked here") },
    target: &target,
  )
end

## The questions of a call, checked and with their texts stripped.
def questions(input: JSON.Value) -> Result[List[Protocol.Question]]
  args = try Spec.args(input, QuestionArgs.codec)
  return error("questions is empty") if args.questions.empty?
  return error("at most #{MAX_QUESTIONS} questions") if args.questions.size > MAX_QUESTIONS

  asked: List[Protocol.Question] = []
  for each in args.questions
    options = each.options.unwrap_or([])
    return error("at most #{MAX_OPTIONS} options") if options.size > MAX_OPTIONS

    listed: List[Protocol.QuestionOption] = []
    for option in options
      label = try checked("label", option.label, MAX_LABEL)
      return error("two options have the label #{label}") if listed.any? { |o| o.label == label }

      about = option.description.unwrap_or("").strip
      return error("a description is over #{MAX_TEXT} characters") if about.length > MAX_TEXT

      listed = listed.push(Protocol.QuestionOption(label: label, description: about))
    end

    asked = asked.push(
      Protocol.Question(
        question: try checked("question", each.question, MAX_TEXT),
        header: try checked("header", each.header, MAX_LABEL),
        options: listed,
        multiple: each.multiple.unwrap_or(false),
      ),
    )
  end

  ok(asked)
end

## The answers as the model reads them.
def told(asked: List[Protocol.Question], answers: List[List[String]]) -> String
  pairs = (0...asked.size).map do |i|
    answer = "Unanswered"
    if not answers[i].empty?
      answer = answers[i].join(", ")
    end

    "\"#{asked[i].question}\"=\"#{answer}\""
  end

  "User has answered your questions: #{pairs.join(", ")}. You can now continue with the user's answers in mind."
end

private

def target(_ctx: Spec.Context, input: JSON.Value) -> Result[String]
  asked = try questions(input)
  return ok(asked[0].question) if asked.size == 1

  ok("#{asked.size} questions")
end

def checked(field: String, text: String, max: Int) -> Result[String]
  stripped = text.strip
  return error("a #{field} is empty") if stripped.empty?
  return error("a #{field} is over #{max} characters") if stripped.length > max

  ok(stripped)
end
