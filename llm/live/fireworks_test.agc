## Real calls to Fireworks, which cost money: only `make live-fireworks`, with the owner's yes, never in CI. They read
## `FIREWORKS_API_KEY` and `FIREWORKS_MODEL`, and never print the key.

import LLM from "../src/llm"

BASE_URL = "https://api.fireworks.ai/inference/v1"

# A 48 by 48 PNG of plain red.
RED = (
  "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAIAAADYYG7QAAAANklEQVR42u3O" +
  "QQ0AAAgAoetfWls4H2wEoKlXEhISEhISEhISEhISEhISEhISEhISEhISEhK6s98T93mKDkyKAAAAAElFTkSuQmCC"
)

def test_fireworks_chat_streams_text() -> Result[Void]
  key = try System.env("FIREWORKS_API_KEY")
  check(LLM.openai_chat(BASE_URL, key))
end

def test_fireworks_responses_streams_text() -> Result[Void]
  key = try System.env("FIREWORKS_API_KEY")
  check(LLM.openai_responses(BASE_URL, key))
end

# A model that takes images, such as `accounts/fireworks/models/glm-5p3-flash`.
def test_fireworks_chat_names_the_colour_of_an_image() -> Result[Void]
  key = try System.env("FIREWORKS_API_KEY")
  check_image(LLM.openai_chat(BASE_URL, key))
end

def test_fireworks_responses_names_the_colour_of_an_image() -> Result[Void]
  key = try System.env("FIREWORKS_API_KEY")
  check_image(LLM.openai_responses(BASE_URL, key))
end

private

def check_image(provider: LLM.Provider) -> Result[Void]
  model = try System.env("FIREWORKS_MODEL")
  question = LLM.Message(
    role: LLM.Role.User,
    content: [
      LLM.Block.Text(LLM.TextPart(text: "What colour is this image? Answer with the colour's name only.")),
      LLM.Block.Image(LLM.ImagePart(media_type: "image/png", data: RED)),
    ],
  )

  answer = try LLM.response(
    try LLM.stream(provider, LLM.Request(model: model, messages: [question], max_tokens: some(1024))),
  )

  said = answer.message.content.map { |block| said_by(block) }.join("").downcase
  Test.assert(said.include?("red"), "the answer does not name red: #{said.inspect} (#{answer.usage})")
end

def said_by(block: LLM.Block) -> String
  case block
    LLM.Block.Text(part) -> part.text
    _ -> ""
  end
end

def check(provider: LLM.Provider) -> Result[Void]
  model = try System.env("FIREWORKS_MODEL")
  message = LLM.Message(role: LLM.Role.User, content: [LLM.Block.Text(LLM.TextPart(text: "Say hello in one word."))])
  response = try LLM.response(
    try LLM.stream(provider, LLM.Request(model: model, messages: [message], max_tokens: some(64))),
  )

  try Test.assert(not response.message.content.empty?, "no content")
  Test.assert(response.usage.output > 0, "no output tokens")
end
