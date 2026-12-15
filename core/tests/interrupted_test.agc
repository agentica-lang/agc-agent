import Protocol from "pkg/protocol/protocol"
import H from "support/harness"

# A turn that is stopped keeps the text its model had streamed: clients draw it before the stop, it is in the session
# file (so a restart gives it back), and the next call of the model sees it as its own message, with no tool call or
# thinking of the cut round.
def test_a_stopped_turn_keeps_the_text_it_streamed() -> Result[Void]
  setup = H.Setup(replies: ["text.sse@part", "text.sse"])
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Tell me.")
    a = try H.until(try H.until(a, Protocol.EventKind.TextDelta), Protocol.EventKind.TextDelta)
    _ = try H.post(h, Protocol.stop_path(id), "")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    H.release(h)
    stopped = try H.idle(h, id)
    kept = stopped.history[1].text
    try Test.assert(kept.start_with?("Hello!"), "kept #{kept}")
    try Test.eq(shape(stopped.history), ["user Tell me.", "assistant #{kept}", "stop cancelled"])
    H.restarted(h, setup, "") do |r|
      try Test.eq((try H.session(r, id)).history, stopped.history)
      _ = try H.send(r, id, "Again.")
      _ = try H.idle(r, id)
      asked = try H.request_messages(r, 2)
      roles = asked.map { |m| JSON.encode(JSON.get(m, "role").unwrap_or(JSON.null())) }
      try Test.eq(roles, ["\"system\"", "\"user\"", "\"assistant\"", "\"user\""])
      Test.eq(JSON.get(asked[2], "content"), ok(JSON.from(kept)))
    end
  end
end

def shape(history: List[Protocol.Message]) -> List[String]
  history.map { |m|
    case m.stop
      some(finished) -> "stop #{Protocol.stop_reason_name(finished.stop_reason)}"
      none -> "#{m.role.name.downcase} #{m.text}"
    end
  }
end
