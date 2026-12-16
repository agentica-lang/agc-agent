## A client for LLM APIs: one provider-neutral API (messages, tools, a stream of events, usage, stop reasons and
## errors) with providers underneath. Callers see only these records; each provider maps them to its wire format.
##
## Errors have a kind and, for an HTTP answer, the status as `code`: `llm.auth`, `llm.rate_limit` (`retry_after_ms` in
## `details`), `llm.overloaded`, `llm.invalid_request`, `llm.server`, `llm.network`, `llm.protocol` (bad SSE or JSON,
## a cut stream), `llm.api` (an error inside the stream that is not the provider's own failure; those are
## `llm.server` / `llm.overloaded`), `llm.cancelled`, `llm.slow_reader` (the events were not read
## in time), `llm.unsupported` (a feature the provider does not have), `llm.request_too_large` (the provider's
## 413: Finn sets no limit of its own on the size of a request) and `llm.context_overflow` (a
## 400 or an error in the stream that says the prompt does not fit the model's context window). A call is tried
## again on 429, 5xx and network errors and on a provider-side failure inside its stream, but only while nothing
## of its answer reached the caller; `llm.request_too_large` and `llm.context_overflow` are not tried again.

import Anthropic from "anthropic"
import Api from "api"
import Errors from "errors"
import OpenAIChat from "openai_chat"
import Http from "http"
import OpenAIResponses from "openai_responses"
import Stop from "stop_reason"
import Types from "types"

VERSION = "0.0.1"
## The Anthropic API, its default model and its cheap one.
ANTHROPIC_URL = Anthropic.URL
ANTHROPIC_MODEL = Anthropic.MODEL
ANTHROPIC_CHEAP_MODEL = Anthropic.CHEAP_MODEL

export Http.Options
export Http.Transport
export Http.transport
export Http.close_transport
export Errors.KIND_REQUEST_TOO_LARGE
export Errors.KIND_CONTEXT_OVERFLOW
export Errors.KIND_INVALID_REQUEST
export Anthropic.anthropic
export OpenAIChat.openai_chat
export OpenAIResponses.openai_responses
export OpenAIResponses.codex
export Api.Provider
export Api.Stream
export Api.stream
export Api.cancel
export Api.response
export Api.models
export Stop.StopReason
export Types.ANTHROPIC_MAX_TOKENS
export Types.Block
export Types.Event
export Types.ImagePart
export Types.Message
export Types.Model
export Types.Piece
export Types.Request
export Types.Response
export Types.Role
export Types.TextPart
export Types.ThinkingPart
export Types.Tool
export Types.ToolCall
export Types.ToolChoice
export Types.ToolKind
export Types.ToolOutput
export Types.ToolStart
export Types.Usage
