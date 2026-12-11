## Translation of Finn sessions and their history to the OpenCode read shapes. Pure: records in, encoded
## strings out, no Bond and no I/O, so the routes in `opencode_app` stay thin wiring.

import Protocol from "pkg/protocol/protocol"
import Types from "opencode_types"
import Wire from "opencode_wire"

SES_PREFIX = "ses_"
MSG_PREFIX = "msg_"
PRT_PREFIX = "prt_"
PRJ_PREFIX = "prj_"

## One encoded message and its OpenCode type (`user` or `assistant`), for filtering and paging by the routes.
struct EncodedMessage
  kind: String
  text: String
end

## The OpenCode id of a Finn session; already-prefixed ids pass through.
def session_id(finn_id: String) -> String
  return finn_id if finn_id.start_with?(SES_PREFIX)

  "#{SES_PREFIX}#{finn_id}"
end

## The Finn id behind an OpenCode session id.
def finn_session_id(oc_id: String) -> String
  return oc_id.slice(SES_PREFIX.length, oc_id.length - SES_PREFIX.length) if oc_id.start_with?(SES_PREFIX)

  oc_id
end

## The stable project id of a session folder: a small hash of its path, no registry to keep in sync.
def project_id(directory: String) -> String
  hash = 5381
  for byte in directory.bytes.to_a
    hash = (hash * 33 + byte) % 1_000_000_007
  end

  "#{PRJ_PREFIX}#{hash}"
end

## `provider/model`, the reference the app sends back; the bare model when there is no provider.
def model_ref(provider: String, model: String) -> String
  return model if provider.empty?

  "#{provider}/#{model}"
end

def provider_of(provider: String, api: String) -> String
  return provider if not provider.empty?

  api
end

def session_info(summary: Protocol.SessionSummary) -> Types.SessionInfo
  provider = provider_of(summary.provider.unwrap_or(""), summary.api)
  Types.SessionInfo(
    id: session_id(summary.id),
    project_id: project_id(summary.cwd),
    model_id: model_ref(provider, summary.model),
    provider_id: provider,
    created_ms: summary.updated_s * 1000,
    updated_ms: summary.updated_s * 1000,
    directory: summary.cwd,
    title: title_of(summary.title),
  )
end

## As `session_info` from a snapshot, with the summary's `updated_s` for its times (the snapshot has none)
## and its tokens and cost taken from the last model call.
def snapshot_info(snapshot: Protocol.Session, updated_s: Int) -> Types.SessionInfo
  provider = provider_of(snapshot.provider, snapshot.api)
  tokens = tokens_of(snapshot)
  Types.SessionInfo(
    id: session_id(snapshot.id),
    project_id: project_id(snapshot.cwd),
    model_id: model_ref(provider, snapshot.model),
    provider_id: provider,
    cost: snapshot.cost.unwrap_or(0.0),
    tokens_input: tokens[0],
    tokens_output: tokens[1],
    tokens_reasoning: tokens[2],
    cache_read: tokens[3],
    cache_write: tokens[4],
    created_ms: updated_s * 1000,
    updated_ms: updated_s * 1000,
    directory: snapshot.cwd,
    title: title_of(first_user_text(snapshot.history)),
  )
end

## The messages of a history slice, encoded: user items of their own, assistant items grouped per turn
## into one message whose content holds text, reasoning and tool parts in order. `first_index` is the
## slice's offset in the whole history, so ids stay stable across pages. Times are the fallback given:
## Finn's history items carry none.
def encode_messages(
  history: List[Protocol.Message],
  first_index: Int,
  session_key: String,
  agent: String,
  model_ref_id: String,
  provider_id: String,
  fallback_ms: Int,
) -> List[EncodedMessage]
  encoded: List[EncodedMessage] = []
  parts: List[String] = []
  assistant_at = 0
  finish: Optional[String] = none
  open_assistant = false
  position = 0
  while position < history.size
    item = history[position]
    absolute = first_index + position
    if item.role == Protocol.Role.User
      if open_assistant
        finished = encode_assistant(
          message_id(session_key, assistant_at),
          agent,
          model_ref_id,
          provider_id,
          parts,
          finish,
          fallback_ms,
        )

        encoded = encoded.push(finished)
        parts = []
        finish = none
        open_assistant = false
      end

      encoded = encoded.push(encode_user(message_id(session_key, absolute), item.text, fallback_ms))
    else
      if not open_assistant
        open_assistant = true
        assistant_at = absolute
      end

      parts = parts.push(encode_part(item, part_id(session_key, absolute), fallback_ms))
      case item.stop
        some(finished) -> finish = some(finish_of(finished.stop_reason))
        none -> nil
      end
    end

    position = position + 1
  end

  if open_assistant
    finished = encode_assistant(
      message_id(session_key, assistant_at),
      agent,
      model_ref_id,
      provider_id,
      parts,
      finish,
      fallback_ms,
    )

    encoded = encoded.push(finished)
  end

  encoded
end

def encode_user(id: String, text: String, created_ms: Int) -> EncodedMessage
  body = (
    "{\"id\":#{Wire.quoted(id)},\"time\":{\"created\":#{created_ms}},\"type\":\"user\",\"text\":#{Wire.quoted(text)}}"
  )

  EncodedMessage(kind: "user", text: body)
end

def encode_assistant(
  id: String,
  agent: String,
  model_ref_id: String,
  provider_id: String,
  parts: List[String],
  finish: Optional[String],
  fallback_ms: Int,
) -> EncodedMessage
  finish_text = ""
  case finish
    some(reason) -> finish_text = ",\"finish\":#{Wire.quoted(reason)}"
    none -> nil
  end

  model = Wire.encode_model_ref(model_ref_id, provider_id)
  head = "{\"id\":#{Wire.quoted(id)},\"time\":{\"created\":#{fallback_ms}},\"type\":\"assistant\""
  head = "#{head},\"agent\":#{Wire.quoted(agent)},\"model\":#{model},\"content\":[#{parts.join(",")}]"
  EncodedMessage(kind: "assistant", text: "#{head}#{finish_text}}")
end

def encode_part(item: Protocol.Message, id: String, fallback_ms: Int) -> String
  case item.tool
    some(tool) -> return encode_tool_part(item, tool, id, fallback_ms)
    none -> nil
  end

  if item.thinking
    return (
      "{\"type\":\"reasoning\",\"id\":#{Wire.quoted(id)},\"text\":#{Wire.quoted(item.text)},\"time\":{\"created\":#{fallback_ms}}}"
    )
  end

  "{\"type\":\"text\",\"id\":#{Wire.quoted(id)},\"text\":#{Wire.quoted(item.text)}}"
end

def encode_tool_part(item: Protocol.Message, tool: Protocol.ToolStarted, id: String, fallback_ms: Int) -> String
  state = "{\"status\":\"running\",\"input\":{},\"metadata\":{},\"time\":{\"created\":#{fallback_ms}}}"
  case item.done
    some(done) -> state = tool_state(done, fallback_ms)
    none -> nil
  end

  base = "{\"type\":\"tool\",\"id\":#{Wire.quoted(id)},\"name\":#{Wire.quoted(tool.name)}"
  base = "#{base},\"time\":{\"created\":#{fallback_ms}},\"state\":#{state}}"
  base
end

def tool_state(done: Protocol.ToolFinished, fallback_ms: Int) -> String
  text = done.output.unwrap_or(done.summary)
  content = "[{\"type\":\"text\",\"text\":#{Wire.quoted(text)}}]"
  time = "\"time\":{\"created\":#{fallback_ms},\"completed\":#{fallback_ms}}"
  return "{\"status\":\"completed\",\"input\":{},\"content\":#{content},#{time}}" if done.ok

  error_body = "{\"type\":\"tool_error\",\"message\":#{Wire.quoted(done.summary)}}"
  "{\"status\":\"error\",\"input\":{},\"error\":#{error_body},\"content\":#{content},#{time}}"
end

## Finn's stop reason as an OpenCode `finish`.
def finish_of(reason: Protocol.StopReason) -> String
  case reason
    Protocol.StopReason.EndTurn -> "stop"
    Protocol.StopReason.MaxTokens -> "length"
    Protocol.StopReason.MaxRounds -> "length"
    Protocol.StopReason.Refusal -> "content-filter"
    Protocol.StopReason.Cancelled -> "error"
    Protocol.StopReason.LoopGuard -> "error"
    Protocol.StopReason.Other(_) -> "unknown"
  end
end

def message_id(session_key: String, index: Int) -> String = "#{MSG_PREFIX}#{session_key}_#{index}"

def part_id(session_key: String, index: Int) -> String = "#{PRT_PREFIX}#{session_key}_#{index}"

def tokens_of(snapshot: Protocol.Session) -> List[Int]
  case snapshot.usage
    some(usage) -> [usage.input, usage.output, 0, usage.cache_read, usage.cache_write]
    none -> [0, 0, 0, 0, 0]
  end
end

def first_user_text(history: List[Protocol.Message]) -> String
  for item in history
    return item.text if item.role == Protocol.Role.User
  end

  ""
end

def title_of(text: String) -> Optional[String]
  if text.empty?
    none
  else
    some(text)
  end
end
