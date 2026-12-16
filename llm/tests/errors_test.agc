import HTTP from "std/http"
import Errors from "../src/errors"
import LLM from "../src/llm"
import Ev from "support/events"
import Fake from "support/fake_api"

KEY = "test-key"
MODEL = "test-model"
OVERFLOW = "llm.context_overflow"
TOO_LARGE = "llm.request_too_large"
INVALID = "llm.invalid_request"

def test_a_400_that_says_the_prompt_does_not_fit_is_context_overflow() -> Result[Void]
  cases = [
    ["openai_chat/context_length_exceeded.json", "400", OVERFLOW],
    ["openai_responses/context_length_exceeded.json", "400", OVERFLOW],
    ["openai_chat/exceed_context_size.json", "400", OVERFLOW],
    ["anthropic/prompt_too_long.json", "400", OVERFLOW],
    ["anthropic/context_limit.json", "400", OVERFLOW],
    ["anthropic/request_too_large.json", "413", TOO_LARGE],
    ["openai_chat/invalid_request.json", "400", INVALID],
    ["openai_chat/invalid_request_echo.json", "400", INVALID],
  ]

  for row in cases
    body = try Fake.fixture(row[0])
    status = try row[1].to_i
    e = try failure(status, body)
    try Test.eq([row[0], e.kind], [row[0], row[2]])
  end

  body = try Fake.fixture("openai_chat/context_length_exceeded.json")
  e = try failure(500, body)
  Test.eq(e.kind, "llm.server")
end

def test_a_refusal_for_the_context_is_not_tried_again() -> Result[Void]
  anthropic = ["anthropic/prompt_too_long.json", "anthropic/text.sse"]
  chat = ["openai_chat/exceed_context_size.json", "openai_chat/text.sse"]
  responses = ["openai_responses/context_length_exceeded.json", "openai_responses/text.sse"]
  for api in [anthropic, chat, responses]
    fake = try Fake.start([try Fake.json(400, api[0]), try Fake.sse(api[1])])
    result = LLM.stream(provider(api[0], fake), request())
    try Test.eq([api[0], refused(result)], [api[0], OVERFLOW])
    try Fake.next_request(fake)
    try Test.assert(not fake.seen.recv(0).ok?, "#{api[0]} was tried again")
    try Fake.stop(fake)
  end

  ok()
end

## A failure the provider names as its own (`server_error`, `overloaded_error`) before anything of the answer
## reached the client is tried again, on every wire: the call then answers as if the first try had not happened.
def test_a_provider_side_error_in_the_stream_before_any_output_is_tried_again() -> Result[Void]
  cases = [
    ["openai_chat/stream_server_error.sse", "openai_chat/text.sse"],
    ["openai_responses/stream_server_error.sse", "openai_responses/text.sse"],
    ["anthropic/stream_overloaded_error.sse", "anthropic/text.sse"],
    ["anthropic/stream_api_error.sse", "anthropic/text.sse"],
  ]

  for row in cases
    fake = try Fake.start([try Fake.sse(row[0]), try Fake.sse(row[1])])
    call = try LLM.stream(provider(row[0], fake), request())
    events = Ev.collect(call)
    result = LLM.response(call)
    try Fake.next_request(fake)
    try Fake.next_request(fake)
    again = fake.seen.recv(0).ok?
    try Fake.stop(fake)
    try Test.eq([row[0], Ev.kind(result)], [row[0], "ok"])
    try Test.assert(Ev.texts(events).start_with?("Hello!"), "#{row[0]}: one answer, got #{Ev.texts(events).inspect}")
    try Test.assert(not again, "#{row[0]} was asked a third time")
  end

  ok()
end

## The same failure after a text delta reached the client is not tried again: what was shown stays shown, and the
## error ends the call with the kind the provider named.
def test_a_provider_side_error_after_a_text_delta_is_not_tried_again() -> Result[Void]
  cases = [
    ["openai_chat/stream_error.sse", "llm.server", "Hello!"],
    ["openai_responses/stream_error.sse", "llm.server", "Hello!"],
    ["anthropic/stream_error.sse", "llm.overloaded", "Hello"],
  ]

  for row in cases
    fake = try Fake.start([try Fake.sse(row[0])])
    call = try LLM.stream(provider(row[0], fake), request())
    events = Ev.collect(call)
    result = LLM.response(call)
    try Fake.next_request(fake)
    again = fake.seen.recv(0).ok?
    try Fake.stop(fake)
    try Test.eq([row[0], Ev.kind(result), Ev.texts(events)], [row[0], row[1], row[2]])
    try Test.assert(not again, "#{row[0]} was tried again after a delta")
  end

  ok()
end

## A stream that keeps failing with a provider-side error gives that error after the configured tries, with the
## waits between them (100 ms, then twice as long).
def test_a_stream_that_keeps_failing_gives_its_error_after_the_tries() -> Result[Void]
  error_sse = try Fake.sse("openai_chat/stream_server_error.sse")
  fake = try Fake.start([error_sse, error_sse, error_sse])
  options = LLM.Options(timeout_ms: 5000, tries: 3, retry_base_ms: 100)
  started = Time.monotonic_ms()
  result = LLM.response(try LLM.stream(provider_with("openai_chat", fake, options), request()))
  waited = Time.monotonic_ms() - started
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq([Ev.kind(result), "#{again}"], ["llm.server", "false"])
  Test.assert(waited >= 300, "the waits before the tries: #{waited} ms")
end

## The tries are spent across both stages: a call turned away before its stream (429) and then failed in it has
## used its tries in all, so the stream is not tried again however often it is configured to be.
def test_tries_spent_before_the_stream_leave_none_for_it() -> Result[Void]
  wait = [HTTP.Header(name: "Retry-After", value: "0")]
  fake = try Fake.start([
    try Fake.json(429, "openai_chat/rate_limited.json", headers: wait),
    try Fake.sse("openai_chat/stream_server_error.sse"),
    try Fake.sse("openai_chat/text.sse"),
  ])

  options = LLM.Options(timeout_ms: 5000, tries: 2, retry_base_ms: 1)
  call = try LLM.stream(provider_with("openai_chat", fake, options), request())
  events = Ev.collect(call)
  result = LLM.response(call)
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq([Ev.kind(result), Ev.texts(events), "#{again}"], ["llm.server", "", "false"])
  ok()
end

## Only the code and type of a stream error decide whether it names a failure of the provider's own: an
## `invalid_request_error` whose message says "overloaded" and "server_error" stays `llm.api` and is not tried
## again, on every wire.
def test_a_stream_error_whose_message_names_a_provider_failure_is_llm_api() -> Result[Void]
  for name in [
    "openai_chat/stream_invalid_error.sse",
    "anthropic/stream_invalid_error.sse",
    "openai_responses/stream_invalid_error.sse",
  ]
    fake = try Fake.start([try Fake.sse(name)])
    result = LLM.response(try LLM.stream(provider(name, fake), request()))
    try Fake.next_request(fake)
    again = fake.seen.recv(0).ok?
    try Fake.stop(fake)
    try Test.eq([name, Ev.kind(result), "#{again}"], [name, "llm.api", "false"])
  end

  ok()
end

## A Responses failure named in its error's `type` instead of its `code` (as compatible endpoints send it) is
## `llm.server` like one named in the code, and is tried again before any output.
def test_a_responses_failure_named_in_its_type_is_tried_again() -> Result[Void]
  fake = try Fake.start([
    try Fake.sse("openai_responses/stream_server_error_type.sse"),
    try Fake.sse("openai_responses/text.sse"),
  ])

  call = try LLM.stream(provider("openai_responses/stream_server_error_type.sse", fake), request())
  events = Ev.collect(call)
  result = LLM.response(call)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq(Ev.kind(result), "ok")
  try Test.assert(Ev.texts(events).start_with?("Hello!"), "one answer, got #{Ev.texts(events).inspect}")
  try Test.assert(again, "the call was not tried again")
  ok()
end

## A stream that was tried again and then answered frees the only pool slot, connection included: the answering
## stream's terminating chunk is withheld until the test signals it, and the models call must reuse that second
## connection (`serve_retry_peer`). Draining the first (dead) stream instead would leave the slot held.
def test_a_stream_tried_again_that_answers_frees_the_pool_slot() -> Result[Void]
  listener = try TCP.listen("127.0.0.1", 0)
  finish: Channel[Bool] = Channel.new(1)
  bodies = [
    try Fake.fixture("openai_chat/stream_server_error.sse"),
    try Fake.fixture("openai_chat/text.sse"),
    try Fake.fixture("openai_chat/models.json"),
  ]

  peer = Task.spawn do serve_retry_peer(listener, bodies, finish) end
  shared = try LLM.transport(pool_size: 1)
  options = LLM.Options(transport: some(shared), timeout_ms: 1500, retry_base_ms: 1)
  url = "http://127.0.0.1:#{TCP.local_port(listener)}/v1"
  provider = LLM.openai_chat(url, KEY, options)
  call = try LLM.stream(provider, request())
  _ = Ev.collect(call)
  try finish.send(true, 0)
  first = LLM.response(call)
  second = LLM.models(provider)
  LLM.close_transport(shared)
  TCP.close_listener(listener)
  _ = Task.await(peer)
  try Test.assert(first.ok?, first.message)
  Test.eq(second, ok(chat_models()))
end

## Cancelling a call whose retried stream stalls silent frees the only pool slot at once: the stream in flight
## is the retried one, and cancelling the first (dead) stream would leave it holding the slot.
def test_cancelling_a_stream_tried_again_that_stalls_frees_the_pool_slot() -> Result[Void]
  stalled = (try Fake.sse("openai_chat/text.sse", piece_bytes: 64)).with(stall_after: 1024)
  fake = try Fake.start([
    try Fake.sse("openai_chat/stream_server_error.sse"),
    stalled,
    try Fake.json(200, "openai_chat/models.json"),
  ])

  shared = try LLM.transport(pool_size: 1)
  options = LLM.Options(transport: some(shared), timeout_ms: 1500, read_timeout_ms: 10_000, retry_base_ms: 1)
  provider = provider_with("openai_chat", fake, options)
  call = try LLM.stream(provider, request())
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  while true
    case call.events.recv(5000)
      ok(LLM.Event.TextDelta(_)) -> break
      ok(_) -> next
      error(_) -> break
    end
  end

  LLM.cancel(call)
  models = LLM.models(provider)
  LLM.close_transport(shared)
  try Fake.stop(fake)
  try Test.eq(Ev.kind(LLM.response(call)), "llm.cancelled")
  Test.eq(models, ok(chat_models()))
end

## Cancelling a call while it waits between tries stops the wait at once (the wait here is 4 s).
def test_cancelling_a_call_in_its_wait_between_tries_stops_it_promptly() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_chat/stream_server_error.sse"), try Fake.sse("openai_chat/text.sse")])
  shared = try LLM.transport(pool_size: 1)
  options = LLM.Options(transport: some(shared), timeout_ms: 1500, read_timeout_ms: 10_000, retry_base_ms: 4000)
  provider = provider_with("openai_chat", fake, options)
  call = try LLM.stream(provider, request())
  try Fake.next_request(fake)
  started = Time.monotonic_ms()
  LLM.cancel(call)
  waited = Time.monotonic_ms() - started
  kind = Ev.kind(LLM.response(call))
  LLM.close_transport(shared)
  try Fake.stop(fake)
  try Test.eq(kind, "llm.cancelled")
  Test.assert(waited < 2000, "the cancel waited #{waited} ms")
end

## The wait keeps doubling across the stages of a call: a 429 before the stream waits the base (100 ms), the
## failure in the stream then waits twice it (200 ms), not the base again.
def test_the_wait_grows_across_the_stages_of_a_call() -> Result[Void]
  wait = [HTTP.Header(name: "Retry-After", value: "0")]
  fake = try Fake.start([
    try Fake.json(429, "openai_chat/rate_limited.json", headers: wait),
    try Fake.sse("openai_chat/stream_server_error.sse"),
    try Fake.sse("openai_chat/text.sse"),
  ])

  options = LLM.Options(timeout_ms: 5000, tries: 3, retry_base_ms: 100)
  provider = provider_with("openai_chat", fake, options)
  started = Time.monotonic_ms()
  result = LLM.response(try LLM.stream(provider, request()))
  waited = Time.monotonic_ms() - started
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq([Ev.kind(result), "#{again}"], ["ok", "false"])
  Test.assert(waited >= 300, "the waits across the stages: #{waited} ms")
end

## With `tries: 1` the retry is off: a provider-side stream error before any output ends the call at once.
def test_a_stream_error_with_tries_1_is_not_tried_again() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_chat/stream_server_error.sse"), try Fake.sse("openai_chat/text.sse")])

  options = LLM.Options(timeout_ms: 5000, tries: 1, retry_base_ms: 1)
  call = try LLM.stream(provider_with("openai_chat", fake, options), request())
  events = Ev.collect(call)
  result = LLM.response(call)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq([Ev.kind(result), Ev.texts(events), "#{again}"], ["llm.server", "", "false"])
  ok()
end

## The same failure after a tool call already started is not tried again either: the start reached the client, so
## a second try could show the tool twice.
def test_a_provider_side_error_after_a_tool_call_start_is_not_tried_again() -> Result[Void]
  fake = try Fake.start([try Fake.sse("anthropic/stream_tool_error.sse"), try Fake.sse("anthropic/text.sse")])
  call = try LLM.stream(provider("anthropic/stream_tool_error.sse", fake), request())
  events = Ev.collect(call)
  result = LLM.response(call)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq([Ev.kind(result), "#{again}"], ["llm.overloaded", "false"])
  try Test.eq(Ev.starts(events), [0])
  ok()
end

## An error sent as a bare string has no code or type field: the string itself is its name, so a string-shaped
## `server_error` is classified and tried again like the object shape, before any output.
def test_a_string_shaped_stream_error_naming_a_provider_failure_is_tried_again() -> Result[Void]
  cases = [
    ["openai_chat/stream_error_string.sse", "openai_chat/text.sse"],
    ["openai_responses/stream_error_string.sse", "openai_responses/text.sse"],
  ]

  for row in cases
    fake = try Fake.start([try Fake.sse(row[0]), try Fake.sse(row[1])])
    call = try LLM.stream(provider(row[0], fake), request())
    events = Ev.collect(call)
    result = LLM.response(call)
    try Fake.next_request(fake)
    try Fake.next_request(fake)
    again = fake.seen.recv(0).ok?
    try Fake.stop(fake)
    try Test.eq([row[0], Ev.kind(result)], [row[0], "ok"])
    try Test.assert(Ev.texts(events).start_with?("Hello!"), "#{row[0]}: one answer, got #{Ev.texts(events).inspect}")
    try Test.assert(not again, "#{row[0]} was asked a third time")
  end

  ok()
end

## A stream that sends nothing at all fails as `llm.network` at the read timeout; nothing reached the client, so
## it is tried again like any retryable failure before output (the configured tries bound the total wait).
def test_a_stream_silent_before_any_output_is_tried_again() -> Result[Void]
  silent = (try Fake.sse("openai_chat/text.sse")).with(stall_after: 0)
  fake = try Fake.start([silent, try Fake.sse("openai_chat/text.sse")])
  options = LLM.Options(timeout_ms: 5000, read_timeout_ms: 300, tries: 2, retry_base_ms: 1)
  call = try LLM.stream(provider_with("openai_chat", fake, options), request())
  events = Ev.collect(call)
  result = LLM.response(call)
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq([Ev.kind(result), "#{again}"], ["ok", "false"])
  try Test.assert(Ev.texts(events).start_with?("Hello!"), "one answer, got #{Ev.texts(events).inspect}")
  ok()
end

## A head that does not come within the whole-request timeout (`timeout_ms`, not the read timeout) fails before any
## output, so it is tried again; the wait is the short timeout, not the read one. Here the failure surfaces while
## opening the stream; a `timeout.request` cut from a body is mapped by `Errors.cut_kind`, pinned just below.
def test_a_head_passing_the_request_timeout_before_any_output_is_tried_again() -> Result[Void]
  delayed = (try Fake.sse("openai_chat/text.sse")).with(head_wait_ms: 10_000)
  fake = try Fake.start([delayed, try Fake.sse("openai_chat/text.sse")])
  options = LLM.Options(timeout_ms: 300, read_timeout_ms: 5_000, tries: 2, retry_base_ms: 1)
  started = Time.monotonic_ms()
  call = try LLM.stream(provider_with("openai_chat", fake, options), request())
  events = Ev.collect(call)
  result = LLM.response(call)
  waited = Time.monotonic_ms() - started
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq([Ev.kind(result), "#{again}"], ["ok", "false"])
  try Test.assert(waited < 2000, "the retry waited #{waited} ms, not the request timeout")
  try Test.assert(Ev.texts(events).start_with?("Hello!"), "one answer, got #{Ev.texts(events).inspect}")
  ok()
end

## The kind a transport cut carries: either timeout is a network failure (worth another try while nothing reached
## the client); any other cut stays the API's protocol failure.
def test_a_timeout_cut_is_a_network_failure() -> Result[Void]
  try Test.eq(
    [
      Errors.cut_kind("http_client.timeout.request"),
      Errors.cut_kind("http_client.timeout.read"),
      Errors.cut_kind("http_client.closed"),
    ],
    ["llm.network", "llm.network", "llm.protocol"],
  )

  ok()
end

## Cancelling while a retry waits for its response head frees the only pool slot: the head was never published
## as the stream in flight, so it must be refused and cancelled when it lands, not read or leaked.
def test_cancelling_a_call_while_its_retry_head_is_delayed_frees_the_pool_slot() -> Result[Void]
  delayed = (try Fake.sse("openai_chat/text.sse")).with(head_wait_ms: 5000)
  fake = try Fake.start([
    try Fake.sse("openai_chat/stream_server_error.sse"),
    delayed,
    try Fake.json(200, "openai_chat/models.json"),
  ])

  shared = try LLM.transport(pool_size: 1)
  options = LLM.Options(transport: some(shared), timeout_ms: 1500, read_timeout_ms: 10_000, retry_base_ms: 1)
  provider = provider_with("openai_chat", fake, options)
  call = try LLM.stream(provider, request())
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  started = Time.monotonic_ms()
  LLM.cancel(call)
  waited = Time.monotonic_ms() - started
  kind = Ev.kind(LLM.response(call))
  models = LLM.models(provider)
  LLM.close_transport(shared)
  try Fake.stop(fake)
  try Test.eq(kind, "llm.cancelled")
  try Test.assert(waited < 2000, "the cancel waited #{waited} ms")
  Test.eq(models, ok(chat_models()))
end

## A usage update is not output: it carries none of the answer, so a provider failure after one is still tried
## again, and the retry legitimately emits a second usage update (callers take usage from the final response).
def test_a_usage_update_before_a_provider_failure_does_not_block_the_retry() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_chat/stream_usage_error.sse"), try Fake.sse("openai_chat/text.sse")])
  call = try LLM.stream(provider("openai_chat/stream_usage_error.sse", fake), request())
  events = Ev.collect(call)
  result = LLM.response(call)
  try Fake.next_request(fake)
  try Fake.next_request(fake)
  try Fake.stop(fake)
  usage = 0
  for event in events
    case event
      LLM.Event.UsageUpdate(_) -> usage = usage + 1
      _ -> nil
    end
  end

  try Test.eq(Ev.kind(result), "ok")
  try Test.assert(Ev.texts(events).start_with?("Hello!"), "one answer, got #{Ev.texts(events).inspect}")
  try Test.eq(usage, 2)
  ok()
end

## Context overflow wins over the provider markers: an error that names a provider failure as its type and says
## the prompt does not fit is `llm.context_overflow`, and is not tried again.
def test_a_provider_failure_that_says_the_prompt_does_not_fit_is_context_overflow() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_chat/stream_server_overflow.sse"), try Fake.sse("openai_chat/text.sse")])

  call = try LLM.stream(provider("openai_chat/stream_server_overflow.sse", fake), request())
  _ = Ev.collect(call)
  result = LLM.response(call)
  try Fake.next_request(fake)
  again = fake.seen.recv(0).ok?
  try Fake.stop(fake)
  try Test.eq([Ev.kind(result), "#{again}"], [OVERFLOW, "false"])
  ok()
end

def test_an_error_in_the_stream_that_says_the_prompt_does_not_fit_is_context_overflow() -> Result[Void]
  for name in [
    "anthropic/stream_context_overflow.sse", "openai_chat/stream_context_overflow.sse",
    "openai_responses/stream_context_overflow.sse",
  ]
    fake = try Fake.start([try Fake.sse(name)])
    result = LLM.response(try LLM.stream(provider(name, fake), request()))
    try Fake.stop(fake)
    try Test.eq([name, Ev.kind(result)], [name, OVERFLOW])
  end

  ok()
end

private

def refused(result: Result[LLM.Stream]) -> String
  case result
    ok(call) -> Ev.kind(LLM.response(call))
    error(e) -> e.kind
  end
end

def test_a_parsed_message_is_cut_short_and_holds_no_image_data() -> Result[Void]
  echo = "bad image data:image/png;base64,#{"QUJD" * 5000} and more"
  body = JSON.encode(JSON.from({"error": {"message": echo}})).bytes
  e = try failure(400, body)
  try Test.eq(e.kind, INVALID)
  try Test.eq(e.message.include?("QUJDQUJD"), false)
  Test.eq(e.message.length < 600, true)
end

def failure(status: Int, body: Bytes) -> Result[Error]
  result: Result[Void] = Errors.from_status(status, [], body)
  case result
    ok(_) -> error("expected an error for HTTP #{status}")
    error(e) -> ok(e)
  end
end

def chat_models() -> List[LLM.Model] = [LLM.Model(id: "qwen2.5-0.5b-instruct", context: some(4096))]

## The raw peer of the pool-slot test: a stream that fails in the stream with its body left open (the client
## cancels it), the retried stream answering with its terminating chunk withheld until `finish`, then the models
## call on that same second connection.
def serve_retry_peer(listener: TCP.Listener, bodies: List[Bytes], finish: Channel[Bool]) -> Result[Void]
  first = try TCP.accept(listener, 1500)
  try peer_request(first)
  try peer_chunk(first, bodies[0])
  second = try TCP.accept(listener, 1500)
  try peer_request(second)
  try peer_chunk(second, bodies[1])
  _ = try finish.recv(1500)
  try TCP.send(second, "0\r\n\r\n", 1500)
  try peer_request(second)
  try peer_response(second, bodies[2])
  TCP.close(first)
  TCP.close(second)
  ok()
end

def peer_request(socket: TCP.Socket) -> Result[Void]
  _ = try TCP.read_line(socket, 1500)
  headers: Map[String, String] = {}
  while true
    line = (try TCP.read_line(socket, 1500)).strip
    break if line.empty?

    parts = line.split(":")
    headers = headers.put(parts[0].downcase, parts.drop(1).join(":").strip)
  end

  remaining = try headers.get("content-length").unwrap_or("0").to_i
  while remaining > 0
    piece = try TCP.recv_bytes(socket, remaining, 1500)
    return error("the request ended before its content length") if piece.empty?

    remaining = remaining - piece.size
  end

  ok()
end

def peer_chunk(socket: TCP.Socket, body: Bytes) -> Result[Void]
  try TCP.send(
    socket,
    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n",
    1500,
  )

  try TCP.send(socket, "#{format("%x", body.size)}\r\n", 1500)
  try TCP.send_bytes(socket, body, 1500)
  TCP.send(socket, "\r\n", 1500)
end

def peer_response(socket: TCP.Socket, body: Bytes) -> Result[Void]
  try TCP.send(
    socket,
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.size}\r\n\r\n",
    1500,
  )

  TCP.send_bytes(socket, body, 1500)
end

def request() -> LLM.Request = LLM.Request(model: MODEL, messages: [Ev.user("Say hello.")])

def provider(name: String, fake: Fake.Fake) -> LLM.Provider
  provider_with(name, fake, LLM.Options(timeout_ms: 5000, retry_base_ms: 1))
end

def provider_with(name: String, fake: Fake.Fake, options: LLM.Options) -> LLM.Provider
  case name.split("/")[0]
    "anthropic" -> LLM.anthropic(fake.url, KEY, options)
    "openai_responses" -> LLM.openai_responses(fake.url, KEY, options)
    _ -> LLM.openai_chat(fake.url, KEY, options)
  end
end
