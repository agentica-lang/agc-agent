import Protocol from "pkg/protocol/protocol"
import Footer from "../src/footer"
import Rate from "../src/rate"
import Width from "../src/width"

# Custom layouts reorder and hide segments, skip the ones that are missing, and drop whole segments from the end of the
# right side, then of the left, when the row is narrow.
def test_custom_status_layout() -> Result[Void]
  values = Footer.Values(state: ["ready"], usage: none, hints: ["Enter send"], model: "model", rate: "")
  layout = Protocol.StatusLine(left: ["model", "state"], right: ["hints"])
  try Test.eq(Footer.custom(layout, values, 30), " model · ready     Enter send ")
  try Test.eq(Footer.custom(layout.with(left: ["model"], right: []), values, 12), " model      ")
  for width in 0..30
    try Test.eq(Width.text(Footer.custom(layout, values, width)), width)
  end

  try Test.eq(Footer.custom(layout.with(left: ["unknown"], right: []), values, 4), "    ")
  try Test.eq(Footer.custom(layout.with(left: ["unknown", "state"]), values, 30), " ready             Enter send ")
  try Test.eq(Footer.custom(layout, values, 20), " model · ready      ")
  try Test.eq(Footer.custom(layout, values, 10), " model    ")
  Test.eq(Footer.custom(layout.with(left: ["state", "model"], right: ["hints"]), values, 14), " ready · model")
end

# The default row drops the quota before anything else.
def test_the_default_row_drops_the_quota_first() -> Result[Void]
  hints = ["Enter send"]
  try Test.eq(
    Footer.status(["ready"], none, hints, "(local) m", 60, "", "5h 62% · 7d 80%"),
    " ready · 5h 62% · 7d 80% · Enter send             (local) m ",
  )

  Test.eq(
    Footer.status(["ready"], none, [], "(local) m", 30, "", "5h 62% · 7d 80%"),
    " ready" + " " * 14 + "(local) m ",
  )
end

# Counts round to the unit shown and never show four digits of one; a cost under a tenth of a cent says so, and a
# huge one is capped; home with a trailing slash is still `~`.
def test_counts_and_costs_round_to_what_is_shown() -> Result[Void]
  try Test.eq(
    [950, 1234, 9949, 9950, 12_345, 999_499, 999_500, 1_250_000].map { |n| Footer.tokens(n) },
    ["950", "1.2k", "9.9k", "10k", "12k", "999k", "1.0M", "1.3M"],
  )

  try Test.eq(
    [0.0, 0.0004, 0.0005, 0.0125, 1.5, 1.0e300].map { |usd| Footer.money(usd) },
    ["$0.000", "<$0.001", "$0.001", "$0.013", "$1.500", "$1000000.000"],
  )

  Test.eq(Footer.place("/home/ana", "/home/ana/", "", "", 20).strip, "~")
end

# At 80 columns a long model name keeps its place: the counts lose the part cached, the window and the cache read
# first, then the model is cut; two cells always stand between the left part and the model.
def test_a_narrow_row_drops_counts_before_the_model() -> Result[Void]
  used = Protocol.Usage(
    input: 1200,
    output: 340,
    cache_read: 3600,
    cache_write: 0,
    context: 4800,
    session_cost: some(0.0125),
    window: some(32_000),
    call_output: some(40),
  )

  model = Footer.model("anthropic/claude-sonnet-4-5-20250929", some("high"))
  hints = ["Enter send", "Esc stop"]
  row = Footer.status(["ready"], some(used), hints, model, 80)
  try Test.eq(row, " ready · ↑4.8k ↓40 R3.6k $0.013   (anthropic) claude-sonnet-4-5-20250929 · high ")
  wide = Footer.status(["ready"], some(used), hints, model, 140)
  try Test.assert(wide.include?("R3.6k 75% cached $0.013 15.0%/32k · Enter send"), wide)
  narrow = Footer.status(["ready"], some(used), hints, model, 50)
  try Test.eq(narrow, " ready · ↑4.8k ↓40 $0.013  (anthropic) claude-so… ")
  try Test.eq(Footer.status(["ready"], none, hints, "(local) m", 31), " ready · Enter send  (local) m ")
  Test.eq([row, narrow].map { |r| Width.text(r) }, [80, 50])
end

# The rate of the model's output follows the counts, and a row too narrow for all of it drops the rate first.
def test_a_narrow_row_drops_the_rate_first() -> Result[Void]
  used = Protocol.Usage(
    input: 1200,
    output: 340,
    cache_read: 3600,
    cache_write: 0,
    context: 4800,
    session_cost: some(0.0125),
    window: some(32_000),
    call_output: some(40),
  )

  model = "(local) m"
  full = " ready · ↑4.8k ↓40 R3.6k 75% cached $0.013 15.0%/32k"
  wide = Footer.status(["ready"], some(used), [], model, 140, "~42 tok/s")
  try Test.assert(wide.start_with?("#{full} · ~42 tok/s  "), wide)
  fits = Width.text(full) + Width.text(model) + 3
  Test.eq(Footer.status(["ready"], some(used), [], model, fits, "~42 tok/s"), "#{full}  #{model} ")
end

# The named spans join to the plain row, keep their names through width and clipping, and leave the
# separators unnamed: the default row names each segment, the padding stays unnamed.
def test_status_spans_keep_names_and_width() -> Result[Void]
  used = Protocol.Usage(
    input: 1200,
    output: 340,
    cache_read: 3600,
    cache_write: 0,
    context: 4800,
    session_cost: some(0.0125),
    window: some(32_000),
    call_output: some(40),
  )

  model = Footer.model("anthropic/claude-sonnet-4-5-20250929", some("high"))
  spans = Footer.status_spans(["ready"], some(used), ["Enter send"], model, 140, "~42 tok/s", "5h 62%")
  try Test.eq(
    Footer.spans_text(spans),
    Footer.status(["ready"], some(used), ["Enter send"], model, 140, "~42 tok/s", "5h 62%"),
  )

  try Test.eq(Width.text(Footer.spans_text(spans)), 140)
  try Test.eq(spans[0], Footer.Span(name: "", text: " "))
  try Test.eq(spans[1], Footer.Span(name: "state", text: "ready"))
  try Test.assert(spans.any? { |span| span.name == "usage" }, Footer.spans_text(spans))
  try Test.assert(spans.any? { |span| span.name == "rate" and span.text == "~42 tok/s" }, Footer.spans_text(spans))
  try Test.assert(
    spans.any? { |span| span.name == "chatgpt.quota" and span.text == "5h 62%" },
    Footer.spans_text(spans),
  )

  try Test.assert(spans.any? { |span| span.name == "hints" and span.text == "Enter send" }, Footer.spans_text(spans))
  try Test.eq(spans[spans.size - 2], Footer.Span(name: "model", text: model))
  try Test.eq(spans[spans.size - 1], Footer.Span(name: "", text: " "))
  # Every separator between two segments is unnamed filler, never a segment color.
  for at in 1...(spans.size - 1)
    if spans[at].text == " · "
      try Test.eq(spans[at].name, "")
    end
  end

  # Narrow rows keep the names: the quota goes first, then the rate, then the model is cut in its own span.
  narrow = Footer.status_spans(["ready"], some(used), ["Enter send"], model, 50, "~42 tok/s", "5h 62%")
  try Test.eq(
    Footer.spans_text(narrow),
    Footer.status(["ready"], some(used), ["Enter send"], model, 50, "~42 tok/s", "5h 62%"),
  )

  try Test.eq(Width.text(Footer.spans_text(narrow)), 50)
  try Test.eq(narrow.any? { |span| span.name == "chatgpt.quota" }, false)
  try Test.eq(narrow.any? { |span| span.name == "rate" }, false)
  model_span = narrow.select { |span| span.name == "model" }[0]
  try Test.assert(model_span.text.end_with?("…"), model_span.text)
  Test.eq(Footer.spans_text(narrow).length > 0, true)
end

# Custom spans keep one span per segment, drop whole segments from the end when narrow, and cut the last one with
# `…` in its own span; missing names are skipped without a word.
def test_custom_spans_preserve_names_through_clipping() -> Result[Void]
  values = Footer.Values(
    state: ["ready"],
    usage: none,
    hints: ["Enter send"],
    model: "model",
    rate: "",
    segments: [Protocol.StatusSegment(name: "extra", text: "5h 72%")],
  )

  layout = Protocol.StatusLine(left: ["state", "extra"], right: ["model"])
  full = Footer.custom_spans(layout, values, 30)
  try Test.eq(Footer.spans_text(full), Footer.custom(layout, values, 30))
  try Test.eq(Width.text(Footer.spans_text(full)), 30)
  try Test.eq(full.map { |span| span.name }.select { |name| name != "" }, ["state", "extra", "model"])
  # The separators between them are unnamed.
  try Test.eq(full.select { |span| span.text == " · " }.map { |span| span.name }, [""])
  # A narrow row drops the model first, then the extension segment, keeping the names of what is left.
  clipped = Footer.custom_spans(layout, values, 10)
  try Test.eq(Footer.spans_text(clipped), Footer.custom(layout, values, 10))
  try Test.eq(Width.text(Footer.spans_text(clipped)), 10)
  try Test.eq(clipped.any? { |span| span.name == "model" }, false)
  # The last span still names its segment when cut.
  tiny = Footer.custom_spans(layout, values, 5)
  try Test.eq(Footer.spans_text(tiny), Footer.custom(layout, values, 5))
  try Test.eq(Width.text(Footer.spans_text(tiny)), 5)
  cut = tiny.select { |span| span.text.include?("…") }
  try Test.eq(cut.size, 1)
  try Test.assert(cut[0].name != "", cut[0].name)
  # Missing names leave no span and no extra separator.
  missing = Footer.custom_spans(layout.with(left: ["unknown", "state"], right: []), values, 30)
  try Test.eq(
    Footer.spans_text(missing),
    Footer.custom(layout.with(left: ["unknown", "state"], right: []), values, 30),
  )

  Test.eq(missing.map { |span| span.name }.select { |name| name != "" }, ["state"])
end

# While a call streams the rate is estimated at 4 characters a token, once it has streamed for half a second; its usage
# gives the exact rate, its output tokens over the time of its output. No data, or output that came in one burst, shows
# no rate.
def test_the_rate_is_estimated_then_exact() -> Result[Void]
  started = Rate.streamed(none, "Hello", 1000)
  later = Rate.streamed(some(started), "x" * 800, 2000)
  try Test.eq([started.chars, later.chars], [0, 800])
  try Test.eq([Rate.live(later, 1400), Rate.live(started, 3000)], [none, none])
  try Test.eq(Rate.text(Rate.live(later, 3000)), "~100 tok/s")
  # The estimate takes its last second: a slow second after a fast one reads slow, not the average of the call.
  try Test.eq(Rate.text(Rate.live(Rate.streamed(some(later), "x" * 40, 3000), 3000)), "~10 tok/s")
  # A pause longer than the window starts a new segment: the piece after it shows no rate yet (not one stretched
  # over the pause), and the second after it is measured from there.
  paused = Rate.streamed(some(Rate.streamed(some(started), "x" * 400, 1100)), "x" * 40, 11000)
  try Test.eq(paused.chars, 0)
  try Test.eq(Rate.live(paused, 11000), none)
  try Test.eq(Rate.text(Rate.live(Rate.streamed(some(paused), "x" * 400, 12000), 12000)), "~100 tok/s")
  # A piece too soon after the last point to be recorded still counts as activity: 980 ms after it is no pause.
  active = Rate.streamed(some(Rate.streamed(some(Rate.streamed(none, "x", 0)), "x" * 400, 100)), "x" * 40, 140)
  try Test.eq(Rate.streamed(some(active), "x" * 4, 1120).chars, 444)
  call = Protocol.Usage(input: 1, output: 9000, cache_read: 0, cache_write: 0, context: 1, call_output: some(300))
  try Test.eq(Rate.text(Rate.exact(call.with(output_ms: some(1500)))), "200 tok/s")
  try Test.eq(
    [Rate.exact(call), Rate.exact(call.with(output_ms: some(0))), Rate.exact(call.with(output_ms: some(1)))],
    [none, none, none],
  )

  try Test.eq(Rate.exact(call.with(output_ms: some(999))), none)
  try Test.eq(Rate.text(Rate.exact(call.with(output_ms: some(1000)))), "300 tok/s")
  # With the reasoning reported apart, the exact rate is the answer's alone; too short an answer falls back to all
  # of it.
  try Test.eq(
    Rate.text(Rate.exact(call.with(output_ms: some(1500), call_answer: some(100), answer_ms: some(1000)))),
    "100 tok/s",
  )

  try Test.eq(
    Rate.text(Rate.exact(call.with(output_ms: some(1500), call_answer: some(100), answer_ms: some(999)))),
    "200 tok/s",
  )

  # An answer of no tokens (all of it reasoning) falls back the same way.
  try Test.eq(
    Rate.text(Rate.exact(call.with(output_ms: some(1500), call_answer: some(0), answer_ms: some(1500)))),
    "200 tok/s",
  )

  Test.eq(Rate.text(none), "")
end
