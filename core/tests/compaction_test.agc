import LLM from "pkg/llm/llm"
import Protocol from "pkg/protocol/protocol"
import Logger from "std/logger"
import Agent from "../src/agent/agent"
import Compaction from "../src/agent/compaction"
import Store from "../src/session/store"
import Todos from "../src/tools/todos"
import Fake from "support/fake_llm"
import H from "support/harness"

# The window comes from llama-server's `/props` (120 tokens). The tool round of the second turn reaches 100 tokens,
# past 80 per cent: the compaction model summarizes what lies between the first task and the running turn, and the
# next call carries the first task, the summary and the running turn after the same system prompt and tools. The
# event ids go on, and a restart keeps the compacted history; there `/props` fails and `GET /models` gives the window.
def test_past_the_window_the_history_is_compacted_and_keeps_the_first_task() -> Result[Void]
  replies = [
    "props_small.json",
    "text.sse",
    "write_file.sse",
    "summary.sse",
    "text.sse",
    "404:not_found.json",
    "models_small.json",
    "text.sse",
  ]

  setup = H.Setup(replies: replies, context_window: 0, compact_model: "cheap", props: true, compact_percent: 80)
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Write hello.txt.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(a.seen.map { |s| s.id }, (1..a.seen.size).map { |n| Protocol.format_event_id(n) })
    try Test.eq(H.stop_reason(a), "end_turn")
    folds = compacted(a.seen)
    try Test.eq(folds.size, 1)
    try Test.eq(folds[0].reason, "auto")
    try Test.eq(folds[0].from, 1)
    try Test.assert(folds[0].text.include?("The user said hello"), "no summary: #{folds[0].text}")
    # The fold lands between the call that crossed the limit and the next call's answer, not anywhere else.
    kinds = a.seen.map { |s| Protocol.event_kind(s.event) }
    at = kinds.find_index { |kind| kind == Protocol.EventKind.CompactionFinished }.unwrap!
    try Test.eq(kinds[at - 1], Protocol.EventKind.ToolFinished)
    try Test.eq(kinds[at + 1], Protocol.EventKind.TextDelta)
    props = try H.next_request(h)
    try Test.eq([props.method, props.path], ["GET", "/props"])
    first = try body(h)
    _ = try body(h)
    summary_request = try body(h)
    after = try body(h)
    try Test.eq(string(summary_request, "model"), "cheap")
    asked = try JSON.list(try JSON.get(summary_request, "messages"))
    try Test.eq(asked.map { |m| string(m, "role") }, ["system", "user"])
    try Test.eq(transcript(asked[1]), ["assistant text"])
    try Test.eq(JSON.get(summary_request, "tools").ok?, false)
    try Test.eq(roles(after), ["system", "user", "assistant", "user", "assistant", "tool"])
    try Test.eq(prefix(after), prefix(first))
    try Test.eq(contents(after).take(4).drop(1), ["Say hello.", summary(), "Write hello.txt."])
    shown = H.said((try H.session(h, id)).history)
    try Test.eq(shown.map { |m| Protocol.role_name(m.role) }, ["user", "assistant", "user", "assistant"])
    try Test.assert(not shown[3].text.include?("Summary"), "the summary is shown as an answer")
    last = (try H.session(h, id)).last_event_id
    H.restarted(h, setup, "") do |r|
      b = try H.subscribe(r, id, some(last))
      _ = try H.send(r, id, "Again.")
      b = try H.until(b, Protocol.EventKind.TurnFinished)
      H.close(b)
      try Test.eq(b.seen.first.id, Protocol.format_event_id(last + 1))
      try Test.eq(failures(b.seen), [])
      try Test.eq((try H.next_request(r)).path, "/props")
      try Test.eq((try H.next_request(r)).path, "/v1/models")
      again = try body(r)
      try Test.eq(roles(again), ["system", "user", "assistant", "user", "assistant", "tool", "assistant", "user"])
      try Test.eq(prefix(again), prefix(first))
      Test.eq(contents(again).take(3).drop(1), ["Say hello.", summary()])
    end
  end
end

# A compact a client sends folds now and tells the subscribers with a `compaction_finished` event (reason
# `manual`), so a client that only watches the stream sees that the history changed; the event comes right
# after the last finished turn, before the compact's answer. On a fresh session it folds nothing
# (`compacted: false`) and emits nothing: the one fold at the end is the only event. Every outcome is also
# logged, which a temporary handler captures here: nothing, refused (an unknown session), and the fold.
def test_a_manual_compact_emits_compaction_finished() -> Result[Void]
  replies = ["text.sse", "text.sse", "summary.sse"]
  H.using(H.Setup(replies: replies)) do |h|
    logged: ATS[String, String] = ATS.new()
    _ = Logger.attach(
      "compact-log-test",
      Logger.Level.Info,
      ->(event: Logger.Event) {
        if event.message.include?("compact")
          ATS.put(logged, "all", "#{ATS.get(logged, "all").unwrap_or("")}\n#{event.message}")
        end
      },
    )

    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    fresh = try H.post(h, Protocol.compact_path(id), "")
    try Test.eq((try Protocol.decode_compacted(fresh.text)).compacted, false)
    gone = try H.post(h, Protocol.compact_path("s999-nope"), "")
    try Test.eq(gone.status, 404)

    _ = try H.send(h, id, "Say hello.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "And again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)

    answer = try H.post(h, Protocol.compact_path(id), "")
    try Test.eq(answer.status, 200)
    try Test.eq((try Protocol.decode_compacted(answer.text)).compacted, true)
    a = try H.until(a, Protocol.EventKind.CompactionFinished)
    H.close(a)
    _ = Logger.detach("compact-log-test")
    lines = ATS.get(logged, "all").unwrap_or("")
    try Test.assert(lines.include?("compact of session #{id}: nothing to fold"), "no nothing line: #{lines}")
    try Test.assert(lines.include?("compact of session s999-nope refused:"), "no refused line: #{lines}")
    try Test.assert(lines.include?("session #{id} compacted messages 1 to"), "no fold line: #{lines}")
    try Test.assert(lines.include?("(manual)"), "no manual line: #{lines}")
    try Test.eq(Protocol.event_kind(a.seen.last.event), Protocol.EventKind.CompactionFinished)
    try Test.eq(Protocol.event_kind(a.seen[a.seen.size - 2].event), Protocol.EventKind.TurnFinished)
    folds = compacted(a.seen)
    try Test.eq(folds.size, 1)
    try Test.eq(folds[0].reason, "manual")
    Test.assert(folds[0].text.include?("The user said hello"), "no summary: #{folds[0].text}")
  end
end

# On the Responses format the summary request keeps nothing on the API side either: `store: false`, and the
# reasoning asked back encrypted.
def test_the_summary_request_on_the_responses_format_stores_nothing() -> Result[Void]
  replies = ["text.sse", "write_file.sse", "summary.sse", "text.sse"]
  H.using(H.Setup(api: "openai_responses", replies: replies, context_window: 120, compact_percent: 80)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Write hello.txt.")
    a = try H.until(a.with(seen: []), Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq([H.stop_reason(a), failures(a.seen).join(",")], ["end_turn", ""])
    _ = try body(h)
    _ = try body(h)
    summary_request = try body(h)
    try Test.eq(string(summary_request, "instructions"), Compaction.SYSTEM)
    try Test.eq(JSON.get(summary_request, "store"), ok(JSON.from(false)))
    Test.eq(JSON.get(summary_request, "include"), ok(JSON.from(["reasoning.encrypted_content"])))
  end
end

# The last call of a turn left the context past the limit: the next turn compacts before its first call. The summary
# folds several messages, tool calls and results among them (as JSON data), and the answer of the turn is still shown.
def test_a_turn_compacts_at_its_start() -> Result[Void]
  replies = ["write_file.sse", "text.sse", "text_cached.sse", "summary.sse", "text.sse"]
  H.using(H.Setup(replies: replies, context_window: 120)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Hi again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Go on.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    _ = try H.next_request(h)
    tool_output = string((try JSON.list(try JSON.get(try body(h), "messages"))).last, "content")
    _ = try H.next_request(h)
    summary_request = try body(h)
    try Test.eq(JSON.get(summary_request, "max_tokens"), ok(JSON.from(16_384)))
    asked = try JSON.list(try JSON.get(summary_request, "messages"))
    items = try JSON.list(try JSON.parse(string(asked[1], "content")))
    results = items.select { |item| string(item, "type") == "tool_result" }.map { |item| string(item, "content") }
    try Test.assert(not tool_output.empty?, "the tool gave no output")
    try Test.eq(results, [tool_output])
    try Test.eq(
      transcript(asked[1]),
      ["assistant text", "assistant tool_call", "user tool_result", "assistant text", "user text", "assistant text"],
    )

    after = try body(h)
    try Test.eq(JSON.get(after, "max_tokens").ok?, false)
    try Test.eq(roles(after), ["system", "user", "assistant", "user"])
    try Test.eq(contents(after).drop(1), ["Write hello.txt.", summary(), "Go on."])
    shown = H.said((try H.session(h, id)).history)
    try Test.eq(shown.size, 6)
    Test.assert(shown[5].text.start_with?("Hello!"), "the answer of the compacted turn is not shown")
  end
end

# With a fixed `compact_at` the limit is that context, not the window: the window here is a million tokens (95 %
# would be 950000), but the context of 100 tokens past 96 folds the history before the next turn, as above.
def test_a_turn_compacts_at_a_fixed_context_before_the_window_limit() -> Result[Void]
  replies = ["write_file.sse", "text.sse", "text_cached.sse", "summary.sse", "text.sse"]
  H.using(H.Setup(replies: replies, compact_at: 96)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Hi again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Go on.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(failures(a.seen), [])
    _ = try H.next_request(h)
    _ = try body(h)
    _ = try H.next_request(h)
    summary_request = try body(h)
    try Test.eq(JSON.get(summary_request, "max_tokens"), ok(JSON.from(16_384)))
    after = try body(h)
    try Test.eq(roles(after), ["system", "user", "assistant", "user"])
    try Test.eq(contents(after).drop(1), ["Write hello.txt.", summary(), "Go on."])
    shown = H.said((try H.session(h, id)).history)
    Test.assert(shown.last.text.start_with?("Hello!"), "the answer of the compacted turn is not shown")
  end
end

# With no window (`GET /models` gives none) and a fixed `compact_at`, the history still folds past it and no
# `compaction.no_window` error is told: with a fixed context there is compaction.
def test_a_fixed_context_compacts_without_a_window_and_without_the_no_window_error() -> Result[Void]
  replies = ["models_none.json", "write_file.sse", "text.sse", "text_cached.sse", "summary.sse", "text.sse"]
  H.using(H.Setup(replies: replies, context_window: 0, compact_at: 96)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Hi again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Go on.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(failures(a.seen).include?(Compaction.KIND_NO_WINDOW), false)
    _ = try H.next_request(h)
    _ = try H.next_request(h)
    _ = try body(h)
    _ = try H.next_request(h)
    summary_request = try body(h)
    try Test.eq(JSON.get(summary_request, "max_tokens"), ok(JSON.from(16_384)))
    after = try body(h)
    try Test.eq(roles(after), ["system", "user", "assistant", "user"])
    try Test.eq(contents(after).drop(1), ["Write hello.txt.", summary(), "Go on."])
    shown = H.said((try H.session(h, id)).history)
    Test.assert(shown.last.text.start_with?("Hello!"), "the answer of the compacted turn is not shown")
  end
end

# One long turn of tool rounds compacts too: past the limit, its older rounds become the summary, and the last round
# stays whole, its tool call with its result, after a user message that goes on with the task. After a restart the
# history is the same.
def test_the_older_rounds_of_the_running_turn_are_compacted() -> Result[Void]
  replies = ["write_file.sse", "bash_echo.sse", "summary.sse", "text.sse", "text.sse"]
  setup = H.Setup(replies: replies, context_window: 120, compact_percent: 80)
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt, then echo.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a.with(seen: []), Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq([H.stop_reason(a), failures(a.seen).size.to_s], ["end_turn", "0"])
    _ = try body(h)
    _ = try body(h)
    asked = try JSON.list(try JSON.get(try body(h), "messages"))
    try Test.eq(transcript(asked[1]), ["assistant text", "assistant tool_call", "user tool_result"])
    after = try body(h)
    try Test.eq(roles(after), ["system", "user", "assistant", "user", "assistant", "tool"])
    try Test.eq(contents(after).take(4).drop(1), ["Write hello.txt, then echo.", summary(), Compaction.GO_ON])
    try Test.assert(JSON.get(messages(after)[4], "tool_calls").ok?, "the last tool call is not kept")
    full = (try H.session(h, id)).history
    shown = H.said(full)
    try Test.eq(shown.map { |m| Protocol.role_name(m.role) }, ["user", "assistant"])
    # The text of the folded round stays in the answer, as without a compaction.
    try Test.assert(shown[1].text.start_with?("I will write it.\n\nHello!"), "the answer is cut: #{shown[1].text}")
    H.restarted(h, setup, "") do |r|
      try Test.eq((try H.session(r, id)).history, full)
      _ = try H.send(r, id, "Again.")
      _ = try H.idle(r, id)
      again = try body(r)
      Test.eq(contents(again).take(4).drop(1), ["Write hello.txt, then echo.", summary(), Compaction.GO_ON])
    end
  end
end

# A fold that leaves the context past the limit does not fold again in that turn: one summary call, an `error` event,
# and the turn goes on.
def test_a_fold_that_does_not_help_is_not_repeated_in_the_turn() -> Result[Void]
  replies = ["write_file.sse", "bash_echo.sse", "summary.sse", "bash_echo.sse", "text.sse"]
  H.using(H.Setup(replies: replies, context_window: 120, compact_percent: 80)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt, then echo twice.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a.with(seen: []), Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.AllowSession)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq([H.stop_reason(a), failures(a.seen).join(",")], ["end_turn", Compaction.KIND_FAILED])
    bodies: List[JSON.Value] = []
    for _i in 1..5
      bodies = bodies.push(try body(h))
    end

    Test.eq(bodies.select { |b| contents(b).first == Compaction.SYSTEM }.size, 1)
  end
end

# A turn that a restart cuts after a fold of its older rounds keeps their text in its cancelled answer, with the text
# of the round committed after the fold, each once.
def test_a_cut_turn_keeps_the_text_of_its_folded_rounds() -> Result[Void]
  replies = ["write_file.sse", "long_text_then_write.sse", "summary.sse", "write_file.sse", "long_text_then_write.sse"]
  setup = H.Setup(replies: replies, context_window: 120, compact_percent: 80)
  H.using(setup) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write two files twice.")
    for _ in 1..3
      a = try H.until(a.with(seen: []), Protocol.EventKind.ApprovalRequested)
      _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    end

    a = try H.until(a.with(seen: []), Protocol.EventKind.ApprovalRequested)
    H.close(a)
    H.restarted(h, setup, "") do |r|
      shown = H.said((try H.session(r, id)).history)
      long = (0..11).map { |n| "word#{n} " }.join("")
      written = ["I will write it.", long, "I will write it."].join("\n\n")
      Test.eq(shown.map { |m| m.text }, ["Write two files twice.", written])
    end
  end
end

# A turn that folds, then has a round under the limit, folds again when it passes the limit again.
def test_a_turn_folds_again_after_a_round_under_the_limit() -> Result[Void]
  replies = [
    "write_file.sse",
    "bash_echo.sse",
    "summary.sse",
    "bash_echo_small.sse",
    "read_file.sse",
    "summary.sse",
    "text.sse",
  ]

  H.using(H.Setup(replies: replies, context_window: 120, compact_percent: 80)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Write hello.txt, echo twice, then read.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.Allow)
    a = try H.until(a.with(seen: []), Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.AllowSession)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq([H.stop_reason(a), failures(a.seen).join(",")], ["end_turn", ""])
    bodies: List[JSON.Value] = []
    for _i in 1..7
      bodies = bodies.push(try body(h))
    end

    Test.eq(bodies.select { |b| contents(b).first == Compaction.SYSTEM }.size, 2)
  end
end

# When the span takes the task of the running turn, that task goes after the summary, word for word; a later
# compaction folds the summary again.
def test_a_span_into_a_later_turn_keeps_its_task_after_the_summary() -> Result[Void]
  history = [user("first"), said("hi"), user("second"), said("call 1"), result("1"), said("call 2"), result("2")]
  span = try Compaction.span(history).to_result("no span")
  try Test.eq([span.from, span.to], [1, 5])
  folded = Compaction.apply(history, span.with(summary: "S"))
  try Test.eq(
    folded.map { |m| m.content },
    [history[0], said(Compaction.summary_text("S")), history[2], history[5], history[6]].map { |m| m.content },
  )

  try Test.eq(Compaction.span(history.take(5)).map { |c| c.to }, some(2))
  Test.eq(Compaction.span([user("only"), said("call"), result("1")]), none)
end

# Past a fixed `compact_at` the history compacts whatever the window (known or not), unless the fixed context
# passes the window, when the percent of it counts instead; without a fixed context, past the percent of the
# window (95 by default, the one given), and never past a percent while the window is not known.
def test_compaction_is_due_at_a_fixed_context_or_at_the_percent_of_the_window() -> Result[Void]
  by_window = Compaction.Settings(window: 200, model: "m")
  by_percent = Compaction.Settings(window: 200, model: "m", percent: 40)
  fixed = Compaction.Settings(window: 1_000_000, model: "m", compact_at: 400_000)
  past_window = Compaction.Settings(window: 200, model: "m", compact_at: 400)
  unknown = Compaction.Settings(window: -1, model: "m", compact_at: 400_000)
  try Test.eq([Compaction.due?(by_window, 189), Compaction.due?(by_window, 190)], [false, true])
  try Test.eq([Compaction.due?(by_percent, 79), Compaction.due?(by_percent, 80)], [false, true])
  try Test.eq([Compaction.due?(fixed, 399_999), Compaction.due?(fixed, 400_000)], [false, true])
  try Test.eq([Compaction.due?(past_window, 189), Compaction.due?(past_window, 190)], [false, true])
  try Test.eq([Compaction.due?(unknown, 399_999), Compaction.due?(unknown, 400_000)], [false, true])
  Test.eq(Compaction.due?(Compaction.Settings(window: -1, model: "m"), 999_999), false)
end

# On Anthropic the kept round loses its thinking blocks, which were bound to the history the fold replaced: its text
# and tool call stay, a message of thinking alone goes, and the thinking of the first task, before the fold, stays
# (#81). Another API keeps them (the encrypted reasoning of Responses). The session file keeps which.
def test_a_fold_on_anthropic_drops_the_thinking_of_the_kept_messages() -> Result[Void]
  thought = LLM.Block.Thinking(LLM.ThinkingPart(text: "t", replay: some(JSON.from("signed"))))
  call = LLM.Block.ToolUse(LLM.ToolCall(id: "c", name: "read_file", arguments: "{}", input: JSON.object({})))
  thinking = ->(text: String) {
    LLM.Message(role: LLM.Role.Assistant, content: [thought, said(text).content[0], call])
  }

  history = [
    user("first"),
    thinking.call("hi"),
    user("second"),
    thinking.call("one"),
    result("1"),
    thinking.call("two"),
    result("2"),
  ]

  span = try Compaction.span(history).to_result("no span")
  stripped = span.with(summary: "S", strip_thinking: true)
  folded = Compaction.apply(history, stripped)
  try Test.eq(folded[1], said(Compaction.summary_text("S")))
  try Test.eq(folded[3].content, [said("two").content[0], call])
  only = LLM.Message(role: LLM.Role.Assistant, content: [thought])
  try Test.eq(Compaction.without_thinking([only, result("2")]), [result("2")])
  try Test.eq(folded.take(1), history.take(1))
  kept = Compaction.apply(history, span.with(summary: "S"))
  try Test.eq(kept.drop(kept.size - 2), history.drop(history.size - 2))
  file = try Store.create(
    Store.memory(["/memory"]),
    "/memory",
    Store.Header(id: "s", cwd: "/", model: "m", created_ms: 0),
  )

  try Store.append_messages(file, history)
  try Store.append_compaction(file, stripped, [])
  Test.eq((try Store.load(file)).history, folded)
end

# A summary that fails, comes back empty or is cut at the token limit is an `error` event; the turn goes on with its
# history whole and does not
# ask again, and a later turn asks again.
def test_a_failed_or_empty_summary_is_an_error_and_not_asked_again_in_the_turn() -> Result[Void]
  replies = [
    "text.sse",
    "write_file.sse",
    "400:bad_request.json",
    "write_file.sse",
    "text.sse",
    "write_file.sse",
    "summary_empty.sse",
    "text.sse",
    "write_file.sse",
    "summary_length.sse",
    "text.sse",
  ]

  H.using(H.Setup(replies: replies, context_window: 120, compact_percent: 80)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Write hello.txt twice.")
    a = try H.until(a, Protocol.EventKind.ApprovalRequested)
    _ = try H.approve(h, id, (try H.approval(a)).approval_id, Protocol.Decision.AllowSession)
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    try Test.eq(H.stop_reason(a), "end_turn")
    _ = try H.send(h, id, "Once more.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "And again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(H.stop_reason(a), "end_turn")
    try Test.eq(failures(a.seen), [Compaction.KIND_FAILED, Compaction.KIND_FAILED, Compaction.KIND_FAILED])
    bodies: List[JSON.Value] = []
    for _i in 1..11
      bodies = bodies.push(try body(h))
    end

    try Test.eq(bodies.select { |b| contents(b).first == Compaction.SYSTEM }.size, 3)
    try Test.eq(contents(bodies[10])[1], "Say hello.")
    try Test.eq(roles(bodies[10]).select { |r| r == "user" }.size, 4)
    Test.eq(H.said((try H.session(h, id)).history).size, 8)
  end
end

# A provider that refuses the request as too large (a 413 that no shortening of tool results changes: it is not sent
# again) or over its context gets one fold of the history, and the round runs again over the summary: one summary
# call, the same answer.
def test_a_refused_request_is_compacted_and_asked_again_once() -> Result[Void]
  refused = "413:request_too_large.json"
  replies = ["text.sse", refused, "summary.sse", "text.sse"]
  H.using(H.Setup(replies: replies)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Hi again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(H.stop_reason(a), "end_turn")
    try Test.eq(failures(a.seen), [])
    bodies: List[JSON.Value] = []
    for _i in 1..4
      bodies = bodies.push(try body(h))
    end

    try Test.eq(bodies.select { |b| contents(b).first == Compaction.SYSTEM }.size, 1)
    try Test.eq(contents(bodies[3]).drop(1), ["Say hello.", summary(), "Hi again."])
    Test.eq(H.said((try H.session(h, id)).history).size, 4)
  end
end

# A second refusal in the turn is its end, with the way out in the message: the turn folds once and asks no third time.
def test_a_second_refusal_ends_the_turn_with_advice() -> Result[Void]
  refused = "400:context_overflow.json"
  H.using(H.Setup(replies: ["text.sse", refused, "summary.sse", refused, "text.sse"])) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Hi again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(H.stop_reason(a), "error")
    failed = errors(a.seen)
    try Test.eq(failed.map { |f| f.kind }, [LLM.KIND_CONTEXT_OVERFLOW])
    try Test.assert(failed[0].message.include?("/compact"), "no advice: #{failed[0].message}")
    for _i in 1..4
      _ = try H.next_request(h)
    end

    Test.eq(h.fake.seen.recv(0).ok?, false)
  end
end

# With nothing to fold (a first message that is too large) the turn does not ask for a summary: it ends at once.
def test_a_refusal_with_nothing_to_fold_ends_the_turn_with_advice() -> Result[Void]
  H.using(H.Setup(replies: ["400:context_overflow.json", "text.sse"])) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "A huge message.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    failed = errors(a.seen)
    try Test.eq(failed.map { |f| f.kind }, [LLM.KIND_CONTEXT_OVERFLOW])
    try Test.assert(failed[0].message.include?("/tree"), "no advice: #{failed[0].message}")
    _ = try H.next_request(h)
    Test.eq(h.fake.seen.recv(0).ok?, false)
  end
end

# A refusal inside the stream after text reached the client is not retried: the answer would be shown twice. One call,
# an `error` event, no summary.
def test_a_refusal_after_streamed_text_is_not_retried() -> Result[Void]
  H.using(H.Setup(replies: ["text.sse", "stream_overflow_after_text.sse", "summary.sse", "text.sse"])) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Hi again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    try Test.eq(H.stop_reason(a), "error")
    try Test.eq(failures(a.seen), [LLM.KIND_CONTEXT_OVERFLOW])
    for _i in 1..2
      _ = try H.next_request(h)
    end

    Test.eq(h.fake.seen.recv(0).ok?, false)
  end
end

# A summary that fails during the recovery ends the turn without advice to `/compact`, which just failed.
def test_a_failed_summary_in_the_recovery_does_not_advise_compact() -> Result[Void]
  replies = ["text.sse", "400:context_overflow.json", "400:bad_request.json", "text.sse"]
  H.using(H.Setup(replies: replies)) do |h|
    id = try H.new_session(h)
    a = try H.subscribe(h, id)
    _ = try H.send(h, id, "Say hello.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    _ = try H.send(h, id, "Hi again.")
    a = try H.until(a, Protocol.EventKind.TurnFinished)
    H.close(a)
    failed = errors(a.seen)
    try Test.eq(failed.map { |f| f.kind }, [Compaction.KIND_FAILED, LLM.KIND_CONTEXT_OVERFLOW])
    try Test.assert(not failed[1].message.include?("/compact"), "advice: #{failed[1].message}")
    try Test.assert(failed[1].message.include?("/tree"), "no advice: #{failed[1].message}")
    for _i in 1..3
      _ = try H.next_request(h)
    end

    Test.eq(h.fake.seen.recv(0).ok?, false)
  end
end

# A session that moves to a model with a smaller window compacts before its first call there. The model that held the
# context writes the summary, since the new one may not take the history; a second turn has nothing left to fold.
def test_a_move_to_a_smaller_model_compacts_first_with_the_model_that_held_the_context() -> Result[Void]
  replies = [
    "models_big.json",
    "text.sse",
    "text_cached.sse",
    "models_small.json",
    "summary.sse",
    "text.sse",
    "text.sse",
  ]

  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other"])) do |h|
    id = try H.new_session(h)
    try Test.eq(try said_in_turns(h, id, ["Say hello.", "Again."]), [])
    model = (try H.session(h, id)).model
    try moved(h, id, "other", "m1")
    try Test.eq(try said_in_turns(h, id, ["Go on.", "And on."]), [])
    asked = try requests(h, 7)
    try Test.eq(
      asked.map { |r| r.path },
      [
        "/v1/models",
        "/v1/chat/completions",
        "/v1/chat/completions",
        "/other/models",
        "/v1/chat/completions",
        "/other/chat/completions",
        "/other/chat/completions",
      ],
    )

    summary_request = try JSON.parse(asked[4].body)
    try Test.eq([string(summary_request, "model"), contents(summary_request)[0]], [model, Compaction.SYSTEM])
    after = try JSON.parse(asked[5].body)
    try Test.eq(string(after, "model"), "m1")
    Test.eq(contents(after).drop(1), ["Say hello.", summary(), "Go on."])
  end
end

# The model that held the context fails: the session's own model writes the summary, and the session stays on it.
def test_the_new_model_writes_the_summary_when_the_old_one_cannot() -> Result[Void]
  replies = [
    "models_big.json",
    "text.sse",
    "text_cached.sse",
    "models_small.json",
    "400:bad_request.json",
    "summary.sse",
    "text.sse",
  ]

  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other"])) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    asked = (try requests(h, 7)).drop(4)
    try Test.eq(
      asked.map { |r| r.path },
      ["/v1/chat/completions", "/other/chat/completions", "/other/chat/completions"],
    )

    Test.eq(contents(try JSON.parse(asked[2].body)).drop(1), ["Say hello.", summary(), "Go on."])
  end
end

# A message that only the new model was sent is not in the summary request to the old one, here by `/compact` after
# turns that failed on the new model; it stays in the history.
def test_the_old_model_never_gets_a_message_sent_to_the_new_one() -> Result[Void]
  refused = "400:bad_request.json"
  replies = ["text.sse", "text_cached.sse", refused, refused, "summary.sse", "text.sse"]
  H.using(H.Setup(replies: replies, providers: ["other"])) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq((try said_in_turns(h, id, ["A secret.", "Again, please."])).size, 2)
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    asked = (try requests(h, 6)).drop(4)
    try Test.eq(asked.map { |r| r.path }, ["/v1/chat/completions", "/other/chat/completions"])
    try Test.eq(asked.map { |r| r.body.include?("A secret.") }, [false, true])
    Test.assert(asked[0].body.include?("Again."), "the summary leaves out what the old model was sent")
  end
end

# A move in the tree gives the history of another branch, which the model of the last call may not have been sent.
def test_a_move_in_the_tree_forgets_the_model_of_the_last_call() -> Result[Void]
  replies = ["text.sse", "text_cached.sse", "text.sse", "summary.sse"]
  H.using(H.Setup(replies: replies, providers: ["other"])) do |h|
    id = try H.new_session(h)
    first = try H.session(h, id)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    _ = try said_in_turns(h, id, ["Go on."])
    tree = try Protocol.decode_session_tree((try H.get(h, Protocol.tree_path(id))).text)
    last = tree.nodes.last
    try Test.eq(
      (try H.post(h, Protocol.branch_path(id), Protocol.encode_branch(Protocol.Branch(entry: last.id)))).status,
      200,
    )

    try moved(h, id, first.provider, first.model)
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    Test.eq((try requests(h, 4)).last.path, "/v1/chat/completions")
  end
end

# A turn of the old provider that fetches its token after a move to another one does not take the session back.
def test_a_token_fetched_after_a_move_stays_with_its_provider() -> Result[Void]
  replies = ["401:unauthorized.json@hold", "text.sse", "openai_chat/text.sse"]
  H.using(H.Setup(api: "anthropic", fresh_token: "fresh", replies: replies, providers: ["other"])) do |h|
    id = try H.new_session(h)
    sub = try H.subscribe(h, id)
    _ = try H.send(h, id, "Hi.")
    _ = try H.next_request(h)
    try moved(h, id, "other", "m1")
    H.release(h)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
    H.close(sub)
    _ = try H.next_request(h)
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    Test.eq((try H.next_request(h)).path, "/other/chat/completions")
  end
end

# The other way round, the limit of the smaller model no longer counts.
def test_a_move_to_a_larger_model_does_not_compact() -> Result[Void]
  replies = ["models_small.json", "text.sse", "text_cached.sse", "models_big.json", "text.sse"]
  H.using(H.Setup(replies: replies, context_window: 0, providers: ["other"])) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try moved(h, id, "other", "m1")
    try Test.eq(try said_in_turns(h, id, ["Go on."]), [])
    paths = (try requests(h, 5)).drop(3).map { |r| r.path }
    Test.eq(paths, ["/other/models", "/other/chat/completions"])
  end
end

# After `/compact` nothing measured the context: a move to a smaller model does not fold the summary again.
def test_a_compacted_session_is_not_compacted_again_after_a_move() -> Result[Void]
  replies = ["models_big.json", "text.sse", "text_cached.sse", "summary.sse", "models_small.json", "text.sse"]
  setup = H.Setup(replies: replies, context_window: 0, providers: ["other"])
  H.using(setup) do |h|
    id = try H.new_session(h)
    _ = try said_in_turns(h, id, ["Say hello.", "Again."])
    try Test.eq((try H.post(h, Protocol.compact_path(id), "")).status, 200)
    try moved(h, id, "other", "m1")
    H.restarted(h, setup, "") do |again|
      try Test.eq(try said_in_turns(again, id, ["Go on."]), [])
      paths = (try requests(again, 6)).drop(4).map { |r| r.path }
      Test.eq(paths, ["/other/models", "/other/chat/completions"])
    end
  end
end

private

# Sends each text as a turn of its own and waits for its end; the failures told meanwhile.
def said_in_turns(h: H.Harness, id: String, texts: List[String]) -> Result[List[String]]
  sub = try H.subscribe(h, id, some((try H.session(h, id)).last_event_id))
  for text in texts
    _ = try H.send(h, id, text)
    sub = try H.until(sub, Protocol.EventKind.TurnFinished)
  end

  H.close(sub)
  ok(failures(sub.seen))
end

def moved(h: H.Harness, id: String, provider: String, model: String) -> Result[Void]
  answer = try H.update(h, id, Protocol.UpdateSession(provider: some(provider), model: some(model)))
  Test.eq(answer.status, 200)
end

def requests(h: H.Harness, count: Int) -> Result[List[Fake.Seen]]
  seen: List[Fake.Seen] = []
  for _i in 1..count
    seen = seen.push(try H.next_request(h))
  end

  ok(seen)
end

def failures(seen: List[H.Seen]) -> List[String] = errors(seen).map { |f| f.kind }

def compacted(seen: List[H.Seen]) -> List[Protocol.CompactionFinished]
  found: List[Protocol.CompactionFinished] = []
  for s in seen
    case s.event
      Protocol.Event.CompactionFinished(done) -> found = found.push(done)
      _ -> nil
    end
  end

  found
end

def errors(seen: List[H.Seen]) -> List[Protocol.Failure]
  found: List[Protocol.Failure] = []
  for s in seen
    case s.event
      Protocol.Event.Error(failure) -> found = found.push(failure)
      _ -> nil
    end
  end

  found
end

# The role and type of each item of the transcript a summary request carries.
def transcript(message: JSON.Value) -> List[String]
  items = JSON.list(JSON.parse(string(message, "content")).unwrap_or(JSON.null())).unwrap_or(messages(JSON.null()))
  items.map { |item| "#{string(item, "role")} #{string(item, "type")}" }
end

def body(h: H.Harness) -> Result[JSON.Value] = JSON.parse((try H.next_request(h)).body)

def string(json: JSON.Value, key: String) -> String
  JSON.string(JSON.get(json, key).unwrap_or(JSON.null())).unwrap_or("")
end

def messages(request: JSON.Value) -> List[JSON.Value]
  none_yet: List[JSON.Value] = []
  JSON.list(JSON.get(request, "messages").unwrap_or(JSON.null())).unwrap_or(none_yet)
end

def roles(request: JSON.Value) -> List[String] = messages(request).map { |m| string(m, "role") }

def contents(request: JSON.Value) -> List[String] = messages(request).map { |m| string(m, "content") }

# The system message and the tools, as sent.
def prefix(request: JSON.Value) -> String
  "#{JSON.encode(messages(request)[0])}\n#{JSON.encode(JSON.get(request, "tools").unwrap_or(JSON.null()))}"
end

def user(text: String) -> LLM.Message
  LLM.Message(role: LLM.Role.User, content: [LLM.Block.Text(LLM.TextPart(text: text))])
end

def said(text: String) -> LLM.Message
  LLM.Message(role: LLM.Role.Assistant, content: [LLM.Block.Text(LLM.TextPart(text: text))])
end

def result(text: String) -> LLM.Message
  LLM.Message(role: LLM.Role.User, content: [LLM.Block.ToolResult(LLM.ToolOutput(tool_use_id: "c", content: text))])
end

def summary() -> String = "Summary of the session so far:\n\nThe user said hello and the agent greeted back."

# A fold gives the todo list again, unless a `todo_write` call that stays gave that same list.
def test_a_fold_does_not_repeat_a_list_a_staying_call_gave() -> Result[Void]
  text = "{\"todos\": [{\"content\": \"Plan\", \"status\": \"pending\"}]}"
  call = LLM.ToolCall(id: "call_1", name: Todos.NAME, arguments: text, input: try JSON.parse(text))
  staying = [LLM.Message(role: LLM.Role.Assistant, content: [LLM.Block.ToolUse(call)])]
  list = [Todos.Todo(content: "Plan", status: "pending")]
  later = list.push(Todos.Todo(content: "Test", status: "pending"))
  shown = [Agent.folded_todos(staying, list), Agent.folded_todos([], list), Agent.folded_todos(staying, later)]
  Test.eq(shown.map { |added| added.include?("[ ] Plan") }, [false, true, true])
end
