## What `-p --json` writes on stdout, one JSON object per line: `session` once the session is open, `result` when the
## run ends, also when it fails before the session opens (`reported`, the one part that writes); `accepted`
## instead of `result` when `--detach` sent the task (a failed send still ends with `result`).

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
    session: named(session),
    turn_id: outcome.turn_id,
    stop_reason: outcome.stop_reason,
    answer: outcome.answer,
    usage: outcome.usage,
    error: outcome.error,
    exit: exit,
  )

  JSON.encode(line)
end

## `result`, after its failure writes the result line of a run that has no session yet when `json` is on.
def reported[T](result: Result[T], json: Bool) -> Result[T]
  case result
    ok(_) -> result
    error(e) if json ->
      failure = Protocol.Failure(kind: e.kind, message: e.message)
      puts(result_line("", empty().with(error: some(failure)), 1))
      IO.flush()
      result
    error(_) -> result
  end
end

## The answer of `--detach`: the turn that took the task, and the id of the message when it was queued into a running
## turn.
def accepted_line(session: String, accepted: Protocol.MessageAccepted) -> String
  JSON.encode(AcceptedLine(session: session, turn_id: accepted.turn_id, message_id: accepted.message_id))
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

struct AcceptedLine
  type: String = "accepted"
  session: String
  turn_id: String
  message_id: Optional[String]
end

struct ResultLine
  type: String = "result"
  session: Optional[String]
  turn_id: Optional[String]
  stop_reason: Optional[String]
  answer: String
  usage: Usage
  error: Optional[Protocol.Failure]
  exit: Int
end

def named(session: String) -> Optional[String]
  return none if session.empty?

  some(session)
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
