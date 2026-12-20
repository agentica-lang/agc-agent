## The `openai_chat` provider: `POST BASE/chat/completions` with `stream: true`, as llama.cpp's `llama-server`,
## Fireworks, OpenRouter and OpenAI serve it.

import Api from "api"
import Http from "http"
import Wire from "openai_chat_wire"

## The provider for an API at `base_url` (such as `http://127.0.0.1:8080/v1`). An empty `api_key` sends no
## `Authorization` header.
def openai_chat(base_url: String, api_key: String = "", options: Http.Options = Http.Options()) -> Api.Provider
  Http.provider_at(
    "openai_chat",
    "/chat/completions",
    base_url,
    api_key,
    options,
    &Wire.request_body,
    &Wire.new_turn,
    &Wire.take,
    &Wire.ended?,
    &Wire.finish,
  )
end
