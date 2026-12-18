import HTTP from "std/http"
import LLM from "../src/llm"
import Ev from "support/events"
import Fake from "support/fake_api"

MODEL = "qwen2.5-0.5b-instruct"
KEY = "test-key"
READ_FILE_SCHEMA = (
  "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}}," +
  "\"required\":[\"path\"]}"
)

def test_streams_text_and_sends_the_request() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/text.sse")])
  request = LLM.Request(
    model: MODEL,
    system: "Answer in one short sentence.",
    messages: [Ev.user("Say hello.")],
    max_tokens: some(32),
    temperature: some(0.0),
    extra: {"store": JSON.from(false)},
  )

  call = try LLM.stream(provider(fake), request)
  events = Ev.collect(call)
  response = try LLM.response(call)
  seen = try Fake.next_request(fake)
  try Fake.stop(fake)
  text = "Hello! It's a good day!"
  item_id = "msg_wqc4r8RrRgqRa7EVqqSebgLNB9yUjlfh"
  try Test.eq(Ev.texts(events), text)
  try Test.eq(events[0], LLM.Event.TextDelta(LLM.Piece(index: 0, text: "Hello", item_id: item_id)))
  try Test.eq(events.last, LLM.Event.Stop(LLM.StopReason.EndTurn))
  replay = try JSON.parse("{\"id\": \"#{item_id}\", \"status\": \"completed\"}")
  try Test.eq(response.message.content, [LLM.Block.Text(LLM.TextPart(text: text, replay: some(replay)))])
  try Test.eq(response.usage, LLM.Usage(input: 22, output: 9))
  try Test.eq(response.id, "resp_LNUiJlrkTe61bkFFnOTExTPJXSuLRUsw")
  try Test.eq([seen.method, seen.path], ["POST", "/v1/responses"])
  try Test.eq(HTTP.header_values(seen.headers, "authorization"), ["Bearer #{KEY}"])
  expected = <<~JSON
    {"model": "qwen2.5-0.5b-instruct", "max_output_tokens": 32, "stream": true, "temperature": 0.0, "store": false,
     "instructions": "Answer in one short sentence.",
     "input": [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Say hello."}]}]}
  JSON
  Test.eq(JSON.parse(seen.body), JSON.parse(expected))
end

# The call goes back with its item id, its call_id and its arguments as the model wrote them.
def test_streams_a_tool_call_in_pieces_and_sends_it_back() -> Result[Void]
  replies = [try Fake.sse("openai_responses/tool_call.sse", piece_bytes: 3), try Fake.sse("openai_responses/text.sse")]
  fake = try Fake.start(replies)
  tool = LLM.Tool(
    name: "read_file",
    description: "Read a file of the project.",
    input_schema: try JSON.parse(READ_FILE_SCHEMA),
  )

  ask = Ev.user("Read the first 10 lines of README.md.")
  request = LLM.Request(model: MODEL, messages: [ask], tools: [tool], tool_choice: LLM.ToolChoice.Required)
  call = try LLM.stream(provider(fake), request)
  events = Ev.collect(call)
  response = try LLM.response(call)
  first = try Fake.next_request(fake)
  item = "fc_CeNRDe1rL888N7ebWb3qSDMgBVGJX8dy"
  call_id = "call_CeNRDe1rL888N7ebWb3qSDMgBVGJX8dy"
  arguments = "{\"path\": \"README.md\", \"limit\": 10}"
  try Test.eq(
    events[0],
    LLM.Event.ToolUseStart(LLM.ToolStart(index: 0, id: call_id, name: "read_file", item_id: item)),
  )

  try Test.eq(Ev.input_pieces(events).join(""), arguments)
  try Test.eq(response.stop_reason, LLM.StopReason.ToolUse)
  tool_call = LLM.ToolCall(
    id: call_id,
    name: "read_file",
    arguments: arguments,
    input: try JSON.parse(arguments),
    replay: some(try JSON.parse("{\"id\": \"#{item}\"}")),
  )

  try Test.eq(response.message.content, [LLM.Block.ToolUse(tool_call)])
  tools = <<~JSON
    [{"type": "function", "name": "read_file", "description": "Read a file of the project.",
      "parameters": {"type": "object", "properties": {"path": {"type": "string"}, "limit": {"type": "integer"}},
                     "required": ["path"]}}]
  JSON
  try Test.eq(JSON.get(try JSON.parse(first.body), "tools"), JSON.parse(tools))
  try Test.eq(JSON.get(try JSON.parse(first.body), "tool_choice"), ok(JSON.from("required")))
  result = LLM.Block.ToolResult(LLM.ToolOutput(tool_use_id: call_id, content: "no such file", is_error: true))
  again = request.with(messages: [ask, response.message, LLM.Message(role: LLM.Role.User, content: [result])])
  _ = try LLM.response(try LLM.stream(provider(fake), again))
  second = try Fake.next_request(fake)
  try Fake.stop(fake)
  expected = <<~JSON
    [{"type": "message", "role": "user",
      "content": [{"type": "input_text", "text": "Read the first 10 lines of README.md."}]},
     {"type": "function_call", "id": "fc_CeNRDe1rL888N7ebWb3qSDMgBVGJX8dy",
      "call_id": "call_CeNRDe1rL888N7ebWb3qSDMgBVGJX8dy",
      "name": "read_file", "arguments": "{\\"path\\": \\"README.md\\", \\"limit\\": 10}"},
     {"type": "function_call_output", "call_id": "call_CeNRDe1rL888N7ebWb3qSDMgBVGJX8dy",
      "output": "Error: no such file"}]
  JSON
  Test.eq(JSON.get(try JSON.parse(second.body), "input"), JSON.parse(expected))
end

# A reasoning item goes back as it came, `encrypted_content` included; a message keeps its id and Codex `phase`.
def test_reasoning_items_and_message_phase_round_trip() -> Result[Void]
  replies = [
    try Fake.sse("openai_responses/encrypted_reasoning.sse", piece_bytes: 11),
    try Fake.sse("openai_responses/text.sse"),
  ]

  fake = try Fake.start(replies)
  ask = Ev.user("Read README.md.")
  call = try LLM.stream(provider(fake), LLM.Request(model: MODEL, messages: [ask]))
  events = Ev.collect(call)
  response = try LLM.response(call)
  try Test.eq(events.map { |e| Ev.thinking_of(e) }.join(""), "Need the README first.\n\nThen answer.")
  try Test.eq(response.stop_reason, LLM.StopReason.ToolUse)
  try Test.eq(response.usage, LLM.Usage(input: 20, output: 40, cache_read: 100, reasoning: 25))
  _ = try LLM.response(try LLM.stream(provider(fake), LLM.Request(model: MODEL, messages: [ask, response.message])))
  _ = try Fake.next_request(fake)
  second = try Fake.next_request(fake)
  try Fake.stop(fake)
  expected = <<~JSON
    [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Read README.md."}]},
     {"id": "rs_hand_1", "type": "reasoning",
      "summary": [{"type": "summary_text", "text": "Need the README first."},
                  {"type": "summary_text", "text": "Then answer."}],
      "encrypted_content": "gAAAAABoHandMadeOpaqueReasoning=="},
     {"type": "message", "role": "assistant", "id": "msg_hand_1", "phase": "commentary", "status": "completed",
      "content": [{"type": "output_text", "text": "Reading it.", "annotations": []}]},
     {"type": "function_call", "id": "fc_hand_1", "call_id": "call_hand_1", "name": "read_file",
      "arguments": "{\\"path\\": \\"README.md\\"}"}]
  JSON
  Test.eq(JSON.get(try JSON.parse(second.body), "input"), JSON.parse(expected))
end

# With `store: false` the API has none of the items: they go back without their ids (a message without its status),
# the reasoning by its `encrypted_content` and the call by its `call_id`.
def test_unstored_items_go_back_without_their_ids() -> Result[Void]
  fake = try Fake.start([
    try Fake.sse("openai_responses/encrypted_reasoning.sse"),
    try Fake.sse("openai_responses/text.sse"),
  ])

  ask = Ev.user("Read README.md.")
  request = LLM.Request(model: MODEL, messages: [ask], extra: {"store": JSON.from(false)})
  response = try LLM.response(try LLM.stream(provider(fake), request))
  input = try second_input(fake, request.with(messages: [ask, response.message]))
  expected = <<~JSON
    [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Read README.md."}]},
     {"type": "reasoning",
      "summary": [{"type": "summary_text", "text": "Need the README first."},
                  {"type": "summary_text", "text": "Then answer."}],
      "encrypted_content": "gAAAAABoHandMadeOpaqueReasoning=="},
     {"type": "message", "role": "assistant", "phase": "commentary",
      "content": [{"type": "output_text", "text": "Reading it.", "annotations": []}]},
     {"type": "function_call", "call_id": "call_hand_1", "name": "read_file",
      "arguments": "{\\"path\\": \\"README.md\\"}"}]
  JSON
  Test.eq(ok(JSON.array(input)), JSON.parse(expected))
end

# With the items kept (no `store: false`), a reasoning item goes back by its id, less its empty `encrypted_content`.
def test_a_stored_reasoning_item_goes_back_by_its_id() -> Result[Void]
  fake = try Fake.start([
    try Fake.sse("openai_responses/reasoning.sse", piece_bytes: 64),
    try Fake.sse("openai_responses/text.sse"),
  ])

  ask = Ev.user("What is 2 + 3?")
  request = LLM.Request(model: "qwen3-0.6b", messages: [ask])
  response = try LLM.response(try LLM.stream(provider(fake), request))
  input = try second_input(fake, request.with(messages: [ask, response.message]))
  types = ["message", "reasoning", "message"].map { |t| ok(JSON.from(t)) }
  try Test.eq(input.map { |i| JSON.get(i, "type") }, types)

  try Test.eq(JSON.get(input[1], "id"), ok(JSON.from("rs_n2Ggmx010IPAjBElQCLbfV90vvvkl5B1")))
  Test.error?(JSON.get(input[1], "encrypted_content"))
end

# With `store: false`, a reasoning item without `encrypted_content` is dropped, and the other items of its turn lose
# their ids (and a message its status); the call keeps its `call_id`. The thinking of another API (Anthropic) is
# dropped.
def test_an_unstored_reasoning_item_is_dropped_with_the_ids_of_its_turn() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/text.sse")])
  reasoning = try JSON.parse(
    "{\"type\": \"reasoning\", \"id\": \"rs_1\", \"summary\": [], \"encrypted_content\": null}",
  )

  claude = try JSON.parse("{\"type\": \"thinking\", \"thinking\": \"x\", \"signature\": \"sig\"}")
  turn = LLM.Message(
    role: LLM.Role.Assistant,
    content: [
      LLM.Block.Thinking(LLM.ThinkingPart(text: "x", replay: some(claude))),
      LLM.Block.Thinking(LLM.ThinkingPart(text: "", replay: some(reasoning))),
      LLM.Block.Text(
        LLM.TextPart(
          text: "Reading it.",
          replay: some(try JSON.parse("{\"id\": \"msg_1\", \"status\": \"completed\"}")),
        ),
      ),
      LLM.Block.ToolUse(
        LLM.ToolCall(
          id: "call_1",
          name: "read_file",
          arguments: "{}",
          input: JSON.object({}),
          replay: some(try JSON.parse("{\"id\": \"fc_1\"}")),
        ),
      ),
    ],
  )

  result = LLM.Block.ToolResult(LLM.ToolOutput(tool_use_id: "call_1", content: "hi"))
  ask = Ev.user("Read it.")
  messages = [ask, turn, LLM.Message(role: LLM.Role.User, content: [result])]
  request = LLM.Request(model: MODEL, messages: messages, extra: {"store": JSON.from(false)})
  _ = try LLM.response(try LLM.stream(provider(fake), request))
  body = try JSON.parse((try Fake.next_request(fake)).body)
  try Fake.stop(fake)
  expected = <<~JSON
    [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Read it."}]},
     {"type": "message", "role": "assistant",
      "content": [{"type": "output_text", "text": "Reading it.", "annotations": []}]},
     {"type": "function_call", "call_id": "call_1", "name": "read_file", "arguments": "{}"},
     {"type": "function_call_output", "call_id": "call_1", "output": "hi"}]
  JSON
  Test.eq(JSON.get(body, "input"), JSON.parse(expected))
end

# A message with no id that mixes text and a refusal goes back with both parts, in order.
def test_a_mixed_refusal_without_an_id_keeps_its_parts() -> Result[Void]
  fake = try Fake.start([
    try Fake.sse("openai_responses/mixed_refusal.sse"),
    try Fake.sse("openai_responses/text.sse"),
  ])

  ask = Ev.user("Help me.")
  request = LLM.Request(model: MODEL, messages: [ask])
  response = try LLM.response(try LLM.stream(provider(fake), request))
  try Test.eq(response.stop_reason, LLM.StopReason.Refusal)
  input = try second_input(fake, request.with(messages: [ask, response.message]))
  expected = <<~JSON
    {"type": "message", "role": "assistant",
     "content": [{"type": "output_text", "text": "Sure. ", "annotations": []},
                 {"type": "refusal", "refusal": "But not that."}]}
  JSON
  Test.eq(ok(input.last), JSON.parse(expected))
end

# A refusal streams as text, stops with Refusal and goes back as a refusal part.
def test_a_refusal_stops_with_refusal_and_round_trips() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/refusal.sse"), try Fake.sse("openai_responses/text.sse")])
  ask = Ev.user("Help me.")
  request = LLM.Request(model: MODEL, messages: [ask])
  call = try LLM.stream(provider(fake), request)
  events = Ev.collect(call)
  response = try LLM.response(call)
  input = try second_input(fake, request.with(messages: [ask, response.message]))
  try Test.eq(Ev.texts(events), "I can't help with that.")
  try Test.eq(response.stop_reason, LLM.StopReason.Refusal)
  expected = <<~JSON
    {"type": "message", "role": "assistant", "id": "msg_hand_2", "status": "completed",
     "content": [{"type": "refusal", "refusal": "I can't help with that."}]}
  JSON
  Test.eq(ok(input.last), JSON.parse(expected))
end

# `effort` and a `reasoning` object of `extra` merge; `seed` is not sent.
def test_extra_reasoning_merges_with_effort_and_seed_is_not_sent() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/text.sse")])
  request = LLM.Request(
    model: MODEL,
    messages: [Ev.user("Say hello.")],
    effort: some("low"),
    seed: some(7),
    extra: {"reasoning": try JSON.parse("{\"summary\": \"auto\"}")},
  )

  _ = try LLM.response(try LLM.stream(provider(fake), request))
  body = try JSON.parse((try Fake.next_request(fake)).body)
  try Fake.stop(fake)
  try Test.eq(JSON.get(body, "reasoning"), JSON.parse("{\"effort\": \"low\", \"summary\": \"auto\"}"))
  Test.error?(JSON.get(body, "seed"))
end

def test_streams_reasoning_text_as_thinking() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/reasoning.sse", piece_bytes: 64)])
  call = try LLM.stream(provider(fake), LLM.Request(model: "qwen3-0.6b", messages: [Ev.user("What is 2 + 3?")]))
  events = Ev.collect(call)
  response = try LLM.response(call)
  try Fake.stop(fake)
  thinking = events.map { |e| Ev.thinking_of(e) }.join("")
  try Test.assert(thinking.length > 100, "short thinking: #{thinking}")
  try Test.eq(response.message.content.size, 2)
  case response.message.content[0]
    LLM.Block.Thinking(part) ->
      try Test.eq(part.text, thinking)
      replay = try part.replay.to_result("no replay")
      Test.eq(JSON.get(replay, "id"), ok(JSON.from("rs_n2Ggmx010IPAjBElQCLbfV90vvvkl5B1")))
    _ -> error("expected thinking first")
  end
end

def test_a_custom_tool_call_keeps_its_raw_input() -> Result[Void]
  fake = try Fake.start([
    try Fake.sse("openai_responses/custom_tool_call.sse", piece_bytes: 9),
    try Fake.sse("openai_responses/text.sse"),
  ])

  patch_tool = LLM.Tool(
    name: "apply_patch",
    description: "Edit files.",
    input_schema: JSON.object({}),
    kind: LLM.ToolKind.Custom,
  )

  ask = Ev.user("Add hello.txt.")
  request = LLM.Request(model: MODEL, messages: [ask], tools: [patch_tool])
  response = try LLM.response(try LLM.stream(provider(fake), request))
  patch = "*** Begin Patch\n*** Add File: hello.txt\n+hello\n*** End Patch"
  try Test.eq(response.stop_reason, LLM.StopReason.ToolUse)
  tool_call = LLM.ToolCall(
    id: "call_hand_2",
    name: "apply_patch",
    arguments: patch,
    input: JSON.object({}),
    kind: LLM.ToolKind.Custom,
    replay: some(try JSON.parse("{\"id\": \"ctc_hand_1\"}")),
  )

  try Test.eq(response.message.content, [LLM.Block.ToolUse(tool_call)])
  result = LLM.Block.ToolResult(LLM.ToolOutput(tool_use_id: "call_hand_2", content: "done"))
  again = request.with(messages: [ask, response.message, LLM.Message(role: LLM.Role.User, content: [result])])
  _ = try LLM.response(try LLM.stream(provider(fake), again))
  first = try Fake.next_request(fake)
  second = try Fake.next_request(fake)
  try Fake.stop(fake)
  tools = "[{\"type\": \"custom\", \"name\": \"apply_patch\", \"description\": \"Edit files.\"}]"
  try Test.eq(JSON.get(try JSON.parse(first.body), "tools"), JSON.parse(tools))
  expected = <<~JSON
    [{"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Add hello.txt."}]},
     {"type": "custom_tool_call", "id": "ctc_hand_1", "call_id": "call_hand_2", "name": "apply_patch",
      "input": "*** Begin Patch\\n*** Add File: hello.txt\\n+hello\\n*** End Patch"},
     {"type": "custom_tool_call_output", "call_id": "call_hand_2", "output": "done"}]
  JSON
  Test.eq(JSON.get(try JSON.parse(second.body), "input"), JSON.parse(expected))
end

def test_parallel_tool_calls_stay_apart() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/parallel_tool_calls.sse", piece_bytes: 5)])
  call = try LLM.stream(
    provider(fake),
    LLM.Request(model: MODEL, messages: [Ev.user("Read README.md and AGENTS.md.")]),
  )

  events = Ev.collect(call)
  response = try LLM.response(call)
  try Fake.stop(fake)
  try Test.eq(response.message.content.map { |b| Ev.path_of(b) }, ["README.md", "AGENTS.md"])
  Test.eq(Ev.starts(events), [0, 1])
end

def test_incomplete_for_max_output_tokens_is_max_tokens() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/length.sse")])
  response = try LLM.response(try LLM.stream(provider(fake), LLM.Request(model: MODEL, messages: [Ev.user("Count.")])))
  try Fake.stop(fake)
  try Test.eq(response.stop_reason, LLM.StopReason.MaxTokens)
  try Test.eq(response.usage, LLM.Usage(input: 19, output: 4, cache_read: 18))
  Test.eq(response.message.content.map { |b| Ev.text_of_block(b) }, ["Sure, here are"])
end

def test_a_failed_response_of_the_server_is_llm_server() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/stream_error.sse")])
  call = try LLM.stream(provider(fake), LLM.Request(model: MODEL, messages: [Ev.user("Say hello.")]))
  events = Ev.collect(call)
  result = LLM.response(call)
  try Fake.stop(fake)
  try Test.eq(Ev.texts(events), "Hello!")
  Test.eq(Ev.kind(result), "llm.server")
end

def test_a_429_is_tried_again_and_a_401_is_not() -> Result[Void]
  wait = [HTTP.Header(name: "Retry-After", value: "0")]
  fake = try Fake.start([
    try Fake.json(429, "openai_chat/rate_limited.json", headers: wait),
    try Fake.sse("openai_responses/text.sse"),
    try Fake.json(401, "openai_chat/unauthorized.json"),
    try Fake.sse("openai_responses/text.sse"),
  ])

  request = LLM.Request(model: MODEL, messages: [Ev.user("Say hello.")])
  response = try LLM.response(try LLM.stream(provider(fake), request))
  denied = LLM.stream(provider(fake), request)
  try Fake.stop(fake)
  try Test.eq(response.stop_reason, LLM.StopReason.EndTurn)
  case denied
    ok(_) -> error("expected llm.auth")
    error(e) -> Test.eq([e.kind, e.message], ["llm.auth", "llm: HTTP 401: Invalid API Key"])
  end
end

def test_a_cut_stream_is_llm_protocol() -> Result[Void]
  body = try Fake.fixture("openai_responses/text.sse")
  fake = try Fake.start([Fake.Reply(status: 200, body: body.take(body.size / 2), piece_bytes: 100, cut: true)])
  result = LLM.response(try LLM.stream(provider(fake), LLM.Request(model: MODEL, messages: [Ev.user("Say hello.")])))
  try Fake.stop(fake)
  Test.eq(Ev.kind(result), "llm.protocol")
end

def test_cancel_stops_the_stream() -> Result[Void]
  fake = try Fake.start([try Fake.sse_long("openai_responses/reasoning.sse")])
  call = try LLM.stream(provider(fake), LLM.Request(model: MODEL, messages: [Ev.user("What is 2 + 3?")]))
  _ = call.events.recv(5000)
  LLM.cancel(call)
  result = LLM.response(call)
  left = fake.left.recv(5000)
  try Fake.stop(fake)
  try Test.eq(left, ok(true))
  Test.eq(Ev.kind(result), "llm.cancelled")
end

# Codex: the token, the account and the turn state in the headers, no `max_output_tokens`, the system prompt as the
# first input item, and its own shape of the model list.
def test_codex_sends_its_headers_without_max_output_tokens_and_lists_its_models() -> Result[Void]
  fake = try Fake.start([
    try with_state("openai_responses/text.sse", "ts-2"),
    try Fake.json(200, "openai_responses/codex_models.json"),
  ])

  codex = LLM.codex(fake.url, KEY, "acct-1", LLM.Options(timeout_ms: 5000, retry_base_ms: 1))
  request = LLM.Request(
    model: MODEL,
    system: "Be brief.",
    messages: [Ev.user("Say hello.")],
    max_tokens: some(32),
    cache_key: "s1",
    turn_state: "ts-1",
  )

  response = try LLM.response(try LLM.stream(codex, request))
  models = try LLM.models(codex)
  call = try Fake.next_request(fake)
  listing = try Fake.next_request(fake)
  try Fake.stop(fake)
  try Test.eq([call.method, call.path], ["POST", "/v1/responses"])
  try Test.eq(HTTP.header_values(call.headers, "authorization"), ["Bearer #{KEY}"])
  try Test.eq(HTTP.header_values(call.headers, "chatgpt-account-id"), ["acct-1"])
  try Test.eq(HTTP.header_values(call.headers, "originator"), ["llm-async-codex"])
  try Test.eq([HTTP.header_values(call.headers, "x-codex-turn-state"), [response.turn_state]], [["ts-1"], ["ts-1"]])
  expected = <<~JSON
    {"model": "qwen2.5-0.5b-instruct", "stream": true, "prompt_cache_key": "s1",
     "input": [{"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "Be brief."}]},
               {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Say hello."}]}]}
  JSON
  try Test.eq(JSON.parse(call.body), JSON.parse(expected))
  try Test.eq(listing.target, "/v1/models?client_version=0.177.4")
  Test.eq(
    models,
    [
      LLM.Model(id: "gpt-6.2-sol", context: some(500000)),
      LLM.Model(id: "gpt-5.1-codex", context: some(272000)),
      LLM.Model(id: "gpt-5.1-codex-mini", context: some(272000)),
    ],
  )
end

# The state comes with the head of the response: a try after a stream that failed sends it.
def test_codex_keeps_the_turn_state_of_a_stream_that_failed() -> Result[Void]
  fake = try Fake.start([
    try with_state("openai_responses/stream_server_error.sse", "ts-1"),
    try with_state("openai_responses/text.sse", "ts-2"),
  ])

  codex = LLM.codex(fake.url, KEY, "acct-1", LLM.Options(timeout_ms: 5000, retry_base_ms: 1))
  response = try LLM.response(try LLM.stream(codex, LLM.Request(model: MODEL, messages: [Ev.user("Say hello.")])))
  calls = [try Fake.next_request(fake), try Fake.next_request(fake)]
  try Fake.stop(fake)
  try Test.eq(calls.map { |call| HTTP.header_values(call.headers, "x-codex-turn-state") }, [[], ["ts-1"]])
  Test.eq(response.turn_state, "ts-1")
end

# A body of many pieces arrives whole, also on the try after a failed one.
def test_a_gzip_body_is_the_plain_one_compressed() -> Result[Void]
  fake = try Fake.start([
    try Fake.sse("openai_responses/text.sse"),
    try Fake.sse("openai_responses/stream_server_error.sse"),
    try Fake.sse("openai_responses/text.sse"),
  ])

  text = (0...100_000).to_a.map { |n| "línea #{n} of the history" }.join("\n")
  request = LLM.Request(model: MODEL, messages: [Ev.user(text)])
  options = LLM.Options(timeout_ms: 5000, retry_base_ms: 1)
  for gzip in [false, true]
    codex = LLM.codex(fake.url, KEY, "acct-1", options.with(gzip: gzip))
    _ = try LLM.response(try LLM.stream(codex, request))
  end

  seen = [try Fake.next_request(fake), try Fake.next_request(fake), try Fake.next_request(fake)]
  try Fake.stop(fake)
  encodings = seen.map { |call| HTTP.header_values(call.headers, "content-encoding") }
  try Test.eq(encodings, [[], ["gzip"], ["gzip"]])
  try Test.assert(seen[0].body.bytesize > 2_097_152, "the body is too small to take many pieces")
  Test.assert(seen.all? { |call| call.body == seen[0].body }, "a compressed body is not the plain one")
end

private

def with_state(fixture: String, state: String) -> Result[Fake.Reply]
  reply = try Fake.sse(fixture)
  ok(reply.with(headers: reply.headers.push(HTTP.Header(name: "x-codex-turn-state", value: state))))
end

# Sends `request` as the second call and returns its `input`; the fake stops.
def second_input(fake: Fake.Fake, request: LLM.Request) -> Result[List[JSON.Value]]
  _ = try LLM.response(try LLM.stream(provider(fake), request))
  _ = try Fake.next_request(fake)
  second = try Fake.next_request(fake)
  try Fake.stop(fake)
  input: List[JSON.Value] = JSON.list(try JSON.get(try JSON.parse(second.body), "input")).unwrap_or([])
  ok(input)
end

def provider(fake: Fake.Fake) -> LLM.Provider
  LLM.openai_responses(fake.url, KEY, LLM.Options(timeout_ms: 5000, retry_base_ms: 1))
end
