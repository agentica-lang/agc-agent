import Protocol from "pkg/protocol/protocol"
import H from "support/harness"

# Each `usage` has the call's input and cache counts, their sum as the context, the session's output so far, which
# goes on after a restart, and the model's window, and how long its output took (the tool call of the first counts).
# The session keeps the last one for a client that attaches later.
def test_usage_sums_the_output_of_the_session() -> Result[Void]
  setup = H.Setup(replies: ["write_file.sse", "text.sse", "text_cached.sse", "text.sse"])
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(usages(a.seen), ["100 20 0 0 100", "22 31 0 0 22", "30 38 120 0 150"])
    try Test.eq(timings(a.seen), [some(true), some(true), some(true)])
    try Test.eq(phases(a.seen), ["some(true) none true", "some(true) none true", "some(true) none true"])
    last = (try H.session(h, id)).usage
    try Test.eq(
      last.map { |u| "#{u.input} #{u.output} #{u.call_output} #{u.cache_read} #{u.window}" },
      some("30 38 some(7) 120 some(1000000)"),
    )

    H.restarted(h, setup, "") do |r|
      try Test.eq((try H.session(r, id)).usage, last)
      b = try H.subscribe(r, id)
      _ = try H.send(r, id, "Once more.")
      b = try H.until(b, Protocol.EventKind.TurnFinished)
      H.close(b)
      Test.eq(usages(b.seen), ["22 49 0 0 22"])
    end
  end
end

# A call that streams thinking and then answers times both: `reasoning_ms` to its first answer piece, and an
# `answer_ms` from there; the next call, text only, has no reasoning time.
def test_usage_times_the_thinking_of_a_call() -> Result[Void]
  setup = H.Setup(replies: ["think_read.sse", "text_length.sse"])
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Read missing.txt.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    Test.eq(phases(a.seen), ["some(true) some(true) true", "some(true) none true"])
  end
end

# What a prompt cache needs: the system prompt and the tools are the same bytes on every call of a session, across
# turns, tool rounds and a restart (after which AGENTS.md changed), and the system prompt comes first.
def test_the_prompt_prefix_is_the_same_on_every_call() -> Result[Void]
  setup = H.Setup(replies: ["write_file.sse", "text.sse", "text.sse", "text.sse"])
  H.using(setup) do |h|
    try File.write_text("#{h.work}/AGENTS.md", "Use tabs.\n")
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    _ = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.send(h, id, "Again.")
    _ = try H.idle(h, id)
    try File.write_text("#{h.work}/AGENTS.md", "Use spaces.\n")
    H.restarted(h, setup, "") do |r|
      _ = try H.send(r, id, "Once more.")
      _ = try H.idle(r, id)
      prefixes: List[String] = []
      for _i in 1..4
        body = try JSON.parse((try H.next_request(r)).body)
        system = try JSON.at(try JSON.get(body, "messages"), 0)
        try Test.eq(JSON.get(system, "role"), ok(JSON.from("system")))
        try Test.assert(JSON.encode(system).include?("Use tabs."), "no AGENTS.md in the system prompt")
        prefixes = prefixes.push("#{JSON.encode(system)}\n#{JSON.encode(try JSON.get(body, "tools"))}")
      end

      Test.eq(prefixes.uniq.size, 1)
    end
  end
end

private

def usages(seen: List[H.Seen]) -> List[String]
  counts: List[String] = []
  for s in seen
    case s.event
      Protocol.Event.Usage(u) ->
        counts = counts.push("#{u.input} #{u.output} #{u.cache_read} #{u.cache_write} #{u.context}")
      _ -> nil
    end
  end

  counts
end

# Whether each `usage` has a time of answer and of reasoning that is not negative, and whether neither outlasts
# the whole output nor together do: the tool call counts as an answer piece, and none of these calls streamed thinking.
def phases(seen: List[H.Seen]) -> List[String]
  found: List[String] = []
  for s in seen
    case s.event
      Protocol.Event.Usage(u) ->
        whole = u.output_ms.unwrap_or(-1)
        answer = u.answer_ms.unwrap_or(0)
        reasoning = u.reasoning_ms.unwrap_or(0)
        within = whole < 0 or (answer <= whole and reasoning <= whole and answer + reasoning <= whole)
        found = found.push("#{u.answer_ms.map { |ms| ms >= 0 }} #{u.reasoning_ms.map { |ms| ms >= 0 }} #{within}")
      _ -> nil
    end
  end

  found
end

# Whether each `usage` has a time of output that is not negative.
def timings(seen: List[H.Seen]) -> List[Optional[Bool]]
  found: List[Optional[Bool]] = []
  for s in seen
    case s.event
      Protocol.Event.Usage(u) -> found = found.push(u.output_ms.map { |ms| ms >= 0 })
      _ -> nil
    end
  end

  found
end
