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
  options = LLM.Options(timeout_ms: 5000, retry_base_ms: 1)
  case name.split("/")[0]
    "anthropic" -> LLM.anthropic(fake.url, KEY, options)
    "openai_responses" -> LLM.openai_responses(fake.url, KEY, options)
    _ -> LLM.openai_chat(fake.url, KEY, options)
  end
end
