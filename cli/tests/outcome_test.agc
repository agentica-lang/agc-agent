# The outcome of a one-shot run, folded from the events: the usage of the session's own calls only.

import Protocol from "pkg/protocol/protocol"
import Outcome from "../src/outcome"

def test_the_usage_sums_the_own_calls_of_the_turn() -> Result[Void]
  own = Protocol.Usage(input: 100, output: 7, cache_read: 50, cache_write: 5, context: 155, call_output: some(7))
  child = own.with(session: some("s2"))
  last = own.with(input: 20, output: 10, context: 180, call_output: some(3), turn_cost: some(0.5))
  events = [
    Protocol.Event.TurnStarted(Protocol.TurnStarted(turn_id: "t1")),
    Protocol.Event.Usage(own),
    Protocol.Event.Usage(child),
    Protocol.Event.Usage(last),
  ]

  outcome = Outcome.empty()
  for event in events
    outcome = Outcome.seen(outcome, event)
  end

  usage = Outcome.Usage(input: 120, output: 10, cache_read: 100, cache_write: 10, context: 180, cost: some(0.5))
  Test.eq(outcome.usage, usage)
end
