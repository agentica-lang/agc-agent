## What `-p --json` writes on stdout, one JSON object per line: `session` once the session is open, `result` when the
## run ends. Pure.

import Protocol from "pkg/protocol/protocol"

## The calls of the session itself in the turn: their tokens summed, `context` the last one's, `cost` the turn's in
## USD (none without prices). `output` counts the calls that report their own output.
struct Usage
  input: Int = 0
  output: Int = 0
  cache_read: Int = 0
  cache_write: Int = 0
  context: Int = 0
  cost: Optional[Float] = none
end

## What the run saw of its turn: `answer` is the text after the turn's last tool call of its own.
struct Outcome
  turn_id: Optional[String] = none
  stop_reason: Optional[String] = none
  answer: String = ""
  usage: Usage
  error: Optional[Protocol.Failure] = none
end

def empty() -> Outcome = Outcome(usage: Usage())

def session_line(session: String) -> String = JSON.encode(SessionLine(session: session))

## `stop_reason` is none when the turn did not end while the client watched it (a failed send, a second Ctrl+C).
def result_line(session: String, outcome: Outcome, exit: Int) -> String
  line = ResultLine(
    session: session,
    turn_id: outcome.turn_id,
    stop_reason: outcome.stop_reason,
    answer: outcome.answer,
    usage: outcome.usage,
    error: outcome.error,
    exit: exit,
  )

  JSON.encode(line)
end

## The outcome after `event`; a turn that starts begins a new one.
def seen(outcome: Outcome, event: Protocol.Event) -> Outcome
  case event
    Protocol.Event.TurnStarted(started) -> empty().with(turn_id: some(started.turn_id))
    Protocol.Event.TextDelta(delta) -> outcome.with(answer: outcome.answer + delta.text)
    Protocol.Event.ToolStarted(tool) if tool.session.none? -> outcome.with(answer: "")
    Protocol.Event.Usage(usage) if usage.session.none? -> outcome.with(usage: added(outcome.usage, usage))
    Protocol.Event.Error(failure) -> outcome.with(error: some(failure))
    Protocol.Event.TurnFinished(finished) ->
      outcome.with(turn_id: some(finished.turn_id), stop_reason: some(Protocol.stop_reason_name(finished.stop_reason)))
    _ -> outcome
  end
end

private

struct SessionLine
  type: String = "session"
  session: String
end

struct ResultLine
  type: String = "result"
  session: String
  turn_id: Optional[String]
  stop_reason: Optional[String]
  answer: String
  usage: Usage
  error: Optional[Protocol.Failure]
  exit: Int
end

def added(sum: Usage, call: Protocol.Usage) -> Usage
  Usage(
    input: sum.input + call.input,
    output: sum.output + call.call_output.unwrap_or(0),
    cache_read: sum.cache_read + call.cache_read,
    cache_write: sum.cache_write + call.cache_write,
    context: call.context,
    cost: call.turn_cost,
  )
end
