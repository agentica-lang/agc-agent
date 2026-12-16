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

# A turn that fails after the model streamed text keeps it the same way: it stays in the history and the file, before
# the `error` end of the turn, and the next call carries it as the model's own message (one assistant message, none
# broken or twice).
def test_a_failed_turn_keeps_the_text_it_streamed() -> Result[Void]
  setup = H.Setup(replies: ["stream_overflow_after_text.sse", "text.sse"])
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Tell me.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(H.stop_reason(a), "error")
    failed = try H.idle(h, id)
    try Test.eq(shape(failed.history), ["user Tell me.", "assistant Hello", "stop error"])
    H.restarted(h, setup, "") do |r|
      try Test.eq((try H.session(r, id)).history, failed.history)
      _ = try H.send(r, id, "Again.")
      _ = try H.idle(r, id)
      asked = try H.request_messages(r, 2)
      roles = asked.map { |m| JSON.encode(JSON.get(m, "role").unwrap_or(JSON.null())) }
      try Test.eq(roles, ["\"system\"", "\"user\"", "\"assistant\"", "\"user\""])
      Test.eq(JSON.get(asked[2], "content"), ok(JSON.from("Hello")))
    end
  end
end

# The kept text is an ordinary message of the branch: the history folds over it (the summary request reads it),
# the tree
# lists it, and a branch back to the message before it takes it out of the history and the file, a fork after it
# keeps it.
def test_the_kept_text_compacts_and_rewinds_like_any_message() -> Result[Void]
  setup = H.Setup(replies: ["text.sse@part", "text.sse", "summary.sse", "text.sse"])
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
    nodes = (try Protocol.decode_session_tree((try H.get(h, Protocol.tree_path(id))).text)).nodes
    forked = try Protocol.decode_branched(
      (try H.post(h, Protocol.fork_path(id), Protocol.encode_fork(Protocol.Fork(entry: none)))).text,
    )

    try Test.eq(nodes.map { |n| n.answer }, [kept])
    try Test.eq((try H.session(h, forked.id)).history.map { |m| m.text }, ["Tell me.", kept, ""])
    _ = try H.send(h, id, "Next.")
    _ = try H.idle(h, id)
    folded = try H.post(h, Protocol.compact_path(id), "")
    try Test.eq(Protocol.decode_compacted(folded.text), ok(Protocol.Compacted(compacted: true)))
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    asked = try JSON.list(try JSON.get(try JSON.parse((try H.next_request(h)).body), "messages"))
    try Test.assert(JSON.encode(asked[1]).include?(kept), "the summary request does not carry the kept text")
    _ = try H.send(h, id, "After.")
    after = try H.idle(h, id)
    try Test.eq(after.history.select { |m| m.stop.some? }.size, 1)
    _ = try H.post(h, Protocol.branch_path(id), Protocol.encode_branch(Protocol.Branch(entry: nodes[0].id)))
    Test.eq((try H.session(h, id)).history.map { |m| m.text }, [])
  end
end

# A stop while the call waits to be tried again (the model answered 500 and there is no reply left) has no text to
# keep: the history is the message and the stop.
def test_a_stop_during_the_retry_of_a_call_keeps_nothing() -> Result[Void]
  H.using(H.Setup(replies: [])) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Tell me.")
    _ = try H.next_request(h)
    _ = try H.post(h, Protocol.stop_path(id), "")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    Test.eq(shape((try H.idle(h, id)).history), ["user Tell me.", "stop cancelled"])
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
