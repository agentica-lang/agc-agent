## The errors of every provider: a kind under `llm.`, the HTTP status as `code`, and the retry of a call that
## failed before anything of its answer reached the client.

import HTTP from "std/http"
import Regex from "std/regex"

MAX_MESSAGE_CHARS = 500
# What a provider may echo of an image (a `data:` URL, or its base64): never in a message.
LONG_BASE64 = /(data:[A-Za-z0-9.+\/-]*;base64,)?[A-Za-z0-9+\/=]{100,}/
KIND_REQUEST_TOO_LARGE = "llm.request_too_large"
KIND_CONTEXT_OVERFLOW = "llm.context_overflow"
KIND_INVALID_REQUEST = "llm.invalid_request"
KIND_API = "llm.api"
KIND_SERVER = "llm.server"
KIND_OVERLOADED = "llm.overloaded"
## What a provider's refusal says when the prompt does not fit the model's window: OpenAI, Codex, Groq and OpenRouter
## (`context_length_exceeded`), Anthropic (`prompt is too long`, `exceed context limit`), OpenRouter and DeepSeek
## (`maximum context length`), llama-server (`exceeds the available context size`). The last three also say it of an
## input plus `max_tokens` that does not fit.
OVERFLOW_MARKERS = [
  "context_length_exceeded",
  "prompt is too long",
  "exceed context limit",
  "maximum context length",
  "exceeds the available context size",
]
## Kinds worth another try: the request never reached the model, or the API asked to come back.
RETRYABLE = Set.new(["llm.rate_limit", "llm.overloaded", "llm.server", "llm.network"])
## The names a provider gives a failure of its own inside a stream, in the code and type of its error object, per
## wire: `server_error` and `internal_error` (OpenAI chat and responses), `api_error` (Anthropic's 500s), and
## `overloaded_error` or `overloaded` (Anthropic and the compatible APIs).
STREAM_SERVER_MARKERS = ["server_error", "internal_error", "api_error"]
STREAM_OVERLOADED_MARKERS = ["overloaded_error", "overloaded"]

## How a request is tried again: at most `tries` times in all, waiting `base_ms`, then twice as long each time, at
## most `max_ms`. A `Retry-After` that asks for longer is followed as it is, up to `retry_after_max_ms`; one that asks
## for more gives the error at once instead of a wait that long.
struct Retry
  tries: Int = 3
  base_ms: Int = 500
  max_ms: Int = 30_000
  retry_after_max_ms: Int = 120_000
end

## The error of a response that is not a 2xx: `llm.auth` (401, 403), `llm.rate_limit` (429, with `retry_after_ms` in
## `details` when the API sent `Retry-After`), `llm.request_too_large` (413), `llm.overloaded` (503, 529),
## `llm.server` (another 5xx) or `llm.invalid_request`. A 400 whose error says the prompt does not fit is
## `llm.context_overflow`. The message is the API's own when its body has one.
def from_status[T](status: Int, headers: List[HTTP.Header], body: Bytes) -> Result[T]
  message = "llm: HTTP #{status}: #{api_message(body)}"
  case status
    401, 403 -> error(message, kind: "llm.auth", code: status)
    429 -> error(message, kind: "llm.rate_limit", code: status, details: retry_after(headers))
    413 -> error(message, kind: KIND_REQUEST_TOO_LARGE, code: status)
    503, 529 -> error(message, kind: "llm.overloaded", code: status)
    _ if status >= 500 -> error(message, kind: "llm.server", code: status)
    400 -> error(message, kind: bad_request_kind(body), code: status)
    _ -> error(message, kind: KIND_INVALID_REQUEST, code: status)
  end
end

## Whether `text`, an API's refusal, says the prompt does not fit the model's context window.
def overflow?(text: String) -> Bool
  lower = text.downcase
  OVERFLOW_MARKERS.any? { |marker| lower.include?(marker) }
end

## The kind of an error inside a stream. `text` is the code, type and message of the API's error object:
## `llm.context_overflow` when it says the prompt does not fit. `names` is the error's code and type alone:
## `llm.overloaded` or `llm.server` when one of them names a failure of the provider's own
## (`STREAM_OVERLOADED_MARKERS`, `STREAM_SERVER_MARKERS`, matched whole), else `llm.api`. The message never
## decides the last two: a refusal that mentions them in words stays `llm.api`.
def stream_kind(text: String, names: List[String]) -> String
  return KIND_CONTEXT_OVERFLOW if overflow?(text)

  named = names.map { |name| name.strip.downcase }
  return KIND_OVERLOADED if STREAM_OVERLOADED_MARKERS.any? { |marker| named.include?(marker) }
  return KIND_SERVER if STREAM_SERVER_MARKERS.any? { |marker| named.include?(marker) }

  KIND_API
end

## The code and type alone of an API's error object, the values `stream_kind` matches its markers against, or
## the error itself when it is a string: a string error has no code or type fields, so the string is its name.
def error_names(err: JSON.Value) -> List[String]
  case JSON.string(err)
    ok(text) -> [text]
    error(_) -> ["code", "type"].map { |key| field_text(err, key) }
  end
end

## The code, type and message of an API's error object, or the error itself when it is a string: what a refusal says,
## without the values of the request that it echoes.
def error_fields(err: JSON.Value) -> String
  case JSON.string(err)
    ok(text) -> text
    error(_) -> ["code", "type", "message"].map { |key| field_text(err, key) }.join(" ")
  end
end

## Whether a failure is one worth another try: its kind is in `RETRYABLE`.
def retryable?(e: Error) -> Bool = RETRYABLE.include?(e.kind)

## The kind of a failure that cut a stream: a transport timeout (the idle read, or the whole request where a
## transport surfaces that kind) is `llm.network`, worth another try while nothing reached the client; any other
## cut is `llm.protocol`.
def cut_kind(cause_kind: String) -> String
  return "llm.network" if cause_kind == "http_client.timeout.read" or cause_kind == "http_client.timeout.request"

  "llm.protocol"
end

## Calls `attempt` until it succeeds, fails with a kind that is not worth another try, or used its tries.
def with_retry[T](retry: Retry, attempt: Fn[Result[T]]) -> Result[T] = with_retry_if(retry, attempt, &retryable?)

## Calls `attempt` again while it fails with an error `again` accepts, with the waits of `retry`: a stream, for
## instance, whose caller accepted no output yet (`again` reads what reached it).
def with_retry_if[T](retry: Retry, attempt: Fn[Result[T]], again: Fn[Error, Bool]) -> Result[T]
  tries = [retry.tries, 1].max.unwrap!
  wait_ms = backoff(retry, retry.base_ms)
  for n in 1..tries
    result = attempt.call()
    case result
      ok(_) -> return result
      error(e) ->
        asked = asked_ms(e)
        return result if n == tries or not again.call(e) or asked > retry.retry_after_max_ms

        Task.sleep([wait_ms, asked].max.unwrap!)
    end

    wait_ms = backoff(retry, wait_ms * 2)
  end

  # Not reached: the last try returns above.
  error("llm: no try left", kind: "argument")
end

private

def bad_request_kind(body: Bytes) -> String
  return KIND_CONTEXT_OVERFLOW if overflow?(refusal_text(String.from_bytes(body).unwrap_or("")))

  KIND_INVALID_REQUEST
end

# The error of a JSON body; the text itself when it is not JSON.
def refusal_text(text: String) -> String
  case JSON.parse(text)
    ok(json) -> error_fields(JSON.get(json, "error").unwrap_or(json))
    error(_) -> text
  end
end

def field_text(json: JSON.Value, key: String) -> String
  case JSON.get(json, key)
    ok(value) -> JSON.string(value).unwrap_or("")
    error(_) -> ""
  end
end

# `{"error": {"message": ...}}` or `{"error": "..."}`, else the body itself, cut short.
def api_message(body: Bytes) -> String
  text = String.from_bytes(body).unwrap_or("").strip
  message = text
  case error_text(text)
    ok(parsed) -> message = parsed
    error(_) -> nil
  end

  shown = Regex.replace(message, LONG_BASE64, "...").unwrap_or(message)
  shown.slice(0, [shown.length, MAX_MESSAGE_CHARS].min.unwrap!)
end

def error_text(text: String) -> Result[String]
  err = try JSON.get(try JSON.parse(text), "error")
  case JSON.string(err)
    ok(message) -> ok(message)
    error(_) -> JSON.string(try JSON.get(err, "message"))
  end
end

# Only the seconds form of `Retry-After`; an HTTP date asks for nothing.
def retry_after(headers: List[HTTP.Header]) -> Map[String, String]
  values = HTTP.header_values(headers, "retry-after")
  return {} if values.empty?

  case values[0].strip.to_i
    ok(seconds) if seconds >= 0 and seconds <= 86_400 -> {"retry_after_ms": "#{seconds * 1000}"}
    _ -> {}
  end
end

def backoff(retry: Retry, ms: Int) -> Int = [[ms, retry.max_ms].min.unwrap!, 0].max.unwrap!

def asked_ms(e: Error) -> Int
  case e.details.get("retry_after_ms")
    some(ms) -> ms.to_i.unwrap_or(0)
    none -> 0
  end
end
