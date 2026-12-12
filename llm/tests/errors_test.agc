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

def failure(status: Int, body: Bytes) -> Result[Error]
  result: Result[Void] = Errors.from_status(status, [], body)
  case result
    ok(_) -> error("expected an error for HTTP #{status}")
    error(e) -> ok(e)
  end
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
