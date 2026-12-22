## The questions that a turn asks the user (the tool `question`): they wait, with no time limit, for a client's answer or
## the end of the turn.

import Actor from "std/actor"
import Protocol from "pkg/protocol/protocol"
import Question from "../tools/question"
import Session from "state"
import Stream from "stream"

struct Outcome
  state: Session.State
  ## The questions were dismissed, so their turn stops.
  stops: Bool = false
end

## Whether the model of `setup` may ask: a subagent has no user, so it says what it needs in its answer.
def shown(setup: Session.Setup) -> Fn[String, Bool]
  asks = setup.questions and setup.parent.none? and setup.parent_at.none?
  ->(tool: String) { (tool != Question.NAME or asks) and setup.shows.map { |shows| shows.call(tool) }.unwrap_or(true) }
end

## Asks from the turn's task, and waits.
def wait(
  address: Address[Session.Msg],
  turn_id: String,
  call_id: String,
  questions: List[Protocol.Question],
) -> Question.Reply
  reply: Channel[Question.Reply] = Channel.new(1)
  gone = Question.Reply.Declined("the session ended")
  asked = Actor.cast(address, Session.Msg.AskUser(turn_id, call_id, questions, reply), Session.CALL_MS)
  return gone if not asked.ok?

  while true
    case reply.recv(1000)
      ok(answer) -> return answer
      error(_) if reply.closed? -> return gone
      # A session that is only busy still holds the questions.
      error(_) ->
        case Actor.cast(address, Session.Msg.Expire(turn_id), Session.CALL_MS)
          error(e) if e.kind != "channel.timeout" -> return gone
          _ -> next
        end
    end
  end

  gone
end

def ask(
  state: Session.State,
  call_id: String,
  questions: List[Protocol.Question],
  reply: Channel[Question.Reply],
) -> Session.State
  number = state.asked + 1
  request = Protocol.QuestionAsked(question_id: "q#{number}", call_id: call_id, questions: questions)
  next_state = state.with(
    asked: number,
    questions: state.questions.push(Session.Asking(request: request, reply: reply)),
  )

  Stream.emit(next_state, Protocol.Event.QuestionAsked(request))
end

## A client's answer or dismissal; one that does not fit the questions changes nothing.
def answered(
  state: Session.State,
  question_id: String,
  request: Protocol.AnswerQuestion,
  reply: Actor.Reply[Result[Void]],
) -> Outcome
  case state.questions.find { |one| one.request.question_id == question_id }
    error(_) ->
      kind = Protocol.KIND_QUESTION_NOT_FOUND
      if (1..state.asked).any? { |number| "q#{number}" == question_id }
        kind = Protocol.KIND_QUESTION_RESOLVED
      end

      Actor.reply(reply, error("question #{question_id} is not waiting", kind: kind))
      Outcome(state: state)
    ok(waiting) ->
      problem = (
        request.answers
          .map { |given| Protocol.answers_problem(waiting.request.questions, given) }
          .unwrap_or(none)
      )

      for text in option_list(problem)
        Actor.reply(reply, error(text, kind: Protocol.KIND_INVALID))
        return Outcome(state: state)
      end

      told = request.message.map { |text| Question.Reply.Declined(text) }
      for given in option_list(request.answers)
        told = some(Question.Reply.Answered(given))
      end

      for answer in option_list(told)
        _ = waiting.reply.send(answer, 0)
      end

      Actor.reply(reply, ok())
      done = resolved(state, question_id, Protocol.ApprovalSource.Client, request.answers)
      Outcome(state: done, stops: told.none?)
  end
end

## The questions end with their turn.
def closed(state: Session.State) -> Session.State
  out = state
  for waiting in state.questions
    out = resolved(out, waiting.request.question_id, Protocol.ApprovalSource.Stop, none)
  end

  out
end

def resolved(
  state: Session.State,
  question_id: String,
  source: Protocol.ApprovalSource,
  answers: Optional[List[List[String]]],
) -> Session.State
  rest = state.with(questions: state.questions.select { |one| one.request.question_id != question_id })
  done = Protocol.QuestionResolved(question_id: question_id, source: source, answers: answers)
  Stream.emit(rest, Protocol.Event.QuestionResolved(done))
end

private

def option_list[T](value: Optional[T]) -> List[T]
  case value
    some(item) -> [item]
    none -> []
  end
end
