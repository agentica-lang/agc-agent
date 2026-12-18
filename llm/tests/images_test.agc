import LLM from "../src/llm"
import Ev from "support/events"
import Fake from "support/fake_api"

KEY = "test-key"
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
JPEG = "/9j/4AAQSkZJRgABAQ"

def message() -> LLM.Message
  LLM.Message(
    role: LLM.Role.User,
    content: [
      Ev.text_block("Compare"),
      LLM.Block.Image(LLM.ImagePart(media_type: "image/png", data: PNG)),
      Ev.text_block("with"),
      LLM.Block.Image(LLM.ImagePart(media_type: "image/jpeg", data: JPEG)),
    ],
  )
end

def first_content(body: JSON.Value, key: String) -> Result[JSON.Value]
  items = try JSON.list(try JSON.get(body, key))
  JSON.get(items[0], "content")
end

def sent(provider: LLM.Provider, fake: Fake.Fake, given: LLM.Message) -> Result[JSON.Value]
  call = try LLM.stream(provider, LLM.Request(model: "m", messages: [given], max_tokens: some(8)))
  _ = Ev.collect(call)
  _ = try LLM.response(call)
  seen = try Fake.next_request(fake)
  try Fake.stop(fake)
  JSON.parse(seen.body)
end

# The text and the two images of a message reach each wire in the order of its blocks, as the provider takes them.
def test_anthropic_sends_text_and_images_in_order() -> Result[Void]
  fake = try Fake.start([try Fake.sse("anthropic/text.sse")])
  body = try sent(LLM.anthropic(fake.url, KEY, LLM.Options(timeout_ms: 5000, retry_base_ms: 1)), fake, message())
  expected = <<~JSON
    [{"type": "text", "text": "Compare"},
     {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "#{PNG}"}},
     {"type": "text", "text": "with"},
     {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "#{JPEG}"}}]
  JSON
  Test.eq(try first_content(body, "messages"), try JSON.parse(expected))
end

def test_chat_completions_sends_text_and_images_in_order() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_chat/text.sse")])
  body = try sent(LLM.openai_chat(fake.url, KEY, LLM.Options(timeout_ms: 5000, retry_base_ms: 1)), fake, message())
  expected = <<~JSON
    [{"type": "text", "text": "Compare"},
     {"type": "image_url", "image_url": {"url": "data:image/png;base64,#{PNG}"}},
     {"type": "text", "text": "with"},
     {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,#{JPEG}"}}]
  JSON
  Test.eq(try first_content(body, "messages"), try JSON.parse(expected))
end

def test_responses_sends_text_and_images_in_order() -> Result[Void]
  fake = try Fake.start([try Fake.sse("openai_responses/text.sse")])
  body = try sent(
    LLM.openai_responses(fake.url, KEY, LLM.Options(timeout_ms: 5000, retry_base_ms: 1)),
    fake,
    message(),
  )

  expected = <<~JSON
    [{"type": "input_text", "text": "Compare"},
     {"type": "input_image", "image_url": "data:image/png;base64,#{PNG}"},
     {"type": "input_text", "text": "with"},
     {"type": "input_image", "image_url": "data:image/jpeg;base64,#{JPEG}"}]
  JSON
  Test.eq(try first_content(body, "input"), try JSON.parse(expected))
end

# An image that a tool read goes with its result: inside it where the API takes one, in a user message after the
# results for chat completions.
def test_the_image_of_a_tool_result_reaches_each_wire() -> Result[Void]
  options = LLM.Options(timeout_ms: 5000, retry_base_ms: 1)
  fake = try Fake.start([try Fake.sse("anthropic/text.sse")])
  expected = <<~JSON
    [{"role": "user", "content": [{"type": "tool_result", "tool_use_id": "c1", "content": [
      {"type": "text", "text": "[image]"},
      {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "#{PNG}"}}]}]}]
  JSON
  body = try sent(LLM.anthropic(fake.url, KEY, options), fake, read_image())
  try Test.eq(try JSON.get(body, "messages"), try JSON.parse(expected))

  fake = try Fake.start([try Fake.sse("openai_chat/text.sse")])
  expected = <<~JSON
    [{"role": "tool", "tool_call_id": "c1", "content": "[image]"},
     {"role": "user", "content": [{"type": "image_url", "image_url": {"url": "data:image/png;base64,#{PNG}"}}]}]
  JSON
  body = try sent(LLM.openai_chat(fake.url, KEY, options), fake, read_image())
  try Test.eq(try JSON.get(body, "messages"), try JSON.parse(expected))

  fake = try Fake.start([try Fake.sse("openai_responses/text.sse")])
  expected = <<~JSON
    [{"type": "function_call_output", "call_id": "c1", "output": [
      {"type": "input_text", "text": "[image]"},
      {"type": "input_image", "image_url": "data:image/png;base64,#{PNG}"}]}]
  JSON
  body = try sent(LLM.openai_responses(fake.url, KEY, options), fake, read_image())
  Test.eq(try JSON.get(body, "input"), try JSON.parse(expected))
end

def read_image() -> LLM.Message
  image = LLM.ImagePart(media_type: "image/png", data: PNG)
  result = LLM.ToolOutput(tool_use_id: "c1", content: "[image]", images: [image])
  LLM.Message(role: LLM.Role.User, content: [LLM.Block.ToolResult(result)])
end
